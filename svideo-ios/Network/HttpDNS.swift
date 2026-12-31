import Foundation
import Network

/// 复刻 APK com.mylibrary.utils.HttpDNS：
/// 腾讯 HttpDNS (119.29.29.29) 解析域名 → 缓存(TTL) → 随机选 IP
/// 配合 Network.framework 以 IP 建连、TLS SNI=原域名，等价 OkHttp 自定义 Dns
final class HttpDNS {
    static let shared = HttpDNS()

    private struct CacheEntity {
        let ips: [String]
        let timestamp: TimeInterval
    }
    private var cache: [String: CacheEntity] = [:]
    private let lock = NSLock()
    private let defaultTTL: TimeInterval = 600   // APK m_defaultTTL

    private let api = "http://119.29.29.29/d?dn="

    /// 随机取一个 IP；无缓存/过期则同步拉取（在后台队列调用）
    func randomIP(for host: String) -> String? {
        let ips = ips(for: host)
        return ips.randomElement()
    }

    func ips(for host: String) -> [String] {
        lock.lock()
        if let e = cache[host], Date().timeIntervalSince1970 - e.timestamp < defaultTTL, !e.ips.isEmpty {
            lock.unlock()
            return e.ips
        }
        lock.unlock()

        guard let url = URL(string: api + host),
              let raw = try? String(contentsOf: url, encoding: .utf8),
              !raw.isEmpty else {
            lock.lock(); let stale = cache[host]?.ips ?? []; lock.unlock()
            return stale
        }
        // APK getips(): 按 ";" 与 "," 分割
        let ips = raw.components(separatedBy: ";")
            .flatMap { $0.components(separatedBy: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "0" }
        guard !ips.isEmpty else {
            lock.lock(); let stale = cache[host]?.ips ?? []; lock.unlock()
            return stale
        }
        lock.lock()
        cache[host] = CacheEntity(ips: ips, timestamp: Date().timeIntervalSince1970)
        lock.unlock()
        return ips
    }

    /// 通过 HttpDNS IP 直连取数据：TLS 握手 SNI = 原 host，HTTP Host = 原 host
    /// 等价 APK OkHttp 自定义 Dns（保持 https 原域名与证书校验，只替换解析 IP）
    func fetch(_ url: URL, timeout: TimeInterval = 12) -> Data? {
        guard let host = url.host,
              let port = url.port ?? (url.scheme == "https" ? 443 : 80),
              let ip = randomIP(for: host) else { return nil }
        let params = NWParameters.tls
        // 设置 SNI = 原域名（服务端按此返回证书，并由系统校验证书链）
        guard let tlsOptions = params.defaultProtocolStack.tlsOptions,
              let name = host.cString(using: .utf8) else { return nil }
        sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, name)
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: nwPort)
        let conn = NWConnection(to: endpoint, using: params)

        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        conn.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: sem.signal()
            default: break
            }
        }
        conn.start(queue: .global())

        let path = url.path + (url.query.map { "?" + $0 } ?? "")
        let req = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Mozilla/5.0\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        conn.send(content: req.data(using: .utf8), completion: .contentProcessed { err in
            if err != nil { sem.signal(); return }
            var buf = Data()
            func read() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                    if let d = data, !d.isEmpty {
                        buf.append(d)
                        read()
                    } else {
                        // 分离 HTTP 响应头与正文
                        if let sep = buf.range(of: Data("\r\n\r\n".utf8)) {
                            let head = String(data: buf[..<sep.lowerBound], encoding: .utf8) ?? ""
                            if head.hasPrefix("HTTP/1.1 200") || head.hasPrefix("HTTP/1.0 200") {
                                result = Data(buf[sep.upperBound...])
                            }
                        }
                        sem.signal()
                    }
                }
            }
            read()
        })
        _ = sem.wait(timeout: .now() + timeout)
        conn.cancel()
        return result
    }
}
