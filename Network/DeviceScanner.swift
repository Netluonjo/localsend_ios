import Foundation

public final class DeviceScanner {
    private let myIP: String
    private let myAlias: String
    private let myFingerprint: String
    private let onDeviceFound: (Device) -> Void
    private var isScanning = false
    private let probeSession: URLSession

    public init(
        myIP: String,
        myAlias: String = "LocalSend (iPhone)",
        myFingerprint: String,
        timeoutRequest: TimeInterval = 0.9,
        timeoutResource: TimeInterval = 1.8,
        onDeviceFound: @escaping (Device) -> Void
    ) {
        self.myIP = myIP
        self.myAlias = myAlias
        self.myFingerprint = myFingerprint
        self.onDeviceFound = onDeviceFound
        self.probeSession = LocalSendProtocol.makeInsecureSession(timeoutRequest: timeoutRequest, timeoutResource: timeoutResource)
    }

    deinit {
        probeSession.finishTasksAndInvalidate()
    }

    public func scan() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        let currentIP = (myIP == "127.0.0.1") ? LocalSendProtocol.getLocalIPAddress() : myIP
        let parts = currentIP.components(separatedBy: ".")
        guard parts.count == 4, currentIP != "127.0.0.1" else { return }
        let subnetPrefix = "\(parts[0]).\(parts[1]).\(parts[2])"

        let targetIPs = (1...254)
            .map { "\(subnetPrefix).\($0)" }
            .filter { $0 != currentIP }

        // Quét theo từng nhóm 32 IP để tránh quá tải socket trên iOS
        let batchSize = 32
        for startIndex in stride(from: 0, to: targetIPs.count, by: batchSize) {
            if Task.isCancelled { break }
            let endIndex = min(startIndex + batchSize, targetIPs.count)
            let batch = Array(targetIPs[startIndex..<endIndex])

            await withTaskGroup(of: Void.self) { group in
                for targetIP in batch {
                    group.addTask { [weak self] in
                        guard let self = self else { return }
                        if let device = await self.probeSingleIP(targetIP) {
                            await MainActor.run {
                                self.onDeviceFound(device)
                            }
                            await self.registerWithDevice(device)
                        }
                    }
                }
            }
        }
    }

    /// Kiểm tra một địa chỉ IP cụ thể (chạy song song HTTPS và HTTP để giảm một nửa thời gian chờ)
    public func probeSingleIP(_ ip: String) async -> Device? {
        let trimmedIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIP.isEmpty else { return nil }

        return await withTaskGroup(of: Device?.self) { group in
            group.addTask { [weak self] in
                await self?.probeEndpoint(ip: trimmedIP, scheme: "https")
            }
            group.addTask { [weak self] in
                await self?.probeEndpoint(ip: trimmedIP, scheme: "http")
            }

            for await result in group {
                if let device = result {
                    group.cancelAll()
                    return device
                }
            }
            return nil
        }
    }

    private func probeEndpoint(ip: String, scheme: String) async -> Device? {
        guard let url = URL(string: "\(scheme)://\(ip):\(LocalSendProtocol.port)/api/localsend/v2/info") else {
            return nil
        }

        do {
            let (data, response) = try await probeSession.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }

            let fingerprint = json["fingerprint"] as? String ?? ""
            if !fingerprint.isEmpty && fingerprint == myFingerprint {
                return nil
            }

            let alias = json["alias"] as? String ?? "Thiết bị LocalSend"
            let deviceModel = json["deviceModel"] as? String ?? "Unknown"
            let deviceType = json["deviceType"] as? String ?? "mobile"
            let protocolType = (json["protocol"] as? String)?.isEmpty == false ? (json["protocol"] as! String) : scheme
            let port = json["port"] as? Int ?? Int(LocalSendProtocol.port)

            return Device(
                ip: ip,
                port: port,
                alias: alias,
                deviceModel: deviceModel,
                deviceType: deviceType,
                protocolType: protocolType,
                fingerprint: fingerprint
            )
        } catch {
            return nil
        }
    }

    /// Gửi thông tin của iPhone sang thiết bị vừa tìm thấy để đối phương cũng thấy iPhone ngay
    private func registerWithDevice(_ device: Device) async {
        let scheme = device.protocolType.isEmpty ? "https" : device.protocolType
        guard let url = URL(string: "\(scheme)://\(device.ip):\(device.port)/api/localsend/v2/register") else { return }

        let body: [String: Any] = [
            "alias": myAlias,
            "version": LocalSendProtocol.protocolVersion,
            "deviceModel": "iPhone",
            "deviceType": "mobile",
            "fingerprint": myFingerprint,
            "port": Int(LocalSendProtocol.port),
            "protocol": "http",
            "download": true
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        _ = try? await probeSession.data(for: request)
    }
}
