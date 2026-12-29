#if os(iOS)
import Foundation
import Network
import Darwin

/// 本机 HTTP 媒体代理。
///
/// DLNA 渲染器只能从网络拉取一个裸 URL，无法携带各音乐平台需要的请求头，
/// 也访问不了本地文件；这个服务把当前正在播放的流（含原始 headers 与 Range）
/// 以 `http://<本机局域网 IP>:<端口>/stream` 暴露给渲染器，同时提供封面。
final class DLNAMediaServer {
    struct Source: Sendable {
        let url: URL
        let headers: [String: String]
        let contentType: String
        let artworkURL: URL?
    }

    static let shared = DLNAMediaServer()

    private let queue = DispatchQueue(label: "com.antunes.dlna.http", qos: .utility)
    private let lock = NSLock()
    private var currentSource: Source?
    private var listener: NWListener?
    /// 保持 URLSession 及其 delegate 存活直到流结束
    private var activeStreams: [ObjectIdentifier: StreamProxy] = [:]
    private var boundPort: UInt16 = 0

    private init() {}

    var isRunning: Bool { listener != nil }

    /// 渲染器可访问的基地址；没有可用局域网 IP 时返回 nil。
    var baseURL: URL? {
        guard listener != nil, boundPort > 0, let host = Self.localIPAddress() else { return nil }
        return URL(string: "http://\(host):\(boundPort)")
    }

    func start() async throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: 0) else { return }
        let newListener = try NWListener(using: parameters, on: port)
        newListener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed { resumed = true; continuation.resume() }
                case .failed(let error):
                    if !resumed { resumed = true; continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            newListener.start(queue: self.queue)
        }
        boundPort = newListener.port?.rawValue ?? 0
        listener = newListener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        boundPort = 0
        lock.lock()
        activeStreams.removeAll()
        currentSource = nil
        lock.unlock()
    }

    func update(source: Source?) {
        lock.lock()
        currentSource = source
        lock.unlock()
    }

    private func sourceSnapshot() -> Source? {
        lock.lock()
        defer { lock.unlock() }
        return currentSource
    }

    // MARK: - HTTP handling

    private struct RequestHead {
        let method: String
        let path: String
        let headers: [String: String]
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        var buffer = Data()

        func readMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) {
                [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data { buffer.append(data) }
                if let head = Self.parseRequest(buffer) {
                    self.respond(to: head, on: connection)
                } else if isComplete || error != nil || buffer.count > 65_536 {
                    connection.cancel()
                } else {
                    readMore()
                }
            }
        }
        readMore()
    }

    private static func parseRequest(_ data: Data) -> RequestHead? {
        guard let text = String(data: data, encoding: .isoLatin1),
              let separator = text.range(of: "\r\n\r\n") else { return nil }
        let lines = String(text[..<separator.lowerBound]).split(separator: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            headers[String(kv[0]).trimmingCharacters(in: .whitespaces).lowercased()] =
                String(kv[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return RequestHead(method: String(parts[0]),
                           path: String(parts[1]).components(separatedBy: "?").first ?? String(parts[1]),
                           headers: headers)
    }

    private func respond(to head: RequestHead, on connection: NWConnection) {
        guard head.method == "GET" || head.method == "HEAD" else {
            sendText("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                     on: connection)
            return
        }

        if head.path == "/" {
            let body = "Antunes DLNA"
            sendText("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n" +
                     "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body,
                     on: connection)
            return
        }

        guard let source = sourceSnapshot(),
              let target: URL = head.path == "/artwork" ? source.artworkURL :
                  (head.path.hasPrefix("/stream") ? source.url : nil) else {
            sendText("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                     on: connection)
            return
        }

        if head.method == "HEAD" {
            let type = head.path == "/artwork" ? "image/jpeg" : source.contentType
            sendText("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n" +
                     "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                     on: connection)
            return
        }

        var request = URLRequest(url: target)
        request.httpMethod = "GET"
        request.timeoutInterval = 600
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if head.path.hasPrefix("/stream") {
            for (key, value) in source.headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        if let range = head.headers["range"] {
            request.setValue(range, forHTTPHeaderField: "Range")
        }

        let proxy = StreamProxy(connection: connection, fallbackContentType: source.contentType)
        lock.lock()
        activeStreams[ObjectIdentifier(proxy)] = proxy
        lock.unlock()
        proxy.start(with: request)
    }

    private func finish(_ proxy: StreamProxy) {
        lock.lock()
        activeStreams.removeValue(forKey: ObjectIdentifier(proxy))
        lock.unlock()
    }

    private func sendText(_ text: String, on connection: NWConnection) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// 把 URLSession 的响应与字节流直接转发到 NWConnection。
    private final class StreamProxy: NSObject, URLSessionDataDelegate {
        private let connection: NWConnection
        private let fallbackContentType: String
        private var session: URLSession?
        private var sentHeaders = false

        init(connection: NWConnection, fallbackContentType: String) {
            self.connection = connection
            self.fallbackContentType = fallbackContentType
            super.init()
        }

        func start(with request: URLRequest) {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 600
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            session.dataTask(with: request).resume()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard !sentHeaders else {
                completionHandler(.allow)
                return
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 200
            let type = http?.mimeType ?? fallbackContentType
            var header = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
            header += "Content-Type: \(type)\r\n"
            if let contentRange = http?.value(forHTTPHeaderField: "Content-Range") {
                header += "Content-Range: \(contentRange)\r\n"
            }
            if let length = http?.value(forHTTPHeaderField: "Content-Length") {
                header += "Content-Length: \(length)\r\n"
            } else if response.expectedContentLength > 0 {
                header += "Content-Length: \(response.expectedContentLength)\r\n"
            }
            header += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            sentHeaders = true
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            if !sentHeaders {
                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(fallbackContentType)\r\n" +
                    "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                sentHeaders = true
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
            }
            if !data.isEmpty {
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            if !sentHeaders {
                let header = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
            }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [weak self] _ in
                                guard let self else { return }
                                self.connection.cancel()
                                self.session?.invalidateAndCancel()
                                DLNAMediaServer.shared.finish(self)
                            })
        }

        private static func reason(_ code: Int) -> String {
            switch code {
            case 200: return "OK"
            case 206: return "Partial Content"
            case 404: return "Not Found"
            case 416: return "Range Not Satisfiable"
            default: return "OK"
            }
        }
    }

    // MARK: - LAN address

    /// 取当前设备的主用局域网 IPv4（优先 Wi-Fi / en0，排除回环与 169.254）。
    static func localIPAddress() -> String? {
        var ifaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaces) == 0, let first = ifaces else { return nil }
        defer { freeifaddrs(ifaces) }

        var candidates: [(name: String, ip: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let addr = current.pointee.ifa_addr
            if let addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                withUnsafePointer(to: &addr.pointee) { ptr in
                    ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &sin.pointee.sin_addr, &buffer, socklen_t(buffer.count)) != nil {
                            let ip = String(cString: buffer)
                            if !ip.hasPrefix("127."), !ip.hasPrefix("169.254.") {
                                candidates.append((name, ip))
                            }
                        }
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }
        // Wi-Fi 最常用于投屏（en0 在 iOS 上通常是 Wi-Fi），其次任意活动网卡
        if let wifi = candidates.first(where: { $0.name == "en0" }) { return wifi.ip }
        return candidates.first?.ip
    }
}
#endif
