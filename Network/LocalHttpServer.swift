import Foundation
import Network

public struct SharedFileMetadata {
    public let url: URL
    public let fileName: String
    public let fileSize: Int64

    public init(url: URL, fileName: String, fileSize: Int64) {
        self.url = url
        self.fileName = fileName
        self.fileSize = fileSize
    }
}

private struct UploadSessionInfo {
    let senderAlias: String
    var files: [String: String] // fileId -> fileName
    var tokens: [String: String] // fileId -> token
}

public final class LocalHttpServer {
    private var listener: NWListener?
    private let stateQueue = DispatchQueue(label: "org.localsend.ios.http.state")
    private var isRunning = false
    private let deviceAlias: String
    private let fingerprint: String
    private let port: UInt16
    private let getSharedFile: () -> SharedFileMetadata?
    private let getSharedText: () -> String?
    private let onDeviceRegistered: (Device) -> Void
    private let onFileReceived: (TransferItem, URL) -> Void
    private let onTextReceived: (String, String) -> Void
    private let onStateChanged: ((Bool) -> Void)?

    private let sessionLock = NSLock()
    private var activeSessions: [String: UploadSessionInfo] = [:]

    public var isListening: Bool {
        stateQueue.sync { isRunning }
    }

    public init(
        deviceAlias: String,
        fingerprint: String,
        port: UInt16 = LocalSendProtocol.port,
        getSharedFile: @escaping () -> SharedFileMetadata?,
        getSharedText: @escaping () -> String? = { nil },
        onDeviceRegistered: @escaping (Device) -> Void,
        onFileReceived: @escaping (TransferItem, URL) -> Void,
        onTextReceived: @escaping (String, String) -> Void,
        onStateChanged: ((Bool) -> Void)? = nil
    ) {
        self.deviceAlias = deviceAlias
        self.fingerprint = fingerprint
        self.port = port
        self.getSharedFile = getSharedFile
        self.getSharedText = getSharedText
        self.onDeviceRegistered = onDeviceRegistered
        self.onFileReceived = onFileReceived
        self.onTextReceived = onTextReceived
        self.onStateChanged = onStateChanged
    }

    public func start() {
        stateQueue.async { [weak self] in
            self?.startInternal()
        }
    }

    public func stop() {
        stateQueue.async { [weak self] in
            self?.stopInternal()
        }
    }

    public func restart() {
        stateQueue.async { [weak self] in
            self?.stopInternal()
            self?.startInternal()
        }
    }

