import Foundation
import Darwin

public final class UdpDiscoveryService {
    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "org.localsend.ios.udp", qos: .userInitiated)
    private var isRunning = false

    private let deviceAlias: String
    private let fingerprint: String
    private let onDeviceFound: (Device) -> Void

    public init(
        deviceAlias: String,
        fingerprint: String,
        onDeviceFound: @escaping (Device) -> Void
    ) {
        self.deviceAlias = deviceAlias
        self.fingerprint = fingerprint
        self.onDeviceFound = onDeviceFound
    }

    deinit {
        stop()
    }

    public func start() {
        queue.async { [weak self] in
            self?.startSocket()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopSocket()
        }
    }

    public func restart() {
        queue.async { [weak self] in
            self?.stopSocket()
            self?.startSocket()
        }
    }

    private func startSocket() {
        guard !isRunning else { return }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            print("[UdpDiscovery] Không thể tạo UDP socket: \(errno)")
            return
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &reuse, socklen_t(MemoryLayout<Int32>.size))

        // Non-blocking socket cho DispatchSource
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = LocalSendProtocol.port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if bindResult < 0 {
            print("[UdpDiscovery] Bind cổng \(LocalSendProtocol.port) thất bại: \(errno)")
            close(fd)
            return
        }

        // Tham gia nhóm multicast 224.0.0.167 (nếu iOS cho phép)
        joinMulticastGroup(fd: fd)

        self.socketFD = fd
        self.isRunning = true

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.receivePackets()
        }
        source.setCancelHandler { [weak self] in
            if let fd = self?.socketFD, fd >= 0 {
                close(fd)
                self?.socketFD = -1
            }
        }
        source.resume()
        self.readSource = source

        print("[UdpDiscovery] Đang lắng nghe UDP & Multicast trên cổng \(LocalSendProtocol.port)")
        sendAnnouncementInternal(announce: true)
    }

    private func stopSocket() {
        isRunning = false
        readSource?.cancel()
        readSource = nil
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }
    }

    private func joinMulticastGroup(fd: Int32) {
        var mreq = ip_mreq()
        inet_pton(AF_INET, LocalSendProtocol.multicastAddress, &mreq.imr_multiaddr)

        let localIP = LocalSendProtocol.getLocalIPAddress()
        if localIP != "127.0.0.1" {
            inet_pton(AF_INET, localIP, &mreq.imr_interface)
            let res = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))
            if res == 0 {
                print("[UdpDiscovery] Đã tham gia multicast trên \(localIP)")
                return
            }
        }

        mreq.imr_interface.s_addr = INADDR_ANY.bigEndian
        let fallbackRes = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))
        if fallbackRes != 0 {
            print("[UdpDiscovery] Cảnh báo IP_ADD_MEMBERSHIP thất bại (\(errno)), tiếp tục dùng unicast/HTTP scan")
        }
    }

    private func receivePackets() {
        guard socketFD >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 8192)
        var senderAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        while true {
            let bytesRead = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(socketFD, &buffer, buffer.count, 0, saPtr, &addrLen)
                }
            }

            if bytesRead <= 0 {
                let err = errno
                if bytesRead < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                    break
                }
                print("[UdpDiscovery] Socket UDP bị đóng/lỗi (\(err)), sẽ khởi động lại...")
                stopSocket()
                queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.startSocket()
                }
                return
            }

            var ipBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = senderAddr.sin_addr
            inet_ntop(AF_INET, &addrCopy, &ipBuffer, socklen_t(INET_ADDRSTRLEN))
            let senderIP = String(cString: ipBuffer)

            let data = Data(bytes: buffer, count: bytesRead)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                processPacket(json: json, senderIP: senderIP)
            }
        }
    }

    private func processPacket(json: [String: Any], senderIP: String) {
        let senderFingerprint = json["fingerprint"] as? String ?? ""
        if senderFingerprint == self.fingerprint || senderIP == "127.0.0.1" || senderIP == LocalSendProtocol.getLocalIPAddress() {
            return
        }

        let alias = json["alias"] as? String ?? "Thiết bị LocalSend"
        let deviceModel = json["deviceModel"] as? String ?? "Unknown"
        let deviceType = json["deviceType"] as? String ?? "mobile"
        let protocolType = json["protocol"] as? String ?? "https"
        let port = json["port"] as? Int ?? Int(LocalSendProtocol.port)

        let device = Device(
            ip: senderIP,
            port: port,
            alias: alias,
            deviceModel: deviceModel,
            deviceType: deviceType,
            protocolType: protocolType,
            fingerprint: senderFingerprint
        )

        DispatchQueue.main.async {
            self.onDeviceFound(device)
        }

        // Phản hồi lại khi nhận gói announce=true
        if let announce = json["announcement"] as? Bool, announce {
            queue.async { [weak self] in
                self?.sendPacket(announce: false, targetIP: senderIP, targetPort: UInt16(port))
            }
        }
    }

    public func sendAnnouncement(announce: Bool = true, targetIP: String = LocalSendProtocol.multicastAddress, targetPort: UInt16 = LocalSendProtocol.port) {
        queue.async { [weak self] in
            self?.sendAnnouncementInternal(announce: announce, targetIP: targetIP, targetPort: targetPort)
        }
    }

    private func sendAnnouncementInternal(announce: Bool = true, targetIP: String = LocalSendProtocol.multicastAddress, targetPort: UInt16 = LocalSendProtocol.port) {
        sendPacket(announce: announce, targetIP: targetIP, targetPort: targetPort)

        // Gửi thêm broadcast tới subnet (vd 192.168.1.255) phòng trường hợp router chặn multicast
        if targetIP == LocalSendProtocol.multicastAddress {
            let localIP = LocalSendProtocol.getLocalIPAddress()
            let parts = localIP.components(separatedBy: ".")
            if parts.count == 4, localIP != "127.0.0.1" {
                let broadcastIP = "\(parts[0]).\(parts[1]).\(parts[2]).255"
                sendPacket(announce: announce, targetIP: broadcastIP, targetPort: targetPort)
            }
        }
    }

    private func sendPacket(announce: Bool, targetIP: String, targetPort: UInt16) {
        let payload: [String: Any] = [
            "alias": deviceAlias,
            "version": LocalSendProtocol.protocolVersion,
            "deviceModel": "iPhone",
            "deviceType": "mobile",
            "fingerprint": fingerprint,
            "port": Int(LocalSendProtocol.port),
            "protocol": "http",
            "download": true,
            "announcement": announce,
            "announce": announce
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }

        let sendFD = socketFD >= 0 ? socketFD : socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sendFD >= 0 else { return }
        let shouldClose = (socketFD < 0)
        defer { if shouldClose { close(sendFD) } }

        // Chỉ định interface Wi-Fi khi gửi multicast
        if targetIP == LocalSendProtocol.multicastAddress {
            let localIP = LocalSendProtocol.getLocalIPAddress()
            if localIP != "127.0.0.1" {
                var ifaceAddr = in_addr()
                inet_pton(AF_INET, localIP, &ifaceAddr)
                setsockopt(sendFD, IPPROTO_IP, IP_MULTICAST_IF, &ifaceAddr, socklen_t(MemoryLayout<in_addr>.size))
            }
        }

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = targetPort.bigEndian
        guard inet_pton(AF_INET, targetIP, &destAddr.sin_addr) == 1 else { return }

        _ = data.withUnsafeBytes { rawBuffer in
            withUnsafePointer(to: &destAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    sendto(sendFD, rawBuffer.baseAddress, data.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}
