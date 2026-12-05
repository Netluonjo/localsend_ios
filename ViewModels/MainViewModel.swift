import Foundation
import SwiftUI
import Combine
import Network
#if canImport(UIKit)
import UIKit
#endif

@MainActor
public final class MainViewModel: ObservableObject {
    @Published public var myAlias: String = "LocalSend (iPhone)"
    @Published public var myIP: String = "127.0.0.1"
    @Published public var discoveredDevices: [Device] = []
    @Published public var transferHistory: [TransferItem] = []
    @Published public var selectedFileURL: URL?
    @Published public var selectedText: String?
    @Published public var isScanning: Bool = false
    @Published public var isServerRunning: Bool = false
    @Published public var alertMessage: String?
    @Published public var showAlert: Bool = false

    private let fingerprint = LocalSendProtocol.certificateFingerprint
    private var udpService: UdpDiscoveryService?
    private var httpServer: LocalHttpServer?
    private var clientSender: ClientSender?
    private var deviceScanner: DeviceScanner?
    private var scanTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var announceTimer: Timer?
    private var foregroundObserver: NSObjectProtocol?

    public init() {
        self.myIP = LocalSendProtocol.getLocalIPAddress()
        self.clientSender = ClientSender(senderAlias: myAlias, senderFingerprint: fingerprint)

        setupHttpServer()
        setupUdpDiscovery()
        setupNetworkMonitor()
        setupLifecycleObservers()
        startPeriodicAnnouncement()
        startScan()
    }

    deinit {
        pathMonitor?.cancel()
        announceTimer?.invalidate()
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        scanTask?.cancel()
    }

    public func refreshNetwork() {
        self.myIP = LocalSendProtocol.getLocalIPAddress()
        httpServer?.restart()
        udpService?.restart()
        startScan(force: true)
    }

    private func setupNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let newIP = LocalSendProtocol.getLocalIPAddress()
                let ipChanged = (newIP != self.myIP)
                self.myIP = newIP

                if newIP != "127.0.0.1" && (ipChanged || !self.isServerRunning) {
                    self.httpServer?.restart()
                    self.udpService?.restart()
                    self.startScan(force: true)
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        self.pathMonitor = monitor
    }

