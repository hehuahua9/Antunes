#if os(iOS)
import Foundation

/// 一个支持 AVTransport 的 UPnP/DLNA 渲染器（智能电视、音箱、盒子等）。
struct DLNADevice: Identifiable, Hashable, Sendable {
    let udn: String
    let name: String
    let manufacturer: String?
    let modelName: String?
    let location: URL
    /// AVTransport 服务的控制地址（发送 SetAVTransportURI / Play / Stop 等）。
    let transportControlURL: URL
    /// RenderingControl 服务的控制地址（音量），部分设备没有。
    let renderingControlURL: URL?
    /// 局域网主机（用于展示 IP，也便于排查）。
    let host: String?

    var id: String { udn }
}

/// UPnP 设备描述 XML（LOCATION 指向的文档）解析结果。
struct DLNAServiceDescription {
    let udn: String
    let friendlyName: String
    let manufacturer: String?
    let modelName: String?
    let transportControlURL: String?
    let renderingControlURL: String?
}

/// 解析 LOCATION 返回的 UPnP root 描述。
///
/// 只用 Foundation 的 XMLParser，不引入第三方依赖；对元素嵌套顺序不做假设，
/// 因为不同厂商的 `<serviceList>` 位置（`<device>` 下或 `<root>` 下）并不一致。
final class DLNADescriptionParser: NSObject, XMLParserDelegate {
    private var text = ""
    private var currentServiceType: String?
    private var currentControlURL: String?
    private var inService = false

    private var udn: String?
    private var friendlyName: String?
    private var manufacturer: String?
    private var modelName: String?
    private var transportControlURL: String?
    private var renderingControlURL: String?

    static func parse(data: Data) -> DLNAServiceDescription? {
        let parser = XMLParser(data: data)
        let delegate = DLNADescriptionParser()
        parser.delegate = delegate
        guard parser.parse(), let name = delegate.friendlyName, let udn = delegate.udn else {
            return nil
        }
        return DLNAServiceDescription(
            udn: udn,
            friendlyName: name,
            manufacturer: delegate.manufacturer,
            modelName: delegate.modelName,
            transportControlURL: delegate.transportControlURL,
            renderingControlURL: delegate.renderingControlURL
        )
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        text = ""
        if elementName == "service" {
            inService = true
            currentServiceType = nil
            currentControlURL = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "UDN":
            if udn == nil, !value.isEmpty { udn = value }
        case "friendlyName":
            if friendlyName == nil, !value.isEmpty { friendlyName = value }
        case "manufacturer":
            if manufacturer == nil, !value.isEmpty { manufacturer = value }
        case "modelName":
            if modelName == nil, !value.isEmpty { modelName = value }
        case "serviceType":
            if inService { currentServiceType = value }
        case "controlURL":
            if inService { currentControlURL = value }
        case "service":
            if inService, let type = currentServiceType, let control = currentControlURL, !control.isEmpty {
                if type.contains("service:AVTransport:") {
                    // 只取第一个 AVTransport；部分设备会同时列出 :1 与 :2
                    if transportControlURL == nil { transportControlURL = control }
                } else if type.contains("service:RenderingControl:") {
                    if renderingControlURL == nil { renderingControlURL = control }
                }
            }
            inService = false
            currentServiceType = nil
            currentControlURL = nil
        default:
            break
        }
        text = ""
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        // 容忍厂商描述里的非法字符；只要拿到了必要字段就算成功
    }
}

/// SSDP 设备发现。通过 UDP 组播发送 M-SEARCH 并读取各渲染器的单播响应。
enum DLNADiscovery {
    /// 搜索同一局域网内的 MediaRenderer 设备。
    static func discover(timeout: TimeInterval = 2.6) async -> [DLNADevice] {
        let locations = await withCheckedContinuation { (continuation: CheckedContinuation<[URL], Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: searchSSDP(timeout: timeout))
            }
        }
        guard !locations.isEmpty else { return [] }

