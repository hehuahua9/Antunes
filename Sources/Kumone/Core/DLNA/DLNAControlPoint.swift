#if os(iOS)
import Foundation

/// UPnP AV 控制点：通过 SOAP 向渲染器发送播放指令。
enum DLNAControlPoint {
    enum ServiceType {
        case transport
        case renderingControl

        var urn: String {
            switch self {
            case .transport: return "urn:schemas-upnp-org:service:AVTransport:1"
            case .renderingControl: return "urn:schemas-upnp-org:service:RenderingControl:1"
            }
        }
    }

    enum DLNAError: LocalizedError {
        case noTransportService
        case noRenderingControl
        case httpStatus(Int)
        case soapFault(String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .noTransportService: return "设备不支持 AVTransport"
            case .noRenderingControl: return "设备不支持音量控制"
            case .httpStatus(let code): return "DLNA 设备返回错误 \(code)"
            case .soapFault(let text): return text
            case .invalidResponse: return "DLNA 设备响应无效"
            }
        }
    }

    // MARK: - Actions

    static func setAVTransportURI(device: DLNADevice, uri: String, metadata: String) async throws {
        try await call(
            device: device,
            service: .transport,
            action: "SetAVTransportURI",
            arguments: [
                "InstanceID": "0",
                "CurrentURI": uri,
                "CurrentURIMetaData": metadata,
            ]
        )
    }

    static func play(device: DLNADevice) async throws {
        try await call(device: device, service: .transport, action: "Play",
                       arguments: ["InstanceID": "0", "Speed": "1"])
    }

    static func pause(device: DLNADevice) async throws {
        try await call(device: device, service: .transport, action: "Pause",
                       arguments: ["InstanceID": "0"])
    }

    static func stop(device: DLNADevice) async throws {
        try await call(device: device, service: .transport, action: "Stop",
                       arguments: ["InstanceID": "0"])
    }

    static func seek(device: DLNADevice, to seconds: TimeInterval) async throws {
        try await call(device: device, service: .transport, action: "Seek",
                       arguments: [
                           "InstanceID": "0",
                           "Unit": "REL_TIME",
                           "Target": upnpTime(max(0, seconds)),
                       ])
    }

    static func setVolume(device: DLNADevice, percent: Int) async throws {
        let clamped = max(0, min(100, percent))
        try await call(
            device: device,
            service: .renderingControl,
            action: "SetVolume",
            arguments: [
                "InstanceID": "0",
                "Channel": "Master",
                "DesiredVolume": String(clamped),
            ]
        )
    }

    /// 读取渲染器播放进度；不支持或解析失败时返回 nil。
    static func position(device: DLNADevice) async -> TimeInterval? {
        guard let xml = try? await call(device: device, service: .transport,
                                        action: "GetPositionInfo", arguments: ["InstanceID": "0"]),
              let relTime = extractTag("RelTime", in: xml) else {
            return nil
        }
        return parseUPnPTime(relTime)
    }

    // MARK: - SOAP transport

    @discardableResult
    private static func call(device: DLNADevice, service: ServiceType,
                             action: String, arguments: [String: String]) async throws -> String {
        let controlURL: URL
        switch service {
        case .transport:
            controlURL = device.transportControlURL
        case .renderingControl:
            guard let url = device.renderingControlURL else { throw DLNAError.noRenderingControl }
            controlURL = url
        }
        let urn = service.urn

        var body = "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
            "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " +
            "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">" +
            "<s:Body><u:\(action) xmlns:u=\"\(urn)\">"
        for key in arguments.keys.sorted() {
            body += "<\(key)>\(escapeXML(arguments[key] ?? ""))</\(key)>"
        }
        body += "</u:\(action)></s:Body></s:Envelope>"

        var request = URLRequest(url: controlURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 6
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(urn)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpBody = Data(body.utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DLNAError.invalidResponse }
        let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""

        if http.statusCode >= 400 {
            if let fault = extractTag("faultstring", in: xml), !fault.isEmpty {
                throw DLNAError.soapFault(fault)
            }
            throw DLNAError.httpStatus(http.statusCode)
        }
        return xml
    }

    // MARK: - DIDL-Lite metadata

    /// 构造 DIDL-Lite 元数据。渲染器靠它显示歌名、歌手和封面。
    static func didlMetadata(title: String, artist: String?, album: String?,
                             duration: TimeInterval?, artworkURL: URL?,
                             resourceURL: URL, mimeType: String) -> String {
        let protocolInfo = "http-get:*:\(mimeType):*"
        var item = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" " +
            "xmlns:dc=\"http://purl.org/dc/elements/1.1/\" " +
            "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">" +
            "<item id=\"0\" parentID=\"-1\" restricted=\"1\">" +
            "<dc:title>\(escapeXML(title))</dc:title>"
        if let artist, !artist.isEmpty {
            item += "<dc:creator>\(escapeXML(artist))</dc:creator>" +
                "<upnp:artist>\(escapeXML(artist))</upnp:artist>"
        }
        if let album, !album.isEmpty {
            item += "<upnp:album>\(escapeXML(album))</upnp:album>"
        }
        item += "<upnp:class>object.item.audioItem.musicTrack</upnp:class>"
        if let duration, duration > 0 {
            item += "<res protocolInfo=\"\(protocolInfo)\" duration=\"\(upnpTime(duration))\">" +
                escapeXML(resourceURL.absoluteString) + "</res>"
        } else {
            item += "<res protocolInfo=\"\(protocolInfo)\">" +
                escapeXML(resourceURL.absoluteString) + "</res>"
        }
        if let artworkURL {
            item += "<upnp:albumArtURI>\(escapeXML(artworkURL.absoluteString))</upnp:albumArtURI>"
        }
        item += "</item></DIDL-Lite>"
        return item
    }

    static func mimeType(for url: URL, format: OfflineAudioFormat?) -> String {
        if let format {
            switch format {
            case .mp3: return "audio/mpeg"
            case .flac: return "audio/flac"
            case .m4a: return "audio/mp4"
            }
        }
        switch url.pathExtension.lowercased() {
        case "flac": return "audio/flac"
        case "m4a", "mp4", "aac": return "audio/mp4"
        case "wav": return "audio/wav"
        case "ogg", "oga": return "audio/ogg"
        case "opus": return "audio/opus"
        default: return "audio/mpeg"
        }
    }

    // MARK: - Helpers

    static func escapeXML(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func upnpTime(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds.rounded(.down)))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    static func parseUPnPTime(_ text: String) -> TimeInterval? {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
    }

    private static func extractTag(_ tag: String, in xml: String) -> String? {
        // 兼容带命名空间前缀的标签，例如 <s:faultstring> / <u:RelTime>
        let pattern = "<(?:[A-Za-z0-9_]+:)?\(tag)(?:\\s[^>]*)?>([^<]*)</(?:[A-Za-z0-9_]+:)?\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: xml) else {
            return nil
        }
        return String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