    private func setupLifecycleObservers() {
        #if canImport(UIKit)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.myIP = LocalSendProtocol.getLocalIPAddress()
                if !(self.httpServer?.isListening ?? false) {
                    self.httpServer?.restart()
                }
                self.udpService?.restart()
                if self.discoveredDevices.isEmpty && !self.isScanning {
                    self.startScan()
                }
            }
        }
        #endif
    }

    private func startPeriodicAnnouncement() {
        announceTimer?.invalidate()
        announceTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.myIP != "127.0.0.1" {
                    self.udpService?.sendAnnouncement(announce: true)
                }
            }
        }
    }

    private func setupHttpServer() {
        httpServer = LocalHttpServer(
            deviceAlias: myAlias,
            fingerprint: fingerprint,
            port: LocalSendProtocol.port,
            getSharedFile: { [weak self] in
                guard let self = self, let url = self.selectedFileURL else { return nil }
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                return SharedFileMetadata(url: url, fileName: url.lastPathComponent, fileSize: size)
            },
            getSharedText: { [weak self] in
                self?.selectedText
            },
            onDeviceRegistered: { [weak self] device in
                self?.addOrUpdateDevice(device)
            },
            onFileReceived: { [weak self] item, url in
                self?.transferHistory.insert(item, at: 0)
                self?.showAlert(message: "Đã nhận tệp: \(item.name)")
            },
            onTextReceived: { [weak self] sender, text in
                let item = TransferItem(
                    name: "Tin nhắn: \(text)",
                    size: Int64(text.utf8.count),
                    senderOrReceiver: sender,
                    isIncoming: true
                )
                self?.transferHistory.insert(item, at: 0)
                self?.showAlert(message: "Nhận tin nhắn từ \(sender):\n\(text)")
            },
            onStateChanged: { [weak self] isReady in
                self?.isServerRunning = isReady
            }
        )
        httpServer?.start()
    }

    private func setupUdpDiscovery() {
        udpService = UdpDiscoveryService(
            deviceAlias: myAlias,
            fingerprint: fingerprint,
            onDeviceFound: { [weak self] device in
                self?.addOrUpdateDevice(device)
            }
        )
        udpService?.start()
    }

    public func startScan(force: Bool = false) {
        if isScanning {
            guard force else { return }
            scanTask?.cancel()
        }

        self.myIP = LocalSendProtocol.getLocalIPAddress()
        isScanning = true

        udpService?.sendAnnouncement(announce: true)

        let scanner = DeviceScanner(
            myIP: myIP,
            myAlias: myAlias,
            myFingerprint: fingerprint
        ) { [weak self] device in
            self?.addOrUpdateDevice(device)
        }
        self.deviceScanner = scanner

        scanTask = Task { [weak self] in
            await scanner.scan()
            guard let self = self, !Task.isCancelled else { return }
            self.isScanning = false
        }
    }

    public func addManualDevice(ip: String) {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        Task {
            let scanner = DeviceScanner(
                myIP: myIP,
                myAlias: myAlias,
                myFingerprint: fingerprint,
                timeoutRequest: 2.0,
                timeoutResource: 3.0
            ) { [weak self] device in
                self?.addOrUpdateDevice(device)
            }

            if let device = await scanner.probeSingleIP(trimmed) {
                self.addOrUpdateDevice(device)
                self.showAlert(message: "Đã kết nối với \(device.alias) (\(device.ip))")
            } else {
                self.showAlert(message: "Không tìm thấy LocalSend tại \(trimmed):\(LocalSendProtocol.port). Hãy kiểm tra lại IP và đảm bảo cả 2 máy đang dùng chung Wi-Fi.")
            }
        }
    }

    private func addOrUpdateDevice(_ device: Device) {
        if let index = discoveredDevices.firstIndex(where: { $0.ip == device.ip }) {
            discoveredDevices[index] = device
        } else {
            discoveredDevices.append(device)
        }
    }

    public func selectFile(_ url: URL) {
        self.selectedFileURL = url
        self.selectedText = nil
    }

    public func selectText(_ text: String) {
        self.selectedText = text
        self.selectedFileURL = nil
    }

    public func clearSelection() {
        self.selectedFileURL = nil
        self.selectedText = nil
    }

    public func sendToDevice(_ device: Device) {
        guard selectedFileURL != nil || selectedText != nil else {
            showAlert(message: "Vui lòng chọn tệp hoặc nhập văn bản trước khi gửi!")
            return
        }

        Task {
            let result: SendResult
            let itemName: String
            let itemSize: Int64

            if let text = selectedText {
                itemName = "Tin nhắn: \(text)"
                itemSize = Int64(text.utf8.count)
                result = await clientSender?.sendText(device: device, text: text) ?? .error("Lỗi gửi")
            } else if let fileURL = selectedFileURL {
                itemName = fileURL.lastPathComponent
                itemSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
                result = await clientSender?.sendFile(device: device, fileURL: fileURL) ?? .error("Lỗi gửi")
            } else {
                return
            }

            switch result {
            case .success:
                let historyItem = TransferItem(
                    name: itemName,
                    size: itemSize,
                    senderOrReceiver: device.alias,
                    isIncoming: false,
                    status: "Hoàn tất"
                )
                self.transferHistory.insert(historyItem, at: 0)
                self.clearSelection()
                self.showAlert(message: "Gửi thành công tới \(device.alias)!")

            case .declined:
                self.showAlert(message: "\(device.alias) đã từ chối yêu cầu nhận file!")

            case .error(let msg):
                self.showAlert(message: "Gửi thất bại: \(msg)")
            }
        }
    }

    private func showAlert(message: String) {
        self.alertMessage = message
        self.showAlert = true
    }
}
