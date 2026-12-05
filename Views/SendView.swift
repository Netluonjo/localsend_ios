import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

public struct SendView: View {
    @ObservedObject var viewModel: MainViewModel

    @State private var isShowingFilePicker = false
    @State private var isShowingTextSheet = false
    @State private var isShowingManualIPSheet = false
    @State private var inputText = ""
    @State private var manualIPInput = ""
    @State private var selectedPhotoItem: PhotosPickerItem?

    public init(viewModel: MainViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Chọn dữ liệu muốn gửi")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(Color(hex: "0F172A"))

                    // Action buttons grid
                    HStack(spacing: 12) {
                        Button(action: { isShowingFilePicker = true }) {
                            HStack {
                                Image(systemName: "doc.fill")
                                Text("Tệp tin")
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Color(hex: "0D9488"))
                            .cornerRadius(12)
                        }

                        PhotosPicker(selection: $selectedPhotoItem, matching: .any(of: [.images, .videos])) {
                            HStack {
                                Image(systemName: "photo.on.rectangle.angled")
                                Text("Ảnh / Video")
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Color(hex: "0D9488"))
                            .cornerRadius(12)
                        }
                    }

                    Button(action: { isShowingTextSheet = true }) {
                        HStack {
                            Image(systemName: "message.fill")
                            Text("Gửi Văn Bản / Tin Nhắn")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(hex: "0D9488"))
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color.white)
                        .cornerRadius(12)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color(hex: "0D9488"), lineWidth: 1.5)
                        )
                    }

                    // Selected Item Card
                    if viewModel.selectedFileURL != nil || viewModel.selectedText != nil {
                        HStack {
                            Image(systemName: viewModel.selectedText != nil ? "text.bubble.fill" : "doc.badge.arrow.up.fill")
                                .font(.system(size: 20))
                                .foregroundColor(Color(hex: "115E59"))

                            Text(selectedItemTitle)
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(Color(hex: "115E59"))
                                .lineLimit(1)

                            Spacer()

                            Button(action: { viewModel.clearSelection() }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundColor(Color(hex: "115E59").opacity(0.7))
                            }
                        }
                        .padding(14)
                        .background(Color(hex: "CCFBF1"))
                        .cornerRadius(14)
                    }

                    // Devices section header
                    HStack {
                        Text("Thiết bị xung quanh")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(Color(hex: "0F172A"))

                        Spacer()

                        Button(action: { isShowingManualIPSheet = true }) {
                            HStack(spacing: 4) {
                                Image(systemName: "plus.circle")
                                Text("Nhập IP")
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Color(hex: "0D9488"))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(hex: "CCFBF1"))
                            .cornerRadius(8)
                        }

                        Button(action: { viewModel.startScan(force: true) }) {
                            TimelineView(.animation(minimumInterval: nil, paused: !viewModel.isScanning)) { context in
                                let angle = viewModel.isScanning
                                    ? (context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.0) * 360.0)
                                    : 0.0
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundColor(Color(hex: "0D9488"))
                                    .rotationEffect(Angle(degrees: angle))
                            }
                        }
                    }
                    .padding(.top, 10)

                    // Discovered devices list
                    if viewModel.discoveredDevices.isEmpty {
                        VStack(spacing: 12) {
                            if viewModel.isScanning {
                                ProgressView()
                                    .padding(.top, 20)
                            }

                            Text(viewModel.isScanning ? "Đang quét mạng Wi-Fi tìm thiết bị..." : "Chưa tìm thấy thiết bị nào trong mạng Wi-Fi.")
                                .font(.system(size: 14))
                                .foregroundColor(Color(hex: "64748B"))
                                .multilineTextAlignment(.center)

                            if !viewModel.isScanning {
                                Button("Quét lại") {
                                    viewModel.startScan()
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .background(Color(hex: "0D9488"))
                                .cornerRadius(10)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 20)
                    } else {
                        VStack(spacing: 10) {
                            ForEach(viewModel.discoveredDevices) { device in
                                DeviceCardView(device: device) {
                                    viewModel.sendToDevice(device)
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .background(Color(hex: "F8FAFC").ignoresSafeArea())
        .onAppear {
            if viewModel.discoveredDevices.isEmpty {
                viewModel.startScan()
            }
        }
        .fileImporter(isPresented: $isShowingFilePicker, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                let accessing = url.startAccessingSecurityScopedResource()
                defer {
                    if accessing { url.stopAccessingSecurityScopedResource() }
                }
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: tempURL)
                if (try? FileManager.default.copyItem(at: url, to: tempURL)) != nil {
                    viewModel.selectFile(tempURL)
                } else {
                    viewModel.selectFile(url)
                }
            case .failure(let error):
                print("Lỗi chọn tệp: \(error)")
            }
        }
        .onChange(of: selectedPhotoItem) { newItem in
            guard let newItem = newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self) {
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("photo_\(Int(Date().timeIntervalSince1970)).jpg")
                    try? data.write(to: tempURL)
                    viewModel.selectFile(tempURL)
                }
                selectedPhotoItem = nil
            }
        }
        .sheet(isPresented: $isShowingTextSheet) {
            VStack(spacing: 16) {
                Text("Nhập Văn Bản Cần Chia Sẻ")
                    .font(.headline)
                    .padding(.top)

                TextEditor(text: $inputText)
                    .padding(8)
                    .background(Color(hex: "F8FAFC"))
                    .cornerRadius(12)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: "E2E8F0"), lineWidth: 1))
                    .frame(height: 120)

                HStack {
                    Button("Hủy") {
                        isShowingTextSheet = false
                    }
                    .foregroundColor(.gray)

                    Spacer()

                    Button("Xong") {
                        if !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            viewModel.selectText(inputText)
                            inputText = ""
                            isShowingTextSheet = false
                        }
                    }
                    .font(.headline)
                    .foregroundColor(Color(hex: "0D9488"))
                }
                .padding(.top, 8)
            }
            .padding()
            .presentationDetents([.height(250)])
        }
        .sheet(isPresented: $isShowingManualIPSheet) {
            VStack(spacing: 16) {
                Text("Nhập IP Thiết Bị Thủ Công")
                    .font(.headline)
                    .padding(.top)

                TextField("Ví dụ: 192.168.1.15", text: $manualIPInput)
                    .keyboardType(.decimalPad)
                    .padding(12)
                    .background(Color(hex: "F8FAFC"))
                    .cornerRadius(12)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: "E2E8F0"), lineWidth: 1))

                HStack {
                    Button("Hủy") {
                        isShowingManualIPSheet = false
                    }
                    .foregroundColor(.gray)

                    Spacer()

                    Button("Kết nối") {
                        let ip = manualIPInput
                        manualIPInput = ""
                        isShowingManualIPSheet = false
                        viewModel.addManualDevice(ip: ip)
                    }
                    .font(.headline)
                    .foregroundColor(Color(hex: "0D9488"))
                }
                .padding(.top, 8)
            }
            .padding()
            .presentationDetents([.height(210)])
        }
    }

    private var selectedItemTitle: String {
        if let text = viewModel.selectedText {
            return "Đã chọn tin nhắn: \"\(text)\""
        } else if let url = viewModel.selectedFileURL {
            return "Đã chọn: \(url.lastPathComponent)"
        }
        return ""
    }
}
