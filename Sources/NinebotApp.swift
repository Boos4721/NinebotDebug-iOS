import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import UIKit

@main
struct NinebotDebugApp: App {
    var body: some Scene { WindowGroup { DashboardView() } }
}

struct FirmwareDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data, FirmwareFileTypes.binary] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

enum FirmwareFileTypes {
    static let binary = UTType(importedAs: "com.reawork.ninebot-firmware-binary", conformingTo: .data)
}

struct FirmwareDocumentPicker: UIViewControllerRepresentable {
    // Some file providers report BIN files using a dynamic UTI unrelated to public.data.
    // Accept file items here and validate the extension and bytes after selection.
    static let allowedContentTypes: [UTType] = [.item]
    let onCompletion: (Result<[URL], Error>) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCompletion: onCompletion, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        makePicker(delegate: context.coordinator)
    }

    func makePicker(delegate: UIDocumentPickerDelegate) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: Self.allowedContentTypes, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = delegate
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onCompletion: (Result<[URL], Error>) -> Void
        private let onCancel: () -> Void

        init(onCompletion: @escaping (Result<[URL], Error>) -> Void, onCancel: @escaping () -> Void) {
            self.onCompletion = onCompletion
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onCompletion(.success(urls))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

struct DashboardView: View {
    @StateObject private var ble = NinebotBLEController()
    @StateObject private var remote = RemoteConfigurationService()
    @StateObject private var firmwareCatalog = FirmwareCatalogService()
    @State private var selectedProfile: NinebotModelProfile?
    @AppStorage("ninebot.theme.preference") private var themePreference = "system"
    @AppStorage("ninebot.firmware.download-route") private var firmwareDownloadRoute = FirmwareDownloadRoute.default.rawValue
    @State private var firmwareDownloadTask: Task<Void, Never>?
    @State private var firmwareMeter = DownloadMeter()
    @State private var firmwareTransferName: String?
    @State private var showingLogs = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingFirmwareCache = false
    @State private var powerPeakThreshold = 50
    @State private var powerPeakEnabled = false
    @State private var throttleThreshold = 50
    @State private var throttleSource = 0
    @State private var throttleReleased = 0
    @State private var throttleFull = 0
    @State private var throttleEnabled = false
    @State private var parkingLight = LightingProtocol.State.defaults(LightingProtocol.parking)
    @State private var runningLight = LightingProtocol.State.defaults(LightingProtocol.running)
    @State private var firmwareData: Data?
    @State private var showingTFTEmulator = false
    @State private var rawBackupData: Data?
    @State private var rawBackupName = "tft-firmware-original.raw"
    @State private var firmwareName = "未选择固件"
    @State private var disFirmwareData: Data?
    @State private var disFirmwareName = "未选择固件"
    @State private var importingTFT = true
    @State private var isImporting = false
    @State private var exportDocument: FirmwareDocument?
    @State private var exportName = "tft-firmware.bin"
    @State private var showExport = false
    @State private var writeRequest: FirmwareWriteRequest?
    @State private var showDisclaimer = !UserDefaults.standard.bool(forKey: "accepted-firmware-disclaimer")
    @State private var importedFirmwareIsEncrypted = false
    @State private var firmwareNote: String?
    @State private var disFirmwareNote: String?
    @State private var pBreathRed = RGBColorValue.pBreathDefault.red
    @State private var pBreathGreen = RGBColorValue.pBreathDefault.green
    @State private var pBreathBlue = RGBColorValue.pBreathDefault.blue

    private var preferredColorScheme: ColorScheme? {
        switch themePreference {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    var body: some View {
        NavigationStack {
            TabView {
                ScrollView {
                    VStack(spacing: 18) {
                        DashboardHeader(title: "车辆诊断", symbol: "scooter", status: connectionStatus)
                        connectionCard.disabled(ble.isWritingFirmware)
                        if let serial = ble.identitySerial { identityCard(serial).transition(.opacity) }
                        bfgCard
                        vehicleDiagnosticsCard
                        footer
                    }.frame(maxWidth: 720).padding(16)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: ble.identitySerial)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .tabItem { Label("车辆", systemImage: "scooter") }

                ScrollView {
                    VStack(spacing: 18) {
                        DashboardHeader(title: "固件管理", symbol: "cpu", status: selectedProfile?.displayName ?? "尚未选择车型")
                        modelProfileCard.disabled(ble.isWritingFirmware)
                        firmwareDownloadCard
                        tftCard
                        disCard
                        footer
                    }.frame(maxWidth: 720).padding(16)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .safeAreaInset(edge: .bottom, spacing: 0) { firmwareActivity }
                .tabItem { Label("固件", systemImage: "cpu") }

                ScrollView {
                    VStack(spacing: 18) {
                        DashboardHeader(title: "控制与设置", symbol: "slider.horizontal.3", status: "版本 \(RemoteUpdateInfo.currentVersion)")
                        if selectedProfile == .mzmix2024 { lightingCard; pBreathCard; powerPeakCard; throttleCard }
                        rgbCard
                        themeCard
                        remoteSettingsCard
                        logCard
                        footer
                    }.frame(maxWidth: 720).padding(16)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .tabItem { Label("控制与设置", systemImage: "slider.horizontal.3") }
            }
            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
            .tint(Color.ninebotAccent)
            .navigationTitle("NinebotDebug")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(preferredColorScheme, for: .navigationBar)
            .fileExporter(isPresented: $showExport, document: exportDocument, contentType: .data, defaultFilename: exportName) { result in
                if case .success = result { ble.status = "固件已导出到文件 App" }
            }
            .alert("固件写入说明", isPresented: $showDisclaimer) {
                Button("我已了解") { UserDefaults.standard.set(true, forKey: "accepted-firmware-disclaimer") }
            } message: {
                Text("固件写入可能导致仪表无法启动。仅使用与你的硬件型号匹配且来源可信的固件。此工具目前尚未验证 TFT BLE 固件读取协议；提取按钮会明确报告这一限制。")
            }
            .onChange(of: ble.identitySerial) { serial in
                selectedProfile = NinebotModelProfile.suggested(for: serial)
            }
            .onChange(of: selectedProfile) { _ in
                firmwareDownloadTask?.cancel()
                if case .success = ble.firmwareNotice, ble.authenticated { ble.firmwareNotice = nil }
            }
            .onChange(of: ble.powerPeakSample) { sample in
                guard let settings = sample?.settings else { return }
                powerPeakEnabled = settings.enabled
                powerPeakThreshold = settings.thresholdPercent
            }
            .onChange(of: ble.throttleSettings) { settings in
                guard let settings else { return }
                throttleEnabled = settings.enabled
                throttleThreshold = settings.thresholdPercent
                throttleSource = settings.source
                throttleReleased = settings.releasedRaw
                throttleFull = settings.fullThrottleRaw
            }
            .onChange(of: ble.lightingStates) { states in
                if let value = states.first(where: { $0.zone == LightingProtocol.parking }) { parkingLight = value }
                if let value = states.first(where: { $0.zone == LightingProtocol.running }) { runningLight = value }
            }
            .onChange(of: ble.pBreathColor) { color in
                guard let color else { return }
                pBreathRed = color.red; pBreathGreen = color.green; pBreathBlue = color.blue
            }
            .task { await remote.refresh() }
            .task { await firmwareCatalog.refresh(preferredRoute: FirmwareDownloadRoute(rawValue: firmwareDownloadRoute) ?? .default) }
        }
        .preferredColorScheme(preferredColorScheme)
        .sheet(item: $writeRequest) { request in
            FirmwareWriteConfirmation(request: request) {
                guard writeRequest?.id == request.id else { return }
                writeRequest = nil
                let currentData = request.route == .disBLE ? disFirmwareData : firmwareData
                guard selectedProfile == request.profile, firmwareDownloadTask == nil, request.data == currentData else {
                    ble.firmwareNotice = .failure("车型或文件已变化，请重新核对固件")
                    ble.log(.write, "确认后车型或文件已变化", failed: true)
                    return
                }
                ble.writeFirmware(request.data, via: request.route, connection: request.connection)
            }
        }
        .sheet(isPresented: $showingLogs) { DiagnosticLogView(ble: ble) }
        .sheet(isPresented: $showingTFTEmulator) {
            TFTEmulatorView(firmware: firmwareData, name: firmwareName) { message, failed in
                ble.log(.emulator, message, failed: failed)
            }
        }
        .sheet(isPresented: $showingFirmwareCache) {
            FirmwareCacheView(manifest: firmwareCatalog.manifest, profile: selectedProfile) { entry, data in
                guard let kind = entry.kind, entry.canLoad(for: selectedProfile), !ble.isBusy, firmwareDownloadTask == nil else {
                    throw NinebotError.firmware("请先核对车型，并等待当前操作结束")
                }
                loadFirmware(data, fileName: entry.fileName, kind: kind, asset: entry.asset)
                ble.status = "已加载 \(entry.fileName) · 本地缓存 · SHA-256 校验通过"
                ble.firmwareNotice = .success(ble.status)
            }
        }
        .sheet(isPresented: $isImporting) {
            FirmwareDocumentPicker(onCompletion: { result in
                isImporting = false
                importFirmware(result)
            }, onCancel: { isImporting = false })
            .ignoresSafeArea()
        }
        .onOpenURL { url in
            importingTFT = true
            importFirmware(.success([url]))
        }
    }

    private var connectionStatus: String {
        if ble.isHandshaking { return "正在认证" }
        if ble.authenticated { return "已连接 · 已认证" }
        if ble.identitySerial != nil { return "已连接 · 等待认证" }
        if ble.isScanning { return "正在扫描 · \(ble.devices.count) 台设备" }
        return "等待连接"
    }

    private var connectionCard: some View {
        Panel {
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    Label(ble.authenticated ? "已认证" : "设备连接", systemImage: ble.authenticated ? "checkmark.shield.fill" : "dot.radiowaves.left.and.right")
                    .font(.headline).foregroundStyle(ble.authenticated ? .green : .primary)
                    Text(ble.status).font(.caption).foregroundStyle(.primary.opacity(0.67)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if ble.isScanning { ProgressView().tint(Color.ninebotAccent) }
            }
            HStack(spacing: 10) {
                Button { ble.scan() } label: { Label("扫描 Ninebot", systemImage: "magnifyingglass") }.buttonStyle(PrimaryButton())
                Button { ble.scan(unfiltered: true) } label: { Label("全部 BLE", systemImage: "dot.radiowaves.left.and.right") }.buttonStyle(SecondaryButton())
            }
            if !ble.devices.isEmpty {
                ForEach(ble.devices) { device in
                    Button { ble.connect(device) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.model ?? device.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                Text(device.name).font(.caption.monospaced()).foregroundStyle(.primary.opacity(0.55))
                            }
                            Spacer()
                            Text("\(device.rssi) dBm").font(.caption.monospacedDigit()).foregroundStyle(Color.ninebotAccent)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.primary.opacity(0.35))
                        }.padding(11).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(DeviceButtonStyle())
                }
            }
            HStack {
                Button { ble.loginWithSavedKey() } label: { Label("使用保存密钥认证", systemImage: "key.fill") }.buttonStyle(SecondaryButton()).disabled(ble.identitySerial == nil || ble.isHandshaking || ble.isBusy)
                Button { ble.pairTemporarily() } label: { Label("临时配对", systemImage: "link") }.buttonStyle(SecondaryButton()).disabled(ble.identitySerial == nil || ble.isHandshaking || ble.isBusy)
                Button { ble.disconnect() } label: { Image(systemName: "xmark.circle") }.buttonStyle(SecondaryButton()).accessibilityLabel("断开连接")
            }
        }
    }

    private func identityCard(_ serial: String) -> some View {
        Panel {
            Label("已识别车辆", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.headline)
            HStack { Text(NinebotModelCatalog.displayName(serial) ?? "未知车型").foregroundStyle(.primary); Spacer(); Text(serial).font(.caption.monospaced()).foregroundStyle(.primary.opacity(0.55)) }
        }
    }

    private var modelProfileCard: some View {
        Panel {
            cardTitle("车型与固件范围", subtitle: "2PDA 等共用编码需手动确认车型", icon: "scooter")
            LabeledContent("车型") {
                Picker("车型配置", selection: $selectedProfile) {
                    Text("请选择车型").tag(nil as NinebotModelProfile?)
                    ForEach(NinebotModelProfile.allCases) { profile in
                        Text(profile.displayName).tag(Optional(profile))
                    }
                }.pickerStyle(.menu).labelsHidden().tint(Color.ninebotAccent).frame(minHeight: 44)
            }
            Group {
                if let selectedProfile {
                    HStack(spacing: 12) {
                        firmwareCount(.tft, for: selectedProfile, icon: "display")
                        firmwareCount(.dis, for: selectedProfile, icon: "gauge.with.dots.needle.67percent")
                    }.transition(.opacity)
                } else {
                    Text("请对照车辆铭牌和仪表板卡选择车型。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }.animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: selectedProfile)
        }
    }

    private func firmwareCount(_ kind: FirmwareKind, for profile: NinebotModelProfile, icon: String) -> some View {
        let count = firmwareCatalog.manifest.items(for: profile, kind: kind).count
        return HStack {
            Label(kind.rawValue.uppercased(), systemImage: icon).font(.footnote.weight(.medium))
            Spacer(minLength: 3)
            Text("\(count)").font(.headline.monospacedDigit())
        }
        .foregroundStyle(Color.ninebotAccent).padding(12)
        .background(Color.ninebotAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .ignore).accessibilityLabel("\(kind.rawValue.uppercased()) 固件 \(count) 个")
    }

    private func firmwareMenu(_ kind: FirmwareKind, items: [ReleaseFirmware]) -> some View {
        Menu {
            ForEach(items) { asset in
                Button { loadReleaseFirmware(asset.fileName) } label: {
                    Text(asset.displayName)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(asset.size), countStyle: .file))
                }
            }
        } label: {
            HStack {
                Label("下载 / 加载 \(kind.rawValue.uppercased()) 固件", systemImage: "arrow.down.circle")
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }.font(.subheadline.weight(.semibold)).padding(.horizontal, 12).frame(minHeight: 46)
                .background(Color.ninebotAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }.menuOrder(.fixed).tint(Color.ninebotAccent).disabled(firmwareDownloadTask != nil || ble.isBusy)
    }

    private var firmwareActivity: some View {
        VStack(spacing: 0) {
            if let route = ble.writingRoute {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(route.rawValue).fontWeight(.semibold)
                        Spacer()
                        if let eta = ble.estimatedRemaining, eta > 0 { Text("约 \(Int(eta)) 秒").foregroundStyle(.secondary) }
                        Text("\(Int(ble.writeProgress * 100))%").fontWeight(.semibold)
                    }.font(.subheadline.monospacedDigit())
                    ProgressView(value: ble.writeProgress).tint(Color.ninebotAccent)
                    Text(ble.status).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }.padding(.horizontal, 18).padding(.vertical, 12)
            } else if firmwareDownloadTask != nil {
                DownloadActivity(meter: firmwareMeter, title: firmwareTransferName ?? "导入 BIN",
                                 preparing: firmwareTransferName == nil ? "正在读取本地文件" : "检查本地缓存") {
                    firmwareDownloadTask?.cancel()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
            } else if let notice = ble.firmwareNotice {
                TransferNoticeView(notice: notice) { ble.firmwareNotice = nil }
                    .padding(.horizontal, 18).padding(.vertical, 8)
            }
        }
        .background(.regularMaterial)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: firmwareDownloadTask != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: ble.firmwareNotice)
    }

    private var firmwareDownloadCard: some View {
        Panel {
            cardTitle("固件下载", subtitle: "自动读取 GitHub 固件清单，校验后本机缓存", icon: "arrow.down.circle")
            LabeledContent("下载线路") {
                Picker("下载源", selection: $firmwareDownloadRoute) {
                    ForEach(FirmwareDownloadRoute.allCases) { route in
                        Text(route.title).tag(route.rawValue)
                    }
                }.pickerStyle(.menu).labelsHidden().tint(Color.ninebotAccent).frame(minHeight: 44)
                    .disabled(firmwareDownloadTask != nil || firmwareCatalog.isRefreshing)
            }
            Text("连接失败时自动切换 GitHub 与代理线路。")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if firmwareCatalog.isRefreshing { ProgressView().controlSize(.small) }
                Text(firmwareCatalog.status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button { Task { await firmwareCatalog.refresh(preferredRoute: FirmwareDownloadRoute(rawValue: firmwareDownloadRoute) ?? .default) } } label: {
                    Label("刷新列表", systemImage: "arrow.clockwise")
                }.buttonStyle(SecondaryButton()).disabled(firmwareCatalog.isRefreshing || firmwareDownloadTask != nil)
                Button { showingFirmwareCache = true } label: {
                    Label("管理缓存", systemImage: "internaldrive")
                }.buttonStyle(SecondaryButton()).disabled(firmwareDownloadTask != nil || ble.isBusy)
                Spacer(minLength: 0)
                Link(destination: FirmwareAssetCatalog.repositoryPageURL) {
                    Image(systemName: "arrow.up.right.square").frame(width: 44, height: 44)
                }.accessibilityLabel("查看仓库固件目录")
            }
        }
    }

    private var bfgCard: some View {
        Panel {
            cardTitle("BFG 电池计量", subtitle: "只读诊断 · 读取电量、容量和电压配置", icon: "battery.75")
            HStack {
                Button { ble.readBFG() } label: {
                    if ble.isReadingBFG {
                        HStack { ProgressView().controlSize(.small); Text("读取中…") }
                    } else {
                        Label(ble.bfgSnapshot == nil ? "读取电池信息" : "重新读取", systemImage: "arrow.clockwise")
                    }
                }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated || ble.isBusy || ble.isHandshaking)
                if !ble.authenticated { Text("请先连接并认证车辆").font(.caption).foregroundStyle(.secondary) }
            }
            if let sample = ble.bfgSnapshot {
                VStack(spacing: 8) {
                    LabeledContent("剩余电量", value: sample.chargePercent.map { "\($0)%" } ?? "未知")
                    LabeledContent("容量档位", value: String(format: "0x%02X", sample.profile))
                    LabeledContent("档位标称容量", value: sample.nominalCapacityMAh.map { "\($0.formatted()) mAh" } ?? "未知")
                    LabeledContent("模块上报容量", value: sample.reportedCapacityMAh == .max ? "未知" : "\(sample.reportedCapacityMAh.formatted()) mAh")
                    LabeledContent("BFG 标称电压", value: sample.nominalVoltage.map { "\($0) V" } ?? "未知")
                    LabeledContent("仪表电压配置", value: sample.displayVoltage.map { "\($0) V" } ?? (sample.displayVoltageConfig == nil ? "未读取到" : "未知"))
                }.font(.subheadline.monospacedDigit())
                if sample.voltageMismatch {
                    Label("仪表与 BFG 电压配置不一致，请核对电池和仪表型号。", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Text("电压为配置值。上报容量由模块提供，不能单独用于判断电池健康。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var vehicleDiagnosticsCard: some View {
        VStack(spacing: 18) {
            Panel {
                cardTitle("仪表设置", subtitle: "支持的改写项会写入后回读验证", icon: "gauge.with.dots.needle.67percent")
                if selectedProfile == .mzmix2024 {
                    HStack {
                        Button { ble.readDisplayCap() } label: { Label("读取显示限速", systemImage: "speedometer") }.buttonStyle(SecondaryButton())
                        Button { ble.setDisplayCap(!(ble.displayCapEnabled ?? false)) } label: {
                            Label(ble.displayCapEnabled == true ? "关闭显示修复" : "开启显示修复", systemImage: "arrow.left.arrow.right")
                        }.buttonStyle(SecondaryButton()).disabled(ble.displayCapEnabled == nil)
                    }.disabled(!ble.authenticated)
                    if let value = ble.displayCapEnabled { Text(value ? "显示修复已启用 · 移除 25 km/h 数字上限" : "显示修复已关闭 · 保留原有限速显示").font(.caption).foregroundStyle(Color.ninebotAccent) }
                } else {
                    Text("先选择车型；仅对已确认支持的 DIS 固件显示专用设置项。")
                        .font(.caption).foregroundStyle(.primary.opacity(0.55))
                }
            }
            if selectedProfile == .mz3 {
                Panel {
                    cardTitle("MZ3 可控速度显示", subtitle: "需要已刷入 MZ3 30 可控速度固件", icon: "speedometer")
                    HStack {
                        Button { ble.readMZ3SpeedUnlock() } label: { Label("读取状态", systemImage: "arrow.clockwise") }.buttonStyle(SecondaryButton())
                        Button { ble.setMZ3SpeedUnlock(true) } label: { Text("解锁显示") }.buttonStyle(SecondaryButton())
                        Button { ble.setMZ3SpeedUnlock(false) } label: { Text("恢复限制") }.buttonStyle(SecondaryButton())
                    }.disabled(!ble.authenticated)
                    if let enabled = ble.mz3SpeedUnlocked { Text(enabled ? "速度显示已解锁" : "速度显示处于限制状态").font(.caption).foregroundStyle(Color.ninebotAccent) }
                }
            }
            if selectedProfile?.hasThrottleDiagnostics == true {
                Panel {
                    cardTitle("功率诊断", subtitle: "读 F4 电压/电流/功率诊断值", icon: "bolt.fill")
                    Button { ble.readPowerDiagnostic() } label: { Label("读取功率诊断", systemImage: "waveform.path.ecg") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
                    if let sample = ble.powerSample {
                        HStack { diagnosticValue("原始", sample.rawValid ? String(sample.raw) : "无效"); diagnosticValue("标准化", sample.normalizedValid ? String(sample.normalized) : "无效"); diagnosticValue("除数", sample.divisorValid ? String(sample.divisor) : "无效") }
                    }
                    Text("样本是否有效按固件状态位判断；未连接实车时不会显示模拟读数。").font(.caption2).foregroundStyle(.primary.opacity(0.45))
                }
            }
        }
    }

    private var tftCard: some View {
        Panel {
            cardTitle("TFT 仪表", subtitle: selectedProfile.map { "\($0.displayName) · \(firmwareCatalog.manifest.items(for: $0, kind: .tft).count) 个 TFT 固件" } ?? "先选车型，再加载匹配固件", icon: "display")
            if selectedProfile == .genericTFT {
                Text("小米主题、原厂原版和原厂优化版均需手动核对仪表板卡与固件版本。")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let selectedProfile, !firmwareCatalog.manifest.items(for: selectedProfile, kind: .tft).isEmpty {
                firmwareMenu(.tft, items: firmwareCatalog.manifest.items(for: selectedProfile, kind: .tft))
            }
            HStack(spacing: 10) {
                Button { ble.extractTFTFirmware() } label: { Label("提取仪表固件", systemImage: "square.and.arrow.down") }.buttonStyle(SecondaryButton()).disabled(ble.isBusy)
                Button { importingTFT = true; isImporting = true } label: { Label("导入 BIN", systemImage: "folder") }.buttonStyle(SecondaryButton()).disabled(firmwareDownloadTask != nil || ble.isBusy)
            }
            VStack(alignment: .leading, spacing: 8) {
                Button { ble.readTFTWifiInfo() } label: {
                    if ble.isReadingWiFi { HStack { ProgressView().controlSize(.small); Text("正在读取热点…") } }
                    else { Label("读取 TFT Wi-Fi", systemImage: "wifi") }
                }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated || ble.isBusy)
                if let wifi = ble.wifiInfo {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(wifi.ssid).font(.caption.weight(.semibold)).foregroundStyle(.primary)
                        Text("密码：\(wifi.password.isEmpty ? "无" : wifi.password) · TCP \(wifi.host):16868").font(.caption2.monospaced()).foregroundStyle(.primary.opacity(0.55))
                    }.textSelection(.enabled).privacySensitive()
                    Text("先在系统设置中加入该热点，保持蓝牙连接。返回后点「Wi-Fi 高速 OTA」，并允许本地网络访问。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Text("提取能力等待目标仪表 BLE 读取协议验证。当前协议未提供已验证的闪存读取命令，因此提取按钮不会探测未知指令。")
                .font(.caption).foregroundStyle(.orange.opacity(0.9)).fixedSize(horizontal: false, vertical: true)
            Divider().overlay(Color.primary.opacity(0.1))
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(firmwareName).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    if let data = firmwareData {
                        FirmwareFingerprint(data: data)
                    }
                }
                Spacer()
                if firmwareData != nil { Button { exportCurrent() } label: { Image(systemName: "square.and.arrow.up") }.buttonStyle(SecondaryButton()).accessibilityLabel("导出 TFT 固件") }
            }
            Button { showingTFTEmulator = true } label: {
                Label("QEMU 模拟启动", systemImage: "play.rectangle")
            }.buttonStyle(SecondaryButton()).disabled(firmwareDownloadTask != nil || ble.isBusy)
            Text("离线预览 TFT 2.5.15。可使用加载的 BIN（明文或 TEA 加密），也可直接选择解包后的 Out 文件夹。")
                .font(.caption).foregroundStyle(.secondary)
            if importedFirmwareIsEncrypted, let data = firmwareData, firmwareDownloadTask == nil, !ble.isWritingFirmware {
                HStack {
                    Button("TEA 解密") { decrypt(data, variant: .tea) }.buttonStyle(SecondaryButton())
                    Button("XTEA 解密") { decrypt(data, variant: .xtea) }.buttonStyle(SecondaryButton())
                }
                Button("此文件已是明文编辑版") {
                    rawBackupData = data; rawBackupName = firmwareName + ".original"
                    importedFirmwareIsEncrypted = false
                    ble.status = "已将文件作为明文编辑版；刷写前请选择 TEA 或 XTEA 加密。"
                }.buttonStyle(SecondaryButton())
            } else if let data = firmwareData, firmwareDownloadTask == nil, !ble.isWritingFirmware {
                HStack {
                    Button("TEA 加密刷写包") { encrypt(data, variant: .tea) }.buttonStyle(SecondaryButton())
                    Button("XTEA 加密刷写包") { encrypt(data, variant: .xtea) }.buttonStyle(SecondaryButton())
                }
            }
            if let firmwareNote { Text(firmwareNote).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if firmwareData != nil {
                HStack {
                    Button { confirmWrite(.tftBLE) } label: { Label("BLE 刷写", systemImage: "antenna.radiowaves.left.and.right") }.buttonStyle(PrimaryButton())
                    Button { confirmWrite(.tftWiFi) } label: { Label("Wi-Fi 高速 OTA", systemImage: "wifi") }.buttonStyle(PrimaryButton()).disabled(ble.wifiInfo == nil)
                }.disabled(!ble.authenticated || ble.isBusy || firmwareDownloadTask != nil)
                if !ble.authenticated && !ble.isWritingFirmware {
                    Text("请先在「车辆」页连接仪表并认证。切换热点后若蓝牙已断开，请重新认证并读取热点。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if ble.wifiInfo == nil && !ble.isBusy {
                    Text("要使用 Wi-Fi，请先点「读取 TFT Wi-Fi」。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let rawBackupData {
                Button {
                    exportDocument = FirmwareDocument(data: rawBackupData); exportName = rawBackupName; showExport = true
                } label: { Label("导出原始固件备份 · \(rawBackupData.count.formatted()) bytes", systemImage: "archivebox") }
                    .buttonStyle(SecondaryButton())
            }
        }
    }

    private var disCard: some View {
        Panel {
            cardTitle("DIS 仪表", subtitle: "固件写入、推荐固件与回滚", icon: "gauge.with.dots.needle.67percent")
            Text("固件型号：\(selectedProfile?.displayName ?? "未选择车型")")
                .font(.caption).foregroundStyle(.primary.opacity(0.62))
            if let selectedProfile, !firmwareCatalog.manifest.items(for: selectedProfile, kind: .dis).isEmpty {
                firmwareMenu(.dis, items: firmwareCatalog.manifest.items(for: selectedProfile, kind: .dis))
            } else { Text("先选择并核实车型配置，再加载推荐固件。").font(.caption).foregroundStyle(.orange) }
            HStack {
                Text(disFirmwareName).font(.caption).foregroundStyle(.primary.opacity(0.7)).lineLimit(1)
                Spacer()
                Button { importingTFT = false; isImporting = true } label: { Label("导入 DIS BIN", systemImage: "folder") }.buttonStyle(SecondaryButton()).disabled(firmwareDownloadTask != nil || ble.isBusy)
            }
            if disFirmwareData != nil {
                Button { confirmWrite(.disBLE) } label: { Label("刷写 DIS 固件", systemImage: "arrow.triangle.2.circlepath") }.buttonStyle(PrimaryButton()).disabled(!ble.authenticated || ble.isBusy || firmwareDownloadTask != nil)
            }
            if let disFirmwareNote { Text(disFirmwareNote).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            Text("推荐资源会在加载时核对 SHA-256；刷写前仍须确认目标车型和板卡版本。完整实时读值诊断界面尚未移植。")
                .font(.caption).foregroundStyle(.primary.opacity(0.48))
        }
    }

    private var rgbCard: some View {
        Panel {
            cardTitle("RGB 灯条", subtitle: "左右灯条颜色控制", icon: "lightbulb.led.fill")
            HStack(spacing: 10) {
                ForEach([
                    RGBPreset(name: "白色", bytes: Data([255,255,255,255])),
                    RGBPreset(name: "冰蓝", bytes: Data([20,180,255,255])),
                    RGBPreset(name: "紫色", bytes: Data([160,50,255,255])),
                    RGBPreset(name: "关闭", bytes: Data([0,0,0,255]))
                ]) { item in
                    Button(item.name) { ble.setHandleRGB(item.bytes) }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
                }
            }
        }
    }

    private var lightingCard: some View {
        VStack(spacing: 16) {
            Panel {
                cardTitle("灯条控制", subtitle: "读取和编辑 P 档灯与行车灯", icon: "lightbulb.led.fill")
                LightingZoneEditor(title: "P 档灯", state: $parkingLight)
            Divider().overlay(Color.primary.opacity(0.1))
                LightingZoneEditor(title: "行车灯", state: $runningLight)
                HStack {
                    Button { ble.readLightingSettings() } label: { Label("读取灯效", systemImage: "arrow.clockwise") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
                    Button { ble.setLightingSettings([parkingLight, runningLight]) } label: { Label("写入并验证", systemImage: "checkmark") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
                }
            }
        }
    }

    private var pBreathCard: some View {
        Panel {
            cardTitle("P 档呼吸灯颜色", subtitle: "F0 · 写入后读取回执确认", icon: "lightbulb")
            Button { ble.readPBreathColor() } label: { Label("读取当前颜色", systemImage: "arrow.clockwise") }
                .buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
            channelSlider("R", value: $pBreathRed)
            channelSlider("G", value: $pBreathGreen)
            channelSlider("B", value: $pBreathBlue)
            Button { ble.setPBreathColor(.init(red: pBreathRed, green: pBreathGreen, blue: pBreathBlue)) } label: {
                Label("写入 P 档呼吸灯颜色", systemImage: "checkmark")
            }.buttonStyle(PrimaryButton()).disabled(!ble.authenticated)
        }
    }

    private var powerPeakCard: some View {
        Panel {
            cardTitle("F5 功率峰值灯效", subtitle: "按本次启动期间学到的功率峰值触发", icon: "bolt.badge.clock")
            Toggle("启用功率峰值灯效", isOn: $powerPeakEnabled).tint(Color.ninebotAccent).foregroundStyle(.primary)
            Stepper("触发阈值 \(powerPeakThreshold)%", value: $powerPeakThreshold, in: 0...100).foregroundStyle(.primary)
            HStack {
                Button { ble.readPowerPeak() } label: { Label("读取", systemImage: "arrow.clockwise") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
                Button { ble.setPowerPeak(.init(enabled: powerPeakEnabled, thresholdPercent: powerPeakThreshold, red: 255, green: 105, blue: 180, secondRed: 0, secondGreen: 215, secondBlue: 255)) } label: { Label("写入设置", systemImage: "checkmark") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
                Button { ble.clearPowerPeak() } label: { Label("清峰值", systemImage: "trash") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
            }
            if let sample = ble.powerPeakSample {
                Text("当前 \(sample.flags & 1 != 0 ? String(sample.raw) : "无效") · 峰值 \(sample.flags & 2 != 0 ? String(sample.peak) : "尚无正值") · \(sample.percent)% · tick \(sample.tick)")
                    .font(.caption.monospaced()).foregroundStyle(Color.ninebotAccent)
            }
        }
    }

    private var throttleCard: some View {
        Panel {
            cardTitle("F2/F3 油门灯效诊断", subtitle: "MZMIX2024 油门输入校准与灯效", icon: "hand.raised.fingers.spread")
            Button { ble.readThrottleDiagnostics() } label: { Label("读取油门设置与原始输入", systemImage: "waveform.path") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated)
            Picker("输入来源", selection: $throttleSource) { Text("MCU").tag(0); Text("本机 ADC").tag(1); Text("VCU CAN").tag(2) }.pickerStyle(.segmented)
            Stepper("释放端点 \(throttleReleased)", value: $throttleReleased, in: 0...(throttleSource == 0 ? 255 : 65535))
            Stepper("满油门端点 \(throttleFull)", value: $throttleFull, in: 0...(throttleSource == 0 ? 255 : 65535))
            Stepper("触发阈值 \(throttleThreshold)%", value: $throttleThreshold, in: 0...100)
            Toggle("启用油门灯效", isOn: $throttleEnabled).tint(Color.ninebotAccent)
            Button {
                ble.setThrottleSettings(.init(enabled: throttleEnabled, thresholdPercent: throttleThreshold, source: throttleSource, red: 255, green: 105, blue: 180, releasedRaw: throttleReleased, fullThrottleRaw: throttleFull))
            } label: { Label("写入并回读", systemImage: "checkmark") }.buttonStyle(SecondaryButton()).disabled(!ble.authenticated || (throttleEnabled && throttleReleased == throttleFull))
            if let settings = ble.throttleSettings {
                Text("已保存：\(settings.enabled ? "启用" : "关闭") · 来源 \(settings.source) · 端点 \(settings.releasedRaw) → \(settings.fullThrottleRaw)").font(.caption).foregroundStyle(Color.ninebotAccent)
            }
            if let inputs = ble.throttleInputs {
                Text("MCU \(inputs.mcuHandle) · 本机 ADC \(inputs.localHandleAD) · VCU CAN \(inputs.vcuCANHandleAD) · 5V \(inputs.vcu5VAD) · 有效位 0x\(String(inputs.validMask, radix: 16))").font(.caption.monospaced()).foregroundStyle(.primary.opacity(0.6))
            }
        }
    }

    private var remoteSettingsCard: some View {
        let update = remote.state.update
        return Panel {
            cardTitle("应用更新", subtitle: "NinebotDebug · 当前版本 \(RemoteUpdateInfo.currentVersion)", icon: "arrow.down.circle")
            Button { Task { await remote.refresh() } } label: {
                if remote.state == .checking {
                    HStack { ProgressView().controlSize(.small); Text(remote.state.message) }
                } else {
                    Label("检查更新", systemImage: "arrow.clockwise")
                }
            }.buttonStyle(SecondaryButton()).disabled(remote.state == .checking)
            if remote.state != .checking {
                Text(remote.state.message).font(.subheadline)
                    .foregroundStyle(update?.forceUpdate == true ? .orange : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            IPADownloadView(state: remote.state)
            Text("IPA 未签名，下载后需自行签名安装。备用线路由 gh-proxy.com 提供。")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var themeCard: some View {
        Panel {
            cardTitle("外观主题", subtitle: "选择浅色、深色或跟随 iPhone 系统", icon: "circle.lefthalf.filled")
            Picker("主题", selection: $themePreference) {
                Text("系统").tag("system")
                Text("浅色").tag("light")
                Text("深色").tag("dark")
            }.pickerStyle(.segmented)
        }
    }

    private func diagnosticValue(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) { Text(title).font(.caption2).foregroundStyle(.primary.opacity(0.45)); Text(value).font(.caption.monospacedDigit()).foregroundStyle(Color.ninebotAccent) }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func channelSlider(_ name: String, value: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.caption.monospaced()).foregroundStyle(.primary.opacity(0.55)).frame(width: 24, alignment: .leading)
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) }), in: 0...255).tint(Color.ninebotAccent)
            Text("\(value.wrappedValue)").font(.caption.monospacedDigit()).foregroundStyle(.primary.opacity(0.7)).frame(width: 34, alignment: .trailing)
        }
    }

    private var logCard: some View {
        Panel {
            cardTitle("诊断日志", subtitle: "仅保留本次运行最近 150 条记录", icon: "list.bullet.rectangle")
            if ble.logs.isEmpty { Text("暂无日志").font(.caption).foregroundStyle(.secondary) }
            ForEach(ble.logs.prefix(3)) { entry in DiagnosticRow(entry: entry) }
            Button { showingLogs = true } label: {
                Label("查看与复制日志（\(ble.logs.count)）", systemImage: "doc.on.doc")
            }.buttonStyle(SecondaryButton()).disabled(ble.logs.isEmpty)
        }
    }

    private var footer: some View {
        Text("九号相关名称、协议及固件属于各自权利人。刷写前确认目标板和固件匹配。")
            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 16)
    }

    private func cardTitle(_ title: String, subtitle: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3.weight(.medium)).foregroundStyle(Color.ninebotAccent)
                .frame(width: 42, height: 42).background(Color.ninebotAccent.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func confirmWrite(_ route: FirmwareRoute) {
        let dis = route == .disBLE
        guard let data = dis ? disFirmwareData : firmwareData else { return }
        ble.log(.write, "\(route.rawValue) · 等待确认")
        writeRequest = FirmwareWriteRequest(route: route, data: data, name: dis ? disFirmwareName : firmwareName,
                                            profile: selectedProfile, connection: ble.connectionID,
                                            hotspot: route == .tftWiFi ? ble.wifiInfo?.ssid : nil)
    }

    private func importFirmware(_ result: Result<[URL], Error>) {
        guard firmwareDownloadTask == nil, !ble.isBusy, !showingFirmwareCache, writeRequest == nil else {
            ble.status = "请结束当前操作后重新导入"
            return
        }
        let kind: FirmwareKind = importingTFT ? .tft : .dis
        ble.firmwareNotice = nil
        firmwareTransferName = nil
        firmwareMeter.progress = nil
        firmwareDownloadTask = Task { @MainActor in
            defer { firmwareDownloadTask = nil }
            do {
                guard let url = try result.get().first else { throw CancellationError() }
                let imported = try await FirmwareReleaseDownloader.shared.importBIN(from: url, kind: kind)
                try Task.checkCancellation()
                loadFirmware(imported.data, fileName: url.lastPathComponent, kind: kind)
                ble.firmwareNotice = .success("已导入 \(url.lastPathComponent) · \(imported.source)")
                ble.log(.download, "已导入 \(kind.rawValue.uppercased()) · \(imported.data.count) 字节")
            } catch is CancellationError {
                ble.firmwareNotice = .cancelled("导入已取消")
            } catch {
                ble.firmwareNotice = .failure("导入失败：\(error.localizedDescription)")
                ble.log(.download, "导入失败", failed: true)
            }
            if let notice = ble.firmwareNotice { ble.status = notice.message }
        }
    }

    private func loadFirmware(_ data: Data, fileName: String, kind: FirmwareKind, asset: ReleaseFirmware? = nil) {
        switch kind {
        case .tft:
            firmwareData = data
            firmwareName = fileName
            rawBackupData = data
            rawBackupName = fileName + ".original"
            importedFirmwareIsEncrypted = asset?.isEncrypted ?? !data.starts(with: "D2X5".utf8)
            firmwareNote = asset?.note
        case .dis:
            disFirmwareData = data
            disFirmwareName = asset.map { $0.displayName + " · " + fileName } ?? fileName
            disFirmwareNote = asset?.note
        }
    }

    private func decrypt(_ data: Data, variant: NinebotTEAVariant) {
        do {
            rawBackupData = data
            let plain = try NinebotTEA(variant: variant).decrypt(data)
            firmwareData = plain; firmwareName = (firmwareName as NSString).deletingPathExtension + "_\(variant == .tea ? "tea" : "xtea")_decrypted.bin"
            importedFirmwareIsEncrypted = false; exportCurrent()
            ble.status = "解密成功，已生成可编辑副本；原始文件仍需单独保留备份。"
        } catch { ble.status = "解密或校验失败：\(error.localizedDescription)" }
    }

    private func encrypt(_ data: Data, variant: NinebotTEAVariant) {
        let plainName = firmwareName
        let encrypted = NinebotTEA(variant: variant).encrypt(data)
        rawBackupData = data; rawBackupName = plainName + ".editable-backup"
        firmwareData = encrypted; firmwareName = (plainName as NSString).deletingPathExtension + "_\(variant == .tea ? "tea" : "xtea")_encrypted.bin"
        importedFirmwareIsEncrypted = true
        ble.status = "已生成加密刷写包。保留明文编辑版备份，并核对仪表要求的 TEA/XTEA 变体。"
        exportCurrent()
    }

    private func loadReleaseFirmware(_ filename: String) {
        guard firmwareDownloadTask == nil, !ble.isBusy else { return }
        guard let asset = firmwareCatalog.manifest.item(named: filename) else {
            ble.status = "固件未登记于带校验值的清单：\(filename)"; return
        }
        let route = FirmwareDownloadRoute(rawValue: firmwareDownloadRoute) ?? .default
        let profile = selectedProfile
        ble.firmwareNotice = nil
        ble.log(.download, "加载 \(asset.kind.rawValue.uppercased()) · \(route.title)")
        firmwareTransferName = asset.displayName
        firmwareMeter.progress = nil
        firmwareDownloadTask = Task { @MainActor in
            defer { firmwareDownloadTask = nil }
            do {
                let result = try await FirmwareReleaseDownloader.shared.download(asset, preferredRoute: route) { progress in
                    firmwareMeter.progress = progress
                }
                try Task.checkCancellation()
                guard selectedProfile == profile else { return }
                loadFirmware(result.data, fileName: filename, kind: asset.kind, asset: asset)
                ble.status = "已加载 \(asset.displayName) · \(result.source) · SHA-256 校验通过"
                ble.firmwareNotice = .success(ble.status)
                ble.log(.download, "固件校验通过 · \(result.data.count) 字节")
            } catch is CancellationError {
                ble.firmwareNotice = .cancelled("下载已取消")
                ble.log(.download, "已取消")
            } catch {
                ble.firmwareNotice = .failure(error.localizedDescription)
                ble.log(.download, "固件下载或校验失败", failed: true)
                ble.status = error.localizedDescription
            }
        }
    }

    private func exportCurrent() {
        guard let firmwareData else { return }
        exportDocument = FirmwareDocument(data: firmwareData); exportName = firmwareName; showExport = true
    }
}

private struct FirmwareWriteRequest: Identifiable {
    let id = UUID()
    let route: FirmwareRoute
    let data: Data
    let name: String
    let profile: NinebotModelProfile?
    let connection: UUID
    let hotspot: String?
}

private struct FirmwareWriteConfirmation: View {
    let request: FirmwareWriteRequest
    let start: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            Form {
                Section("写入目标") {
                    LabeledContent("方式", value: request.route.rawValue)
                    LabeledContent("车型", value: request.profile?.displayName ?? "未选择，请手动核对")
                    if let hotspot = request.hotspot {
                        LabeledContent("仪表热点", value: hotspot).privacySensitive()
                        Text("请确认 iPhone 已加入上面的热点，并允许本地网络访问。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("固件文件") {
                    Text(request.name).textSelection(.enabled)
                    FirmwareFingerprint(data: request.data)
                }
                Section {
                    Label("固件不匹配可能导致仪表无法启动。请核对车型、仪表板卡和固件版本，并保留原厂备份。", systemImage: "exclamationmark.triangle")
                    Text("写入期间请勿切换 App、断开连接或关闭车辆电源。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button("已核对型号及备份，继续") { confirming = true }
                }
            }
            .navigationTitle("核对固件").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .alert("最后确认写入固件？", isPresented: $confirming) {
                Button("取消", role: .cancel) {}
                Button("开始写入", role: .destructive, action: start)
            } message: {
                Text("将通过 \(request.route.rawValue) 写入 \(request.name)。开始后请勿断电或断开连接。")
            }
        }.tint(Color.ninebotAccent)
    }
}

private struct DiagnosticRow: View {
    let entry: DiagnosticEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(entry.date.formatted(date: .omitted, time: .standard)).monospacedDigit()
                Text(entry.area.rawValue).bold()
                if entry.failed { Label("失败", systemImage: "exclamationmark.circle.fill").foregroundStyle(.red) }
            }.font(.caption).foregroundStyle(.secondary)
            Text(entry.message).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

private struct DiagnosticLogView: View {
    @ObservedObject var ble: NinebotBLEController
    @Environment(\.dismiss) private var dismiss
    @State private var errorsOnly = false
    @State private var clearing = false
    @State private var copied = false

    var body: some View {
        let entries = errorsOnly ? ble.logs.filter(\.failed) : ble.logs
        NavigationStack {
            List {
                Section {
                    Toggle("仅显示失败", isOn: $errorsOnly)
                    Button {
                        UIPasteboard.general.string = ble.diagnosticReport(errorsOnly: errorsOnly)
                        copied = true
                    } label: {
                        Label(copied ? "已复制" : "复制当前日志（\(entries.count)）", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }.disabled(entries.isEmpty)
                } footer: {
                    Text("复制内容包含应用及系统版本，按时间从早到晚排列。公开反馈前请再次检查个人信息。")
                }
                Section("最近记录") {
                    if entries.isEmpty { Text(errorsOnly ? "暂无失败记录" : "暂无日志").foregroundStyle(.secondary) }
                    ForEach(entries) { DiagnosticRow(entry: $0) }
                }
            }
            .navigationTitle("诊断日志").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("清空", role: .destructive) { clearing = true }.disabled(ble.logs.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .alert("清空本次运行的全部日志？", isPresented: $clearing) {
                Button("清空全部", role: .destructive) { ble.clearLogs() }
                Button("取消", role: .cancel) {}
            }
            .onChange(of: errorsOnly) { _ in copied = false }
            .onChange(of: ble.logs.first?.id) { _ in copied = false }
        }.tint(Color.ninebotAccent)
    }
}

private struct FirmwareFingerprint: View {
    let data: Data
    @State private var digest = ""

    var body: some View {
        Text("\(data.count.formatted()) bytes · SHA-256 \(digest)…")
            .font(.caption.monospaced()).foregroundStyle(.secondary)
            .task(id: data) {
                digest = ""
                let hash = await Self.fingerprint(data)
                if !Task.isCancelled { digest = hash }
            }
    }

    nonisolated private static func fingerprint(_ data: Data) async -> String {
        String(SHA256.hash(data: data).hexString.prefix(16))
    }
}

// Keep byte updates local to DownloadActivity instead of invalidating the dashboard.
final class DownloadMeter: ObservableObject {
    @Published var progress: DownloadProgress?
}

struct DownloadActivity: View {
    @ObservedObject var meter: DownloadMeter
    let title: String
    let preparing: String
    let cancel: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private var status: String {
        guard let progress = meter.progress else { return preparing }
        if progress.verifying { return "正在校验 SHA-256" }
        return progress.received == 0 ? "正在连接 \(progress.route.title)" : progress.route.title
    }

    private func transferred(_ progress: DownloadProgress) -> String {
        let total = progress.total.map { " / \(size($0))" } ?? ""
        return "\(size(progress.received))\(total)"
    }

    @ViewBuilder private var details: some View {
        if let progress = meter.progress, progress.received > 0, !progress.verifying {
            ViewThatFits(in: .horizontal) {
                Text("\(status) · \(transferred(progress))").fixedSize()
                VStack(alignment: .leading, spacing: 3) {
                    Text(status)
                    Text(transferred(progress))
                }
            }
        } else {
            Text(status)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    .truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(action: cancel) {
                    Image(systemName: "xmark.circle.fill").font(.title2).symbolRenderingMode(.hierarchical)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("取消\(title)").fixedSize()
            }
            if let progress = meter.progress, let fraction = progress.fraction, !progress.verifying {
                ProgressView(value: fraction).tint(Color.ninebotAccent)
                    .accessibilityLabel("下载进度")
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: fraction)
                    .id(progress.route)
            }
            HStack(spacing: 6) {
                Group {
                    if typeSize.isAccessibilitySize { Text(status) } else { details }
                }.font(.footnote.monospacedDigit()).foregroundStyle(.primary.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let progress = meter.progress, let fraction = progress.fraction, !progress.verifying {
                    Text("\(Int(fraction * 100))%")
                        .font(.headline.monospacedDigit()).foregroundStyle(Color.ninebotAccent)
                        .fixedSize().accessibilityHidden(true)
                } else {
                    ProgressView().controlSize(.small).tint(Color.ninebotAccent).accessibilityHidden(true)
                }
            }
            if typeSize.isAccessibilitySize, let progress = meter.progress, progress.received > 0, !progress.verifying {
                Text(transferred(progress)).font(.footnote.monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private extension TransferNotice {
    var icon: Image {
        switch self {
        case .success: return Image(systemName: "checkmark.circle.fill")
        case .cancelled: return Image(systemName: "minus.circle")
        case .failure: return Image(systemName: "exclamationmark.triangle.fill")
        }
    }

    var color: Color {
        switch self {
        case .success: return .green
        case .cancelled: return .secondary
        case .failure: return .orange
        }
    }
}

private struct TransferNoticeView: View {
    let notice: TransferNotice
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            notice.icon.foregroundStyle(notice.color).accessibilityHidden(true)
            Text(notice.message).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.callout.weight(.medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭提示")
        }
    }
}

private struct IPADownloadView: View {
    let state: RemoteConfigurationService.State
    @State private var showingNotes = false
    @State private var meter = DownloadMeter()
    @State private var task: Task<Void, Never>?
    @State private var notice: TransferNotice?
    @State private var document: FirmwareDocument?
    @State private var exporting = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if task != nil {
                DownloadActivity(meter: meter, title: FirmwareAssetCatalog.ipaURL.lastPathComponent, preparing: "获取发布页校验文件") {
                    task?.cancel()
                }
            } else if document != nil {
                Button { exporting = true } label: {
                    Label("保存 IPA 到文件", systemImage: "square.and.arrow.down")
                }.buttonStyle(PrimaryButton())
                Button("丢弃已下载的副本") { document = nil; notice = nil }.font(.footnote).frame(minHeight: 44)
            } else {
                Button(action: download) {
                    Label("下载 IPA", systemImage: "arrow.down.circle")
                }.buttonStyle(PrimaryButton()).disabled(state == .checking)
            }
            if let notice { TransferNoticeView(notice: notice) { self.notice = nil } }
            HStack {
                Menu {
                    Link("GitHub", destination: state.ipaURL)
                    Link("备用下载 · gh-proxy.com", destination: FirmwareDownloadRoute.ghProxyCom.url(for: state.ipaURL))
                } label: { Label("浏览器下载", systemImage: "safari") }
                Spacer()
                Button("发布说明") { showingNotes = true }.frame(minHeight: 44)
                    .alert("发布说明 · \(state.releaseInfo?.displayVersion ?? RemoteUpdateInfo.currentVersion)", isPresented: $showingNotes) {
                        Button("好", role: .cancel) {}
                    } message: {
                        if let info = state.releaseInfo, !info.releaseNotes.isEmpty {
                            Text(verbatim: info.releaseNotes)
                        } else { Text("该版本暂无发布说明。") }
                    }
            }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: task != nil)
        .fileExporter(isPresented: $exporting, document: document, contentType: .data,
                      defaultFilename: FirmwareAssetCatalog.ipaURL.lastPathComponent) { result in
            switch result {
            case .success:
                document = nil
                notice = .success("IPA 已保存到文件 App")
            case .failure(let error):
                notice = .failure("保存失败，\(error.localizedDescription)")
            }
        }
    }

    private func download() {
        guard task == nil else { return }
        meter.progress = nil
        notice = nil
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let data = try await AssetDownload.ipa(for: state) { meter.progress = $0 }
                try Task.checkCancellation()
                document = FirmwareDocument(data: data)
                notice = .success("SHA-256 校验通过，可以保存 IPA")
            } catch is CancellationError {
                notice = .cancelled("下载已取消")
            } catch {
                notice = .failure("下载失败，\(error.localizedDescription)")
            }
        }
    }
}

private struct FirmwareCacheView: View {
    let manifest: FirmwareManifest
    let profile: NinebotModelProfile?
    let onLoad: (FirmwareCacheEntry, Data) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [FirmwareCacheEntry] = []
    @State private var isBusy = false
    @State private var message: String?
    @State private var deleting: FirmwareCacheEntry?
    @State private var confirmingDeletion = false
    @State private var exportDocument: FirmwareDocument?
    @State private var exportName = ""
    @State private var showingExport = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("\(entries.count) 个固件", value: sizeLabel(entries.reduce(0) { $0 + $1.size }))
                    if entries.isEmpty && !isBusy {
                        Text("下载或导入 BIN 后，可在这里离线加载和导出。")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("系统可能清理缓存。请另存重要文件。加载只替换固件页的当前文件，不会写入车辆。")
                }
                cacheSection("导入的固件", entries.filter(\.isImport))
                cacheSection("下载的固件", entries.filter { !$0.isImport })
                if !entries.isEmpty {
                    Button("清空全部固件缓存", role: .destructive) {
                        deleting = nil
                        confirmingDeletion = true
                    }
                }
            }
            .disabled(isBusy)
            .navigationTitle("固件缓存")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() }.disabled(isBusy) }
                ToolbarItem(placement: .primaryAction) { if isBusy { ProgressView() } }
            }
            .interactiveDismissDisabled(isBusy)
            .task(id: profile) { await refresh() }
            .alert(deleting == nil ? "清空全部固件缓存？" : "删除这份缓存？", isPresented: $confirmingDeletion) {
                Button("取消", role: .cancel) {}
                Button(deleting == nil ? "全部清空" : "删除", role: .destructive) {
                    let entry = deleting
                    Task { await remove(entry) }
                }
            } message: {
                Text("\(deleting?.fileName ?? "共 \(entries.count) 个下载和导入的固件")\n只删除缓存副本，原文件、已导出的备份和当前加载的内容会保留。")
            }
            .alert("固件缓存", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(message ?? "") }
            .fileExporter(isPresented: $showingExport, document: exportDocument, contentType: FirmwareFileTypes.binary,
                          defaultFilename: exportName) { result in
                exportDocument = nil
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                    message = "导出失败：\(error.localizedDescription)"
                }
            }
        }
    }

    @ViewBuilder private func cacheSection(_ title: String, _ files: [FirmwareCacheEntry]) -> some View {
        if !files.isEmpty {
            Section(title) {
                ForEach(files) { entry in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(entry.fileName).font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(entry.kind?.rawValue.uppercased() ?? "未知类型") · \(sizeLabel(entry.size)) · \(entry.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("SHA-256 \(entry.sha256.prefix(16))…").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        if !entry.canLoad(for: profile) {
                            Text(entry.asset.map { "请先选择适用车型 · " + $0.profiles.map { NinebotModelProfile(rawValue: $0)?.displayName ?? $0 }.joined(separator: "、") } ?? "清单中没有这份固件，仅可导出或删除。")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        HStack(spacing: 24) {
                            Button("加载") { Task { await read(entry, export: false) } }
                                .disabled(!entry.canLoad(for: profile))
                            Button("导出 BIN") { Task { await read(entry, export: true) } }
                            Spacer()
                            Button("删除", role: .destructive) {
                                deleting = entry
                                confirmingDeletion = true
                            }
                        }.buttonStyle(.borderless).font(.subheadline).padding(.top, 4)
                    }.padding(.vertical, 4)
                }
            }
        }
    }

    private func sizeLabel(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func refresh() async {
        do {
            let items = try await FirmwareReleaseDownloader.shared.cacheEntries(manifest: manifest, profile: profile)
            if !Task.isCancelled { entries = items }
        } catch { message = error.localizedDescription }
    }

    private func read(_ entry: FirmwareCacheEntry, export: Bool) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let data = try await FirmwareReleaseDownloader.shared.cachedData(for: entry)
            if export {
                exportName = entry.fileName
                exportDocument = FirmwareDocument(data: data)
                showingExport = true
            } else {
                try onLoad(entry, data)
                dismiss()
            }
        } catch {
            message = error.localizedDescription
            await refresh()
        }
    }

    private func remove(_ entry: FirmwareCacheEntry?) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            if let entry { try await FirmwareReleaseDownloader.shared.removeCached(entry) }
            else { try await FirmwareReleaseDownloader.shared.clearCache() }
        } catch { message = "删除失败：\(error.localizedDescription)" }
        await refresh()
    }
}

private struct LightingZoneEditor: View {
    let title: String
    @Binding var state: LightingProtocol.State

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
            Picker("灯效模式", selection: Binding(get: { state.mode }, set: { state.mode = $0 })) {
                Text("常亮").tag(LightingProtocol.solid)
                Text("爆闪").tag(LightingProtocol.strobe)
                Text("呼吸").tag(LightingProtocol.breathing)
                Text("双色交替").tag(LightingProtocol.alternating)
                Text("彩虹").tag(LightingProtocol.rainbow)
            }.pickerStyle(.segmented)
            channelRow("R", value: $state.red)
            channelRow("G", value: $state.green)
            channelRow("B", value: $state.blue)
            if state.mode == LightingProtocol.alternating {
                Text("第二颜色").font(.caption).foregroundStyle(.primary.opacity(0.6))
                channelRow("R₂", value: $state.secondRed)
                channelRow("G₂", value: $state.secondGreen)
                channelRow("B₂", value: $state.secondBlue)
            }
            if state.mode == LightingProtocol.strobe {
                Stepper("爆闪频率 \(state.strobeHz) Hz", value: $state.strobeHz, in: 1...10)
                    .font(.caption).foregroundStyle(.primary.opacity(0.7))
            }
        }
    }

    private func channelRow(_ name: String, value: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.caption.monospaced()).foregroundStyle(.primary.opacity(0.55)).frame(width: 24, alignment: .leading)
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) }), in: 0...255)
                .tint(Color.ninebotAccent)
            Text("\(value.wrappedValue)").font(.caption.monospacedDigit()).foregroundStyle(.primary.opacity(0.7)).frame(width: 34, alignment: .trailing)
        }
    }
}

struct DashboardHeader: View {
    let title: String
    let symbol: String
    let status: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(status).font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(Color.ninebotAccent).id(status).transition(.opacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: status)
            }
            Spacer(minLength: 0)
            if !typeSize.isAccessibilitySize {
                ZStack {
                    Circle().trim(from: 0, to: 0.75)
                        .stroke(style: StrokeStyle(lineWidth: 5, lineCap: .butt, dash: [2, 5]))
                        .rotationEffect(.degrees(135)).opacity(0.5)
                    Image(systemName: symbol).font(.title2.weight(.semibold))
                }.frame(width: 56, height: 56).foregroundStyle(Color.ninebotAccent).accessibilityHidden(true)
            }
        }.padding(.horizontal, 4).padding(.vertical, 6)
    }
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(alignment: .leading, spacing: 13) { content }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5).allowsHitTesting(false))
    }
}

struct PressFeedback: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content.scaleEffect(pressed && !reduceMotion ? 0.975 : 1)
            .opacity(enabled ? (pressed ? 0.74 : 1) : 0.48)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: pressed)
    }
}

private struct DeviceButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PressFeedback(pressed: configuration.isPressed))
    }
}

struct PrimaryButton: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.semibold))
            .foregroundStyle(colorScheme == .dark ? Color.black : .white)
            .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 46)
            .background(Color.ninebotAccent, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(Rectangle()).modifier(PressFeedback(pressed: configuration.isPressed))
    }
}
struct SecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.footnote.weight(.semibold)).foregroundStyle(.primary)
            .padding(.horizontal, 10).padding(.vertical, 8).frame(minWidth: 44, minHeight: 44)
            .background(Color.primary.opacity(0.064), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle()).modifier(PressFeedback(pressed: configuration.isPressed))
    }
}

extension Color {
    static let ninebotAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.32, green: 0.87, blue: 0.82, alpha: 1)
            : UIColor(red: 0.01, green: 0.38, blue: 0.39, alpha: 1)
    })
}

private struct RGBPreset: Identifiable {
    let name: String
    let bytes: Data
    var id: String { name }
}