        return await withTaskGroup(of: DLNADevice?.self) { group in
            for location in locations {
                group.addTask {
                    await fetchDevice(at: location)
                }
            }
            var devices: [DLNADevice] = []
            var seen = Set<String>()
            for await device in group {
                if let device, !device.udn.isEmpty, seen.insert(device.udn).inserted {
                    devices.append(device)
                }
            }
            return devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    private static func fetchDevice(at location: URL) async -> DLNADevice? {
        var request = URLRequest(url: location)
        request.timeoutInterval = 2.5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let desc = DLNADescriptionParser.parse(data: data),
              let transport = desc.transportControlURL,
              let transportURL = URL(string: transport, relativeTo: location)?.absoluteURL else {
            return nil
        }
        let renderingURL = desc.renderingControlURL.flatMap {
            URL(string: $0, relativeTo: location)?.absoluteURL
        }
        return DLNADevice(
            udn: desc.udn,
            name: desc.friendlyName,
            manufacturer: desc.manufacturer,
            modelName: desc.modelName,
            location: location,
            transportControlURL: transportURL,
            renderingControlURL: renderingURL,
            host: location.host
        )
    }

    // MARK: - SSDP (BSD UDP socket)

    private static let ssdpHost = "239.255.255.250"
    private static let ssdpPort: UInt16 = 1900
    private static let searchTarget = "urn:schemas-upnp-org:device:MediaRenderer:1"

    private static func searchSSDP(timeout: TimeInterval) -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        // 绑定随机本地端口，响应（单播）会回到这个端口
        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        local.sin_addr = in_addr(s_addr: inet_addr("0.0.0.0"))
        let bindResult = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return [] }

        // 接收超时 0.4s，便于按总超时循环
        var tv = timeval(tv_sec: 0, tv_usec: 400_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let message = "M-SEARCH * HTTP/1.1\r\n" +
            "HOST: \(ssdpHost):\(ssdpPort)\r\n" +
            "MAN: \"ssdp:discover\"\r\n" +
            "MX: 2\r\n" +
            "ST: \(searchTarget)\r\n" +
            "\r\n"
        let payload = Data(message.utf8)

        var multicast = sockaddr_in()
        multicast.sin_family = sa_family_t(AF_INET)
        multicast.sin_port = in_port_t(ssdpPort).bigEndian
        multicast.sin_addr = in_addr(s_addr: inet_addr(ssdpHost))

        let interfaces = localIPv4Addresses()
        let deadline = Date().addingTimeInterval(timeout)

        func sendSearch() {
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                withUnsafePointer(to: &multicast) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                        // 默认接口先发一次，再逐个活动网卡发送（多网卡 / Wi-Fi + 蜂窝时更可靠）
                        _ = sendto(fd, base, payload.count, 0, dest,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                        for ip in interfaces {
                            var iface = in_addr()
                            if inet_pton(AF_INET, ip, &iface) == 1 {
                                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &iface,
                                           socklen_t(MemoryLayout<in_addr>.size))
                                _ = sendto(fd, base, payload.count, 0, dest,
                                           socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        }

        sendSearch()
        var locations: [URL] = []
        var seen = Set<String>()
        var lastRepeat = Date()

        while Date() < deadline {
            var buffer = [UInt8](repeating: 0, count: 4096)
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &fromLen)
                }
            }
            if count > 0, let response = String(bytes: buffer[0..<count], encoding: .isoLatin1) {
                for line in response.split(separator: "\r\n") {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2,
                          parts[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("LOCATION") == .orderedSame else {
                        continue
                    }
                    let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if let url = URL(string: value), seen.insert(value).inserted {
                        locations.append(url)
                    }
                }
            }
            // 每隔 ~1s 重发一次，兼容丢包或刚开机的设备
            if lastRepeat.timeIntervalSinceNow < -1.0 {
                sendSearch()
                lastRepeat = Date()
            }
        }
        return locations
    }

    private static func localIPv4Addresses() -> [String] {
        var addresses: [String] = []
        var ifaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaces) == 0, let first = ifaces else { return [] }
        defer { freeifaddrs(ifaces) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let addr = current.pointee.ifa_addr
            if let addr, addr.pointee.sa_family == UInt8(AF_INET) {
                withUnsafePointer(to: &addr.pointee) { ptr in
                    ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &sin.pointee.sin_addr, &buffer, socklen_t(buffer.count)) != nil {
                            let ip = String(cString: buffer)
                            if ip != "127.0.0.1" { addresses.append(ip) }
                        }
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }
        return addresses
    }
}
#endif