    private func startInternal() {
        guard !isRunning else { return }

        do {
            let tcpParams = NWParameters.tcp
            tcpParams.allowLocalEndpointReuse = true
            guard let endpoint = NWEndpoint.Port(rawValue: port) else {
                notifyState(false)
                return
            }
            let newListener = try NWListener(using: tcpParams, on: endpoint)
            self.listener = newListener
            self.isRunning = true

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleHttpConnection(connection)
            }

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                self.stateQueue.async {
                    guard self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        print("[LocalHttpServer] HTTP Server lắng nghe trên cổng \(self.port)")
                        self.isRunning = true
                        self.notifyState(true)
                    case .waiting(let error):
                        print("[LocalHttpServer] Đang chờ mạng/quyền Local Network: \(error)")
                        self.notifyState(false)
                    case .failed(let error):
                        print("[LocalHttpServer] Lỗi server: \(error)")
                        self.isRunning = false
                        newListener.cancel()
                        self.listener = nil
                        self.notifyState(false)
                        self.stateQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                            self?.startInternal()
                        }
                    case .cancelled:
                        self.isRunning = false
                        self.listener = nil
                        self.notifyState(false)
                    default:
                        break
                    }
                }
            }

            newListener.start(queue: .global(qos: .userInitiated))
        } catch {
            isRunning = false
            notifyState(false)
            print("[LocalHttpServer] Không thể khởi động server: \(error)")
        }
    }

    private func stopInternal() {
        isRunning = false
        listener?.cancel()
        listener = nil
        notifyState(false)
    }

    private func notifyState(_ ready: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(ready)
        }
    }

    private func handleHttpConnection(_ connection: NWConnection) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                connection.stateUpdateHandler = nil
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .utility))
        readCompleteRequest(connection: connection, accumulatedData: Data(), sentContinue: false)
    }

    private func readCompleteRequest(connection: NWConnection, accumulatedData: Data, sentContinue: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] (data, _, isComplete, error) in
            guard let self = self else { return }
            var currentData = accumulatedData
            if let data = data {
                currentData.append(data)
            }

            var didSendContinue = sentContinue
            let separator = Data([13, 10, 13, 10]) // \r\n\r\n

            if let headerRange = currentData.range(of: separator) {
                let headerData = currentData.subdata(in: 0..<headerRange.lowerBound)
                let headerString = String(data: headerData, encoding: .utf8)
                    ?? String(data: headerData, encoding: .isoLatin1)
                    ?? ""

                if !didSendContinue && headerString.lowercased().contains("expect: 100-continue") {
                    didSendContinue = true
                    if let continueData = "HTTP/1.1 100 Continue\r\n\r\n".data(using: .utf8) {
                        connection.send(content: continueData, completion: .idempotent)
                    }
                }

                let contentLength = self.parseContentLength(from: headerString)
                let bodyStart = headerRange.upperBound
                let currentBodyLength = currentData.count - bodyStart

                if currentBodyLength >= contentLength || isComplete || error != nil {
                    self.processHttpRequest(
                        connection: connection,
                        headerString: headerString,
                        bodyData: currentData.subdata(in: bodyStart..<currentData.count)
                    )
                    return
                }
            } else if isComplete || error != nil {
                connection.cancel()
                return
            }

            self.readCompleteRequest(connection: connection, accumulatedData: currentData, sentContinue: didSendContinue)
        }
    }

    private func parseContentLength(from headerString: String) -> Int {
        for line in headerString.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.starts(with: "content-length:") {
                let lengthStr = line.components(separatedBy: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
                if let length = Int(lengthStr) {
                    return max(0, length)
                }
            }
        }
        return 0
    }

    private func processHttpRequest(connection: NWConnection, headerString: String, bodyData: Data) {
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            connection.cancel()
            return
        }

        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2 else {
            connection.cancel()
            return
        }

        let method = parts[0].uppercased()
        let pathWithQuery = parts[1]
        let path = pathWithQuery.components(separatedBy: "?").first ?? pathWithQuery

        if method == "OPTIONS" {
            sendCorsPreflight(connection: connection)
            return
        }

        switch (method, path) {
        case ("GET", "/api/localsend/v2/info"):
            handleGetInfo(connection: connection)

        case ("POST", "/api/localsend/v2/register"):
            handleRegister(connection: connection, body: bodyData)

        case ("POST", "/api/localsend/v2/prepare-upload"):
            handlePrepareUpload(connection: connection, body: bodyData)

        case ("POST", "/api/localsend/v2/upload"):
            handleUpload(connection: connection, pathWithQuery: pathWithQuery, body: bodyData)

        case ("GET", "/api/localsend/v2/download"):
            handleDownload(connection: connection)

        case ("POST", "/api/web/upload"):
            handleWebUpload(connection: connection, pathWithQuery: pathWithQuery, body: bodyData)

        case ("POST", "/api/web/text"):
            handleWebText(connection: connection, body: bodyData)

        case ("GET", "/api/web/status"):
            handleWebStatus(connection: connection)

        case ("GET", "/"):
            handleWebShareUI(connection: connection)

        default:
            sendJsonResponse(connection: connection, statusCode: 404, json: ["error": "Not Found"])
        }
    }

    private func handleGetInfo(connection: NWConnection) {
        let response: [String: Any] = [
            "alias": deviceAlias,
            "version": LocalSendProtocol.protocolVersion,
            "deviceModel": "iPhone",
            "deviceType": "mobile",
            "fingerprint": fingerprint,
            "port": Int(port),
            "protocol": "http",
            "download": true
        ]
        sendJsonResponse(connection: connection, statusCode: 200, json: response)
    }

    private func handleRegister(connection: NWConnection, body: Data) {
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let senderFingerprint = json["fingerprint"] as? String ?? ""
            if senderFingerprint != self.fingerprint {
                let alias = json["alias"] as? String ?? "Thiết bị LocalSend"
                let ip = LocalSendProtocol.extractIP(from: connection.endpoint) ?? "127.0.0.1"
                let device = Device(
                    ip: ip,
                    port: json["port"] as? Int ?? Int(port),
                    alias: alias,
                    deviceModel: json["deviceModel"] as? String ?? "Unknown",
                    deviceType: json["deviceType"] as? String ?? "mobile",
                    protocolType: json["protocol"] as? String ?? "http",
                    fingerprint: senderFingerprint
                )
                DispatchQueue.main.async {
                    self.onDeviceRegistered(device)
                }
            }
        }
        sendJsonResponse(connection: connection, statusCode: 200, json: [:])
    }

    private func handlePrepareUpload(connection: NWConnection, body: Data) {
        let sessionId = UUID().uuidString
        var fileTokens: [String: String] = [:]
        var fileNames: [String: String] = [:]
        var senderAlias = "Thiết bị gửi"

        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let info = json["info"] as? [String: Any],
               let alias = info["alias"] as? String, !alias.isEmpty {
                senderAlias = alias
            }
            if let files = json["files"] as? [String: [String: Any]] {
                for (fileId, meta) in files {
                    fileTokens[fileId] = UUID().uuidString
                    if let name = meta["fileName"] as? String, !name.isEmpty {
                        fileNames[fileId] = name
                    }
                }
            }
        }

        let sessionInfo = UploadSessionInfo(senderAlias: senderAlias, files: fileNames, tokens: fileTokens)
        sessionLock.lock()
        activeSessions[sessionId] = sessionInfo
        sessionLock.unlock()

        let response: [String: Any] = [
            "sessionId": sessionId,
            "files": fileTokens
        ]
        sendJsonResponse(connection: connection, statusCode: 200, json: response)
    }

    private func handleUpload(connection: NWConnection, pathWithQuery: String, body: Data) {
        let queryParams = parseQueryString(pathWithQuery)
        let sessionId = queryParams["sessionId"] ?? ""
        let fileId = queryParams["fileId"] ?? "file_\(Int(Date().timeIntervalSince1970))"

        sessionLock.lock()
        let session = activeSessions[sessionId]
        sessionLock.unlock()

        let originalName = session?.files[fileId] ?? "received_\(fileId)"
        let senderAlias = session?.senderAlias ?? "Thiết bị gửi"

        saveReceivedFile(data: body, originalName: originalName, sender: senderAlias)
        sendJsonResponse(connection: connection, statusCode: 200, json: ["status": "ok"])
    }

    private func handleWebUpload(connection: NWConnection, pathWithQuery: String, body: Data) {
        let queryParams = parseQueryString(pathWithQuery)
        let fileName = queryParams["fileName"] ?? "web_file_\(Int(Date().timeIntervalSince1970))"

        saveReceivedFile(data: body, originalName: fileName, sender: "Trình duyệt Web")
        sendJsonResponse(connection: connection, statusCode: 200, json: [
            "status": "ok",
            "fileName": fileName,
            "size": body.count
        ])
    }

    private func handleWebText(connection: NWConnection, body: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let text = json["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendJsonResponse(connection: connection, statusCode: 400, json: ["error": "Nội dung trống"])
            return
        }

        DispatchQueue.main.async {
            self.onTextReceived("Trình duyệt Web", text)
        }
        sendJsonResponse(connection: connection, statusCode: 200, json: ["status": "ok"])
    }

    private func handleWebStatus(connection: NWConnection) {
        var payload: [String: Any] = [
            "alias": deviceAlias
        ]
        if let file = getSharedFile() {
            payload["sharedFile"] = [
                "fileName": file.fileName,
                "fileSize": file.fileSize,
                "formattedSize": ByteCountFormatter.string(fromByteCount: file.fileSize, countStyle: .file)
            ]
        }
        if let text = getSharedText(), !text.isEmpty {
            payload["sharedText"] = text
        }
        sendJsonResponse(connection: connection, statusCode: 200, json: payload)
    }

    private func saveReceivedFile(data: Data, originalName: String, sender: String) {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let localSendDir = documentsURL.appendingPathComponent("LocalSend", isDirectory: true)
        try? FileManager.default.createDirectory(at: localSendDir, withIntermediateDirectories: true)

        let safeName = URL(fileURLWithPath: originalName).lastPathComponent
        let cleanName = safeName.isEmpty ? "file_\(Int(Date().timeIntervalSince1970))" : safeName
        let targetURL = uniqueDestinationURL(in: localSendDir, fileName: cleanName)

        do {
            try data.write(to: targetURL)
        } catch {
            print("[LocalHttpServer] Lỗi lưu tệp: \(error)")
            return
        }

        let item = TransferItem(
            name: targetURL.lastPathComponent,
            size: Int64(data.count),
            senderOrReceiver: sender,
            isIncoming: true,
            status: "Hoàn tất",
            fileURL: targetURL
        )

        DispatchQueue.main.async {
            self.onFileReceived(item, targetURL)
        }
    }

    private func uniqueDestinationURL(in directory: URL, fileName: String) -> URL {
        var candidate = directory.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let base = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let newName = ext.isEmpty ? "\(base)_\(counter)" : "\(base)_\(counter).\(ext)"
            candidate = directory.appendingPathComponent(newName)
            counter += 1
        }
        return candidate
    }

    private func handleDownload(connection: NWConnection) {
        guard let shared = getSharedFile() else {
            sendJsonResponse(connection: connection, statusCode: 404, json: ["error": "No file shared"])
            return
        }

        guard let fileData = try? Data(contentsOf: shared.url) else {
            sendJsonResponse(connection: connection, statusCode: 500, json: ["error": "Cannot read file"])
            return
        }

        let encodedName = shared.fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? shared.fileName
        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: application/octet-stream",
            "Content-Disposition: attachment; filename=\"\(shared.fileName)\"; filename*=UTF-8''\(encodedName)",
            "Content-Length: \(fileData.count)",
            "Access-Control-Allow-Origin: *",
            "Connection: close",
            "\r\n"
        ].joined(separator: "\r\n")

        var responseData = headers.data(using: .utf8)!
        responseData.append(fileData)

        connection.send(content: responseData, completion: .contentProcessed({ _ in
            connection.cancel()
        }))
    }

    private func handleWebShareUI(connection: NWConnection) {
        let sharedFile = getSharedFile()
        let sharedText = getSharedText()

        let sharedSection: String
        if let file = sharedFile {
            let escapedName = htmlEscape(file.fileName)
            let formattedSize = ByteCountFormatter.string(fromByteCount: file.fileSize, countStyle: .file)
            sharedSection = """
            <div class="card card-accent">
                <div class="card-title">📦 Tệp từ iPhone sẵn sàng tải về</div>
                <p class="file-name"><b>\(escapedName)</b> <span class="muted">(\(formattedSize))</span></p>
                <a href="/api/localsend/v2/download" class="btn btn-primary">📥 Tải tệp về máy</a>
            </div>
            """
        } else if let text = sharedText, !text.isEmpty {
            let escapedText = htmlEscape(text)
            sharedSection = """
            <div class="card card-accent">
                <div class="card-title">💬 Tin nhắn từ iPhone</div>
                <pre class="text-box" id="sharedTextBox">\(escapedText)</pre>
                <button type="button" class="btn btn-primary" onclick="copySharedText()">📋 Sao chép nội dung</button>
            </div>
            """
        } else {
            sharedSection = """
            <div class="card">
                <p class="muted" style="margin:0;">Hiện tại iPhone chưa chọn tệp hoặc văn bản nào để gửi sang máy tính.</p>
            </div>
            """
        }

        let html = """
        <!DOCTYPE html>
        <html lang="vi">
        <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>LocalSend iOS — Chia sẻ 2 chiều</title>
            <style>
                * { box-sizing: border-box; }
                body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: #f1f5f9; color: #0f172a; margin: 0; padding: 16px; }
                .container { max-width: 560px; margin: 24px auto; background: #ffffff; border-radius: 20px; padding: 24px; box-shadow: 0 8px 30px rgba(15, 23, 42, 0.08); }
                h1 { color: #0d9488; font-size: 22px; margin: 0 0 6px 0; }
                .subtitle { color: #64748b; font-size: 14px; margin: 0 0 20px 0; }
                .section-header { display: flex; justify-content: space-between; align-items: center; margin: 20px 0 10px 0; }
                .section-title { font-size: 15px; font-weight: 700; color: #0f172a; }
                .card { background: #f8fafc; border: 1px solid #e2e8f0; border-radius: 14px; padding: 16px; margin-bottom: 14px; }
                .card-accent { background: #f0fdfa; border-color: #99f6e4; }
                .card-title { font-weight: 700; font-size: 15px; color: #115e59; margin-bottom: 8px; }
                .file-name { margin: 6px 0 12px 0; word-break: break-all; }
                .muted { color: #64748b; font-size: 13px; }
                .btn { display: inline-block; border: none; cursor: pointer; text-decoration: none; padding: 11px 18px; border-radius: 10px; font-weight: 600; font-size: 14px; transition: opacity 0.15s; }
                .btn:hover { opacity: 0.9; }
                .btn-primary { background: #0d9488; color: #ffffff; }
                .btn-secondary { background: #e2e8f0; color: #0f172a; padding: 6px 12px; font-size: 12px; }
                .dropzone { border: 2px dashed #0d9488; border-radius: 12px; padding: 24px 16px; text-align: center; background: #ffffff; cursor: pointer; transition: background 0.15s; }
                .dropzone.dragover { background: #f0fdfa; }
                .dropzone p { margin: 6px 0; font-size: 14px; color: #334155; }
                textarea { width: 100%; min-height: 84px; border: 1px solid #cbd5e1; border-radius: 10px; padding: 10px; font-family: inherit; font-size: 14px; resize: vertical; margin-bottom: 10px; }
                .progress-wrap { display: none; margin-top: 12px; }
                .progress-bar { width: 100%; height: 8px; background: #e2e8f0; border-radius: 999px; overflow: hidden; }
                .progress-fill { height: 100%; width: 0%; background: #0d9488; transition: width 0.1s; }
                .status-msg { margin-top: 8px; font-size: 13px; font-weight: 600; }
                .status-ok { color: #0d9488; }
                .status-err { color: #dc2626; }
                .text-box { background: #ffffff; border: 1px solid #ccfbf1; border-radius: 10px; padding: 10px; white-space: pre-wrap; word-break: break-word; font-family: inherit; margin: 8px 0 12px 0; }
            </style>
        </head>
        <body>
            <div class="container">
                <h1>📲 LocalSend iOS</h1>
                <p class="subtitle">Chia sẻ tệp &amp; tin nhắn <b>2 chiều</b> trực tiếp qua Wi-Fi nội bộ.</p>

                <!-- PHẦN 1: GỬI TỪ MÁY TÍNH SANG ĐIỆN THOẠI -->
                <div class="section-header">
                    <span class="section-title">📤 Gửi từ Máy tính → iPhone</span>
                </div>
                <div class="card">
                    <div class="dropzone" id="dropzone" onclick="document.getElementById('fileInput').click()">
                        <div style="font-size: 28px;">📁</div>
                        <p><b>Chọn tệp</b> hoặc kéo thả tệp vào đây</p>
                        <p class="muted">Hỗ trợ gửi nhiều ảnh, video, tài liệu cùng lúc</p>
                        <input type="file" id="fileInput" multiple style="display:none" onchange="handleFiles(this.files)">
                    </div>
                    <div class="progress-wrap" id="uploadProgressWrap">
                        <div class="progress-bar"><div class="progress-fill" id="uploadProgressFill"></div></div>
                        <div class="status-msg" id="uploadStatus"></div>
                    </div>
                </div>

                <div class="card">
                    <textarea id="textInput" placeholder="Nhập tin nhắn hoặc đường link để gửi sang iPhone..."></textarea>
                    <button type="button" class="btn btn-primary" onclick="sendTextToPhone()">💬 Gửi tin nhắn tới iPhone</button>
                    <div class="status-msg" id="textStatus"></div>
                </div>

                <!-- PHẦN 2: NHẬN TỪ ĐIỆN THOẠI SANG MÁY TÍNH -->
                <div class="section-header">
                    <span class="section-title">📥 Nhận từ iPhone → Máy tính</span>
                    <button type="button" class="btn btn-secondary" onclick="refreshShared()">🔄 Làm mới</button>
                </div>
                <div id="sharedFromPhone">
                    \(sharedSection)
                </div>
            </div>

            <script>
                const dropzone = document.getElementById('dropzone');
                dropzone.addEventListener('dragover', (e) => { e.preventDefault(); dropzone.classList.add('dragover'); });
                dropzone.addEventListener('dragleave', () => dropzone.classList.remove('dragover'));
                dropzone.addEventListener('drop', (e) => {
                    e.preventDefault();
                    dropzone.classList.remove('dragover');
                    if (e.dataTransfer.files.length > 0) handleFiles(e.dataTransfer.files);
                });

                async function handleFiles(files) {
                    if (!files || files.length === 0) return;
                    const wrap = document.getElementById('uploadProgressWrap');
                    const fill = document.getElementById('uploadProgressFill');
                    const status = document.getElementById('uploadStatus');
                    wrap.style.display = 'block';

                    for (let i = 0; i < files.length; i++) {
                        const file = files[i];
                        status.className = 'status-msg';
                        status.textContent = `Đang gửi (${i + 1}/${files.length}): ${file.name}...`;
                        fill.style.width = '0%';
                        try {
                            await uploadSingleFile(file, (pct) => {
                                fill.style.width = pct + '%';
                            });
                        } catch (err) {
                            status.className = 'status-msg status-err';
                            status.textContent = `Lỗi khi gửi ${file.name}: ${err.message}`;
                            return;
                        }
                    }
                    fill.style.width = '100%';
                    status.className = 'status-msg status-ok';
                    status.textContent = `✅ Đã gửi thành công ${files.length} tệp sang iPhone!`;
                    document.getElementById('fileInput').value = '';
                }

                function uploadSingleFile(file, onProgress) {
                    return new Promise((resolve, reject) => {
                        const xhr = new XMLHttpRequest();
                        xhr.open('POST', '/api/web/upload?fileName=' + encodeURIComponent(file.name), true);
                        xhr.setRequestHeader('Content-Type', 'application/octet-stream');
                        xhr.upload.onprogress = (e) => {
                            if (e.lengthComputable) {
                                onProgress(Math.round((e.loaded / e.total) * 100));
                            }
                        };
                        xhr.onload = () => {
                            if (xhr.status >= 200 && xhr.status < 300) resolve();
                            else reject(new Error('HTTP ' + xhr.status));
                        };
                        xhr.onerror = () => reject(new Error('Mất kết nối tới iPhone'));
                        xhr.send(file);
                    });
                }

                async function sendTextToPhone() {
                    const input = document.getElementById('textInput');
                    const status = document.getElementById('textStatus');
                    const text = input.value.trim();
                    if (!text) {
                        status.className = 'status-msg status-err';
                        status.textContent = 'Vui lòng nhập nội dung trước khi gửi.';
                        return;
                    }
                    try {
                        const res = await fetch('/api/web/text', {
                            method: 'POST',
                            headers: { 'Content-Type': 'application/json' },
                            body: JSON.stringify({ text })
                        });
                        if (res.ok) {
                            status.className = 'status-msg status-ok';
                            status.textContent = '✅ Đã gửi tin nhắn sang iPhone!';
                            input.value = '';
                        } else {
                            throw new Error('HTTP ' + res.status);
                        }
                    } catch (err) {
                        status.className = 'status-msg status-err';
                        status.textContent = '❌ Gửi thất bại: ' + err.message;
                    }
                }

                function copySharedText() {
                    const box = document.getElementById('sharedTextBox');
                    if (box && navigator.clipboard) {
                        navigator.clipboard.writeText(box.textContent);
                        alert('Đã sao chép nội dung!');
                    }
                }

                function escapeHtml(str) {
                    return str.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
                }

                async function refreshShared() {
                    try {
                        const res = await fetch('/api/web/status');
                        if (!res.ok) return;
                        const data = await res.json();
                        const container = document.getElementById('sharedFromPhone');
                        if (data.sharedFile) {
                            container.innerHTML = `
                                <div class="card card-accent">
                                    <div class="card-title">📦 Tệp từ iPhone sẵn sàng tải về</div>
                                    <p class="file-name"><b>${escapeHtml(data.sharedFile.fileName)}</b> <span class="muted">(${escapeHtml(data.sharedFile.formattedSize)})</span></p>
                                    <a href="/api/localsend/v2/download" class="btn btn-primary">📥 Tải tệp về máy</a>
                                </div>`;
                        } else if (data.sharedText) {
                            container.innerHTML = `
                                <div class="card card-accent">
                                    <div class="card-title">💬 Tin nhắn từ iPhone</div>
                                    <pre class="text-box" id="sharedTextBox">${escapeHtml(data.sharedText)}</pre>
                                    <button type="button" class="btn btn-primary" onclick="copySharedText()">📋 Sao chép nội dung</button>
                                </div>`;
                        } else {
                            container.innerHTML = `
                                <div class="card">
                                    <p class="muted" style="margin:0;">Hiện tại iPhone chưa chọn tệp hoặc văn bản nào để gửi sang máy tính.</p>
                                </div>`;
                        }
                    } catch (e) {}
                }
            </script>
        </body>
        </html>
        """

        guard let htmlData = html.data(using: .utf8) else {
            connection.cancel()
            return
        }

        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(htmlData.count)",
            "Connection: close",
            "\r\n"
        ].joined(separator: "\r\n")

        var responseData = headers.data(using: .utf8)!
        responseData.append(htmlData)

        connection.send(content: responseData, completion: .contentProcessed({ _ in
            connection.cancel()
        }))
    }

    private func htmlEscape(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func sendCorsPreflight(connection: NWConnection) {
        let response = [
            "HTTP/1.1 204 No Content",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type",
            "Connection: close",
            "\r\n"
        ].joined(separator: "\r\n")

        connection.send(content: response.data(using: .utf8), completion: .contentProcessed({ _ in
            connection.cancel()
        }))
    }

    private func sendJsonResponse(connection: NWConnection, statusCode: Int, json: [String: Any]) {
        let jsonData = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let statusText: String
        switch statusCode {
        case 200: statusText = "OK"
        case 400: statusText = "Bad Request"
        case 404: statusText = "Not Found"
        default: statusText = "Error"
        }
        let response = [
            "HTTP/1.1 \(statusCode) \(statusText)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(jsonData.count)",
            "Access-Control-Allow-Origin: *",
            "Connection: close",
            "\r\n"
        ].joined(separator: "\r\n")

        var fullData = response.data(using: .utf8)!
        fullData.append(jsonData)

        connection.send(content: fullData, completion: .contentProcessed({ _ in
            connection.cancel()
        }))
    }

    private func parseQueryString(_ path: String) -> [String: String] {
        var params: [String: String] = [:]
        let parts = path.components(separatedBy: "?")
        guard parts.count >= 2 else { return params }
        let queryString = parts.dropFirst().joined(separator: "?")
        for pair in queryString.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            if kv.count >= 2 {
                let key = kv[0]
                let value = kv.dropFirst().joined(separator: "=").replacingOccurrences(of: "+", with: " ")
                params[key] = value.removingPercentEncoding ?? value
            }
        }
        return params
    }
}
