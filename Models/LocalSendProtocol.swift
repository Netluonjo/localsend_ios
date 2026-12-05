import Foundation
import Network

public struct LocalSendProtocol {
    public static let port: UInt16 = 53317
    public static let multicastAddress = "224.0.0.167"
    public static let protocolVersion = "2.0"

    public static let certificateFingerprint: String = {
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }()

    /// Lấy địa chỉ IP Wi-Fi nội bộ của thiết bị iOS (ưu tiên giao diện en0)
    public static func getLocalIPAddress() -> String {
        var fallbackAddress: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?

        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return "127.0.0.1"
        }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard let sa = ptr.pointee.ifa_addr else { continue }
            let addr = sa.pointee

            // Chỉ lấy IPv4 (AF_INET), đang UP & RUNNING và không phải loopback (IFF_LOOPBACK)
            let requiredFlags = IFF_UP | IFF_RUNNING
            if addr.sa_family == UInt8(AF_INET),
               (flags & requiredFlags) == requiredFlags,
               (flags & IFF_LOOPBACK) == 0 {
                let name = String(cString: ptr.pointee.ifa_name)
                if name == "en0" || name.starts(with: "en") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        sa,
                        socklen_t(addr.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let ip = String(cString: hostname)
                        if name == "en0" {
                            return ip
                        }
                        if fallbackAddress == nil {
                            fallbackAddress = ip
                        }
                    }
                }
            }
        }

        return fallbackAddress ?? "127.0.0.1"
    }

    /// Trích xuất IPv4 sạch từ NWEndpoint (loại bỏ port, %interface và ::ffff: nếu có)
    public static func extractIP(from endpoint: NWEndpoint?) -> String? {
        guard let endpoint = endpoint else { return nil }
        if case let .hostPort(host, _) = endpoint {
            switch host {
            case .ipv4(let addr):
                let raw = addr.debugDescription
                return raw.components(separatedBy: "%").first ?? raw
            case .ipv6(let addr):
                let raw = addr.debugDescription
                let clean = raw.components(separatedBy: "%").first ?? raw
                if clean.hasPrefix("::ffff:") {
                    return String(clean.dropFirst("::ffff:".count))
                }
                return clean
            case .name(let name, _):
                return name
            @unknown default:
                return nil
            }
        }
        return nil
    }

    /// Tạo URLSession chấp nhận chứng chỉ tự ký (self-signed HTTPS của LocalSend)
    public static func makeInsecureSession(timeoutRequest: TimeInterval = 2.0, timeoutResource: TimeInterval = 15.0) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutRequest
        config.timeoutIntervalForResource = timeoutResource
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: InsecureTrustDelegate.shared, delegateQueue: nil)
    }
}

/// Delegate cho phép kết nối HTTPS với chứng chỉ self-signed trong mạng LAN LocalSend
public final class InsecureTrustDelegate: NSObject, URLSessionDelegate {
    public static let shared = InsecureTrustDelegate()

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let serverTrust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
