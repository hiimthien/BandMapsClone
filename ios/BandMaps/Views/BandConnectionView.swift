import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BandConnectionView: View {
    @EnvironmentObject private var bandManager: MiBandManager
    @EnvironmentObject private var voiceService: VoiceGuidanceService
    @Environment(\.dismiss) private var dismiss

    @State private var showAuthKeyGuide = false
    @State private var showShareShortcutGuide = false
    @State private var showMiFitnessImporter = false
    @State private var importResultMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                // Live Status & Mini Preview
                Section {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(statusColor.opacity(0.18))
                                .frame(width: 48, height: 48)
                            Image(systemName: "applewatch.radiowaves.left.and.right")
                                .font(.title2)
                                .foregroundStyle(statusColor)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(bandManager.config.bandModel.rawValue)
                                .font(.headline)
                            Text(bandManager.connectionState.rawValue)
                                .font(.subheadline)
                                .foregroundStyle(statusColor)
                            if bandManager.packetsSentCount > 0 {
                                Text("Đã truyền \(bandManager.packetsSentCount) khung hình")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 12) {
                        Button {
                            bandManager.startScan()
                        } label: {
                            Label("Quét Mi Band 10", systemImage: "dot.radiowaves.left.and.right")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)

                        Button {
                            bandManager.sendTestAlertToBand()
                            if !voiceService.isMuted && bandManager.config.voiceGuidanceEnabled {
                                voiceService.speak("Kiểm tra kết nối Mi Band 10. Rẽ phải sau 80 mét vào đường Nguyễn Huệ.")
                            }
                        } label: {
                            Label("Test ngay", systemImage: "bell.badge.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    if let progress = bandManager.rpkInstallProgress {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: progress)
                                .tint(.cyan)
                            if let status = bandManager.rpkInstallStatusText {
                                Text(status)
                                    .font(.caption.bold())
                                    .foregroundStyle(.cyan)
                            }
                        }
                        .padding(.vertical, 4)
                    } else if let status = bandManager.rpkInstallStatusText {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if bandManager.connectionState == .connected {
                        Button {
                            bandManager.startBundledRpkInstall(autoTriggered: false)
                        } label: {
                            Label("Tự cài / Cập nhật BandMaps lên Mi Band 10 (qua BLE)", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                        .disabled(bandManager.rpkInstallProgress != nil)
                    }

                    Button {
                        bandManager.sendDelayedLockScreenTestAlert(delaySeconds: 5)
                    } label: {
                        Label("Test khóa màn hình (5 giây) → Mi Band 10", systemImage: "lock.iphone")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    Text("Mẹo: Bấm nút xanh trên rồi tắt màn hình iPhone ngay — sau 5 giây Mi Band 10 sẽ rung báo chỉ đường (đảm bảo đã bật thông báo BandMaps hoặc 'Ứng dụng khác' trong Mi Fitness).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Discovered BLE Devices
                if !bandManager.discoveredDevices.isEmpty {
                    Section("Thiết bị tìm thấy qua Bluetooth") {
                        ForEach(bandManager.discoveredDevices) { device in
                            Button {
                                bandManager.connect(to: device)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(device.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        HStack(spacing: 8) {
                                            Text("RSSI: \(device.rssi) dBm")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            if device.isAlreadyPairedWithSystem {
                                                Text("Đã ghép Mi Fitness")
                                                    .font(.caption2.bold())
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green.opacity(0.2), in: Capsule())
                                                    .foregroundStyle(.green)
                                            }
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                // Sync Mode & Band Model
                Section("Cấu hình thiết bị & hiển thị Mi Band 10") {
                    Picker("Dòng vòng đeo tay", selection: $bandManager.config.bandModel) {
                        ForEach(BandModel.allCases) { model in
                            Text("\(model.rawValue) (\(model.screenWidthPx)×\(model.screenHeightPx))").tag(model)
                        }
                    }

                    Picker("Chế độ đồng bộ", selection: $bandManager.config.syncMode) {
                        ForEach(BandSyncMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    Picker("Tầm nhìn bản đồ thu nhỏ", selection: $bandManager.config.miniMapZoomMeters) {
                        Text("150m (Đường hẻm / Phố đông)").tag(150)
                        Text("260m (Cân bằng - Khuyến nghị)").tag(260)
                        Text("420m (Quốc lộ / Cao tốc)").tag(420)
                    }

                    Toggle("Chế độ ngoài trời nắng (Tương phản cao)", isOn: $bandManager.config.sunlightHighContrast)

                    Text(bandManager.config.syncMode.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Xiaomi AuthKey & Phone ID
                Section {
                    Button {
                        showMiFitnessImporter = true
                    } label: {
                        Label("Tự lấy AuthKey từ Tệp → Mi Fitness", systemImage: "folder.badge.gearshape")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)

                    if let msg = importResultMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.cyan)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("AuthKey (32 ký tự Hex)")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                            if bandManager.config.isAuthKeyValid {
                                Label("Hợp lệ", systemImage: "checkmark.seal.fill")
                                    .font(.caption.bold())
                                    .foregroundStyle(.green)
                            } else if !bandManager.config.authKeyHex.isEmpty {
                                Label("Cần đủ 32 ký tự hex", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption.bold())
                                    .foregroundStyle(.orange)
                            }
                        }
                        TextField("Ví dụ: 9f3a8c... (16 bytes hex)", text: $bandManager.config.authKeyHex)
                            .font(.system(.footnote, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Device / Phone ID (từ Mi Fitness)")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        TextField("phone_id hoặc bỏ trống nếu mặc định", text: $bandManager.config.phoneId)
                            .font(.system(.footnote, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Package Vela QuickApp (.rpk)")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        TextField("com.bandmaps.vela", text: $bandManager.config.velaPackageName)
                            .font(.system(.footnote, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    DisclosureGroup("Cách lấy AuthKey từ Mi Fitness", isExpanded: $showAuthKeyGuide) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("1. Giữ Mi Band 10 ghép nối ổn định trong ứng dụng Mi Fitness chính chủ trên iPhone.")
                            Text("2. Dùng công cụ Xiaomi Cloud Tokens Extractor để trích xuất `encrypt_key` & `phone_id`.")
                            Text("3. Dán 32 ký tự `encrypt_key` vào ô AuthKey và cài `com.bandmaps.vela.rpk` vào Mi Band 10.")
                            Text("4. Nếu chưa có AuthKey, dùng chế độ 'Kết hợp' hoặc 'ANCS' và bật thông báo BandMaps trong Mi Fitness.")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    }

                    DisclosureGroup("Chia sẻ nhanh từ Google Maps / Apple Maps", isExpanded: $showShareShortcutGuide) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("• Cách 1 (Nhanh nhất): Bấm Chia sẻ → Sao chép liên kết trên Google Maps / Apple Maps, rồi bấm nút Dán 📋 trong ô tìm kiếm của BandMaps.")
                            Text("• Cách 2 (1 chạm từ Share Sheet bằng Phím tắt iOS): Mở app Phím tắt (Shortcuts) → Tạo phím tắt nhận URL từ Bảng chia sẻ → Thêm tác vụ 'Mở URL':")
                            Text("bandmaps://navigate?url=[Shortcut Input]")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.cyan)
                                .padding(6)
                                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    }
                } header: {
                    Text("Xác thực BLE Xiaomi & Liên kết chia sẻ")
                }

                // Optional Advanced Vietnam Search Keys (OSM Photon/Nominatim already works out-of-the-box!)
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Goong.io API Key (tùy chọn — chuyên địa chỉ/hẻm VN)")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        TextField("Bỏ trống để dùng OSM + Apple Maps miễn phí", text: Binding(
                            get: { bandManager.config.goongApiKey ?? "" },
                            set: { bandManager.config.goongApiKey = $0.isEmpty ? nil : $0 }
                        ))
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Google Places API Key (tùy chọn)")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        TextField("Bỏ trống nếu không cần", text: Binding(
                            get: { bandManager.config.googlePlacesApiKey ?? "" },
                            set: { bandManager.config.googlePlacesApiKey = $0.isEmpty ? nil : $0 }
                        ))
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }

                    Text("Mặc định app đã tìm song song Apple Maps + OpenStreetMap Việt Nam (Photon/Nominatim) miễn phí và hỗ trợ bấm 1 chạm nhảy sang Google Maps rồi tự bắt link vừa copy.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Tìm kiếm địa chỉ nâng cao Việt Nam")
                }

                // Navigation Alert & Voice Guidance Preferences
                Section("Giọng nói, cảnh báo rẽ & tốc độ") {
                    Toggle("Chỉ đường giọng nói tiếng Việt", isOn: $bandManager.config.voiceGuidanceEnabled)
                        .onChange(of: bandManager.config.voiceGuidanceEnabled) { _, enabled in
                            voiceService.isMuted = !enabled
                        }

                    Stepper(
                        "Báo rẽ trước: \(bandManager.config.turnAlertDistanceMeters) m",
                        value: $bandManager.config.turnAlertDistanceMeters,
                        in: 50...300,
                        step: 10
                    )

                    Stepper(
                        "Ngưỡng báo quá tốc độ: +\(bandManager.config.overspeedMarginKmh) km/h",
                        value: $bandManager.config.overspeedMarginKmh,
                        in: 0...15,
                        step: 1
                    )

                    Toggle("Rung cảnh báo trên Mi Band 10", isOn: $bandManager.config.vibrationEnabled)
                    Toggle("Rung phản hồi trên iPhone 12 Pro", isOn: $bandManager.config.phoneHapticsEnabled)
                }

                // Diagnostics Log
                Section {
                    if bandManager.logs.isEmpty {
                        Text("Chưa có nhật ký Bluetooth.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bandManager.logs.prefix(20)) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.level.rawValue)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(colorForLog(entry.level))
                                    .frame(width: 34, alignment: .leading)
                                Text(entry.message)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Nhật ký BLE & Gói tin")
                        Spacer()
                        Button("Copy") {
                            let text = bandManager.logs.prefix(40).map { "[\($0.level.rawValue)] \($0.message)" }.joined(separator: "\n")
                            UIPasteboard.general.string = text
                        }
                        .font(.caption)
                        Button("Xóa") { bandManager.clearLogs() }
                            .font(.caption)
                    }
                }

                if bandManager.connectionState == .connected || bandManager.connectionState == .handshaking {
                    Section {
                        Button("Ngắt kết nối Mi Band 10", role: .destructive) {
                            bandManager.disconnect()
                        }
                    }
                }
            }
            .navigationTitle("Kết nối Mi Band 10")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(
                isPresented: $showMiFitnessImporter,
                allowedContentTypes: [.folder, .data, .item],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    let report = MiFitnessKeyImporter.scanAll(urls: urls)
                    if let primary = report.keys.first {
                        bandManager.config.authKeyHex = primary.authKeyHex
                        bandManager.config.candidateAuthKeys = report.keys.map { $0.authKeyHex }
                        bandManager.config.syncMode = .hybrid
                        let macText = primary.mac.map { " [\($0.suffix(5))]" } ?? ""
                        importResultMessage = "Đã lấy \(report.keys.count) AuthKey\(macText) từ \(primary.sourceFilename) (quét \(report.scannedFileCount) tệp)!"
                        bandManager.log(.info, "Đã nhập \(report.keys.count) AuthKey ứng viên từ Mi Fitness (\(report.diagnostics)).")
                    } else {
                        importResultMessage = "Đã quét \(report.scannedFileCount) tệp (\(report.diagnostics)) nhưng chưa thấy encryptKey. Hãy bấm 'Mở' ngay trên thư mục 'Mi Fitness' hoặc 'MHWCahe'."
                    }
                case .failure(let error):
                    importResultMessage = "Lỗi mở Tệp: \(error.localizedDescription)"
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }

    private var statusColor: Color {
        switch bandManager.connectionState {
        case .connected: return .green
        case .ancsOnly: return .cyan
        case .scanning, .connecting, .handshaking: return .orange
        case .disconnected, .bluetoothOff: return .secondary
        }
    }

    private func colorForLog(_ level: BLELogEntry.Level) -> Color {
        switch level {
        case .info: return .cyan
        case .tx: return .green
        case .rx: return .purple
        case .warning: return .orange
        case .error: return .red
        }
    }
}
