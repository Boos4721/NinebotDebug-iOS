import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

@main
struct NinebotDebugApp: App {
    var body: some Scene { WindowGroup { DashboardView() } }
}

struct FirmwareDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct DashboardView: View {
    @StateObject private var ble = NinebotBLEController()
    @State private var selectedFile: URL?
    @State private var firmwareData: Data?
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
    @State private var confirmationStage = 0
    @State private var confirmingTFT = true
    @State private var showWriteAlert = false
    @State private var showDisclaimer = !UserDefaults.standard.bool(forKey: "accepted-firmware-disclaimer")
    @State private var progress = 0.0
    @State private var importedFirmwareIsEncrypted = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    header
                    connectionCard
                    if let serial = ble.identitySerial { identityCard(serial) }
                    tftCard
                    disCard
                    rgbCard
                    logCard
                    footer
                }.padding(16)
            }
            .background(Color(red: 0.035, green: 0.047, blue: 0.071).ignoresSafeArea())
            .navigationTitle("九号仪表调试")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .fileImporter(isPresented: $isImporting, allowedContentTypes: [.data], allowsMultipleSelection: false, onCompletion: importFirmware)
            .fileExporter(isPresented: $showExport, document: exportDocument, contentType: .data, defaultFilename: exportName) { result in
                if case .success = result { ble.status = "固件已导出到文件 App" }
            }
            .alert("固件写入风险确认", isPresented: $showWriteAlert) {
                Button(confirmationStage == 0 ? "我已确认设备型号，继续" : "最后确认：开始写入", role: .destructive) {
                    if confirmationStage == 0 { confirmationStage = 1; showWriteAlert = true }
                    else {
                        confirmationStage = 0
                        if confirmingTFT, let firmwareData { ble.writeTFTFirmware(firmwareData) { progress = $0 } }
                        if !confirmingTFT, let disFirmwareData { ble.writeDISFirmware(disFirmwareData) { progress = $0 } }
                    }
                }
                Button("取消", role: .cancel) { confirmationStage = 0 }
            } message: {
                Text(confirmationStage == 0
                     ? "目标：\(confirmingTFT ? "五寸 TFT Z019CYX25E8C8297 v341" : "DIS 仪表")。固件不匹配可能导致仪表无法启动。确认已有可恢复的原厂备份。"
                     : "再次确认你已核对固件来源、目标型号和恢复方案。写入过程中不要断开电源或蓝牙。")
            }
            .alert("固件写入说明", isPresented: $showDisclaimer) {
                Button("我已了解") { UserDefaults.standard.set(true, forKey: "accepted-firmware-disclaimer") }
            } message: {
                Text("固件写入可能导致仪表无法启动。仅使用与你的硬件型号匹配且来源可信的固件。此工具目前尚未验证 TFT BLE 固件读取协议；提取按钮会明确报告这一限制。")
            }
        }
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text("NINEBOT / TFT LAB").font(.system(size: 11, weight: .bold, design: .rounded)).tracking(2).foregroundStyle(.cyan)
                Text("仪表维护工具").font(.system(size: 27, weight: .bold, design: .rounded)).foregroundStyle(.white)
            }
            Spacer()
            Image(systemName: "waveform.path.ecg.rectangle").font(.system(size: 28)).foregroundStyle(.cyan).padding(13).background(.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
        }.padding(.top, 6)
    }

    private var connectionCard: some View {
        Panel {
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    Label(ble.authenticated ? "已认证" : "设备连接", systemImage: ble.authenticated ? "checkmark.shield.fill" : "dot.radiowaves.left.and.right")
                        .font(.headline).foregroundStyle(ble.authenticated ? .green : .white)
                    Text(ble.status).font(.caption).foregroundStyle(.white.opacity(0.67)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if ble.isScanning { ProgressView().tint(.cyan) }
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
                                Text(device.model ?? device.name).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                                Text(device.name).font(.caption.monospaced()).foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer()
                            Text("\(device.rssi) dBm").font(.caption.monospacedDigit()).foregroundStyle(.cyan)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.white.opacity(0.35))
                        }.padding(11).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain)
                }
            }
            HStack {
                Button { ble.loginWithSavedKey() } label: { Label("使用保存密钥认证", systemImage: "key.fill") }.buttonStyle(SecondaryButton()).disabled(ble.identitySerial == nil)
                Button { ble.pairTemporarily() } label: { Label("临时配对", systemImage: "link") }.buttonStyle(SecondaryButton()).disabled(ble.identitySerial == nil)
                Button { ble.disconnect() } label: { Image(systemName: "xmark.circle") }.buttonStyle(SecondaryButton())
            }
        }
    }

    private func identityCard(_ serial: String) -> some View {
        Panel {
            Label("已识别车辆", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.headline)
            HStack { Text(NinebotModelCatalog.displayName(serial) ?? "未知车型").foregroundStyle(.white); Spacer(); Text(serial).font(.caption.monospaced()).foregroundStyle(.white.opacity(0.55)) }
        }
    }

    private var tftCard: some View {
        Panel {
            cardTitle("五寸 TFT 仪表", subtitle: "Z019CYX25E8C8297 · v341", icon: "display")
            HStack(spacing: 10) {
                Button { loadRecommendedTFT() } label: { Label("原厂 v341", systemImage: "checkmark.shield") }.buttonStyle(SecondaryButton())
                Button { ble.extractTFTFirmware() } label: { Label("提取仪表固件", systemImage: "square.and.arrow.down") }.buttonStyle(SecondaryButton())
                Button { importingTFT = true; isImporting = true } label: { Label("导入 BIN", systemImage: "folder") }.buttonStyle(SecondaryButton())
            }
            Text("提取能力等待目标仪表 BLE 读取协议验证。当前源码没有读取命令，因此提取按钮不会向仪表发送未验证指令。")
                .font(.caption).foregroundStyle(.orange.opacity(0.9)).fixedSize(horizontal: false, vertical: true)
            Divider().overlay(.white.opacity(0.1))
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(firmwareName).font(.subheadline.weight(.medium)).foregroundStyle(.white)
                    if let data = firmwareData {
                        Text("\(data.count.formatted()) bytes · SHA-256 \(String(SHA256.hash(data: data).hexString.prefix(16)))…")
                            .font(.caption2.monospaced()).foregroundStyle(.white.opacity(0.5))
                    }
                }
                Spacer()
                if firmwareData != nil { Button { exportCurrent() } label: { Image(systemName: "square.and.arrow.up") }.buttonStyle(SecondaryButton()) }
            }
            if importedFirmwareIsEncrypted, let data = firmwareData {
                HStack {
                    Button("TEA 解密") { decrypt(data, variant: .tea) }.buttonStyle(SecondaryButton())
                    Button("XTEA 解密") { decrypt(data, variant: .xtea) }.buttonStyle(SecondaryButton())
                }
                Button("此文件已是明文编辑版") {
                    rawBackupData = data; rawBackupName = firmwareName + ".original"
                    importedFirmwareIsEncrypted = false
                    ble.status = "已将文件作为明文编辑版；刷写前请选择 TEA 或 XTEA 加密。"
                }.buttonStyle(SecondaryButton())
            } else if let data = firmwareData {
                HStack {
                    Button("TEA 加密刷写包") { encrypt(data, variant: .tea) }.buttonStyle(SecondaryButton())
                    Button("XTEA 加密刷写包") { encrypt(data, variant: .xtea) }.buttonStyle(SecondaryButton())
                }
            }
            if firmwareData != nil {
                Button { confirmingTFT = true; confirmationStage = 0; showWriteAlert = true } label: {
                    Label("刷写 TFT 固件", systemImage: "arrow.triangle.2.circlepath.circle.fill").frame(maxWidth: .infinity)
                }.buttonStyle(PrimaryButton()).disabled(!ble.authenticated || ble.isBusy)
                if ble.isBusy { ProgressView(value: progress).tint(.cyan) }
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
            Text("固件型号：MZMIX2024 · MZ3 30 · Mmax2 110P · MZ MIX 25")
                .font(.caption).foregroundStyle(.white.opacity(0.62))
            Menu {
                Button("MZMIX2024 · 原厂 + 时间电压 V1") { loadRecommendedDIS("DIS_WMDLB25FKA0960_v601_time_voltage_v1_blueEncrypt.bin", label: "MZMIX2024 原厂 + 时间电压 V1", hash: "406b2d3bc67ca73159d2308975d3db827d80671427859fbf133c3147034d803a") }
                Button("MZMIX2024 · 原厂 + 时间电压 V2") { loadRecommendedDIS("DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin", label: "MZMIX2024 原厂 + 时间电压 V2", hash: "9374be930b5c176270a3c2e0001a9fbfe8b1ac5095c890a1db170822beaf23e5") }
                Button("MZMIX2024 · 仅速度显示解锁") { loadRecommendedDIS("DIS_WMDLB25FKA0960_v601_speed.bin", label: "MZMIX2024 速度显示解锁", hash: "896707acff852ba2c8902ad6c9b424690130e72b3b2f5094ea0f0b3939b99973") }
                Button("MZ3 30 · 原厂") { loadRecommendedDIS("MZ3_30_original.bin", label: "MZ3 30 原厂", hash: "05ce8df3d7e987291254e627da1e5dcac31f27fdbb03bb125ce5d23c099cd1ac") }
                Button("MZ3 30 · 速度解锁") { loadRecommendedDIS("MZ3_30_speed.bin", label: "MZ3 30 速度解锁", hash: "120cae28f60ea52fcf0f595800867916f84127822aebfc741eb09438649a6d24") }
                Button("Mmax2 110P · 原厂") { loadRecommendedDIS("MMAX2_110P_stock.bin", label: "Mmax2 110P 原厂", hash: "412b037f2ddc043316cfb90625535be7cca685c630ff4b65d0d29f38c536d28c") }
                Button("Mmax2 110P · 速度解锁") { loadRecommendedDIS("MMAX2_110P_speed.bin", label: "Mmax2 110P 速度解锁", hash: "0e463517e5e06d547525681e459807b21bc81496dd5c38d7d322e5e330a82641") }
                Button("MZ MIX 25 · 原厂") { loadRecommendedDIS("MZMIX25_stock.bin", label: "MZ MIX 25 原厂", hash: "10c06f9fb2fafeeefa9d6b5b5f2a23a571afa5b0392d961de9343c7299b835fe") }
                Button("MZ MIX 25 · 速度解锁") { loadRecommendedDIS("MZMIX25_speed.bin", label: "MZ MIX 25 速度解锁", hash: "c0023c8fbddc0ad9cc258203511becc8228633adf437f8a322c0b1369bc519bc") }
            } label: { Label("选择推荐 DIS 固件", systemImage: "chevron.down.circle").font(.caption.weight(.semibold)).foregroundStyle(.cyan) }
            HStack {
                Text(disFirmwareName).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                Spacer()
                Button { importingTFT = false; isImporting = true } label: { Label("导入 DIS BIN", systemImage: "folder") }.buttonStyle(SecondaryButton())
            }
            if disFirmwareData != nil {
                Button { confirmingTFT = false; confirmationStage = 0; showWriteAlert = true } label: { Label("刷写 DIS 固件", systemImage: "arrow.triangle.2.circlepath") }.buttonStyle(PrimaryButton()).disabled(!ble.authenticated || ble.isBusy)
            }
            Text("推荐资源会在加载时核对 SHA-256；刷写前仍须确认目标车型和板卡版本。完整实时读值诊断界面尚未移植。")
                .font(.caption).foregroundStyle(.white.opacity(0.48))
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

    private var logCard: some View {
        Panel {
            cardTitle("连接日志", subtitle: "BLE 状态与操作信息", icon: "text.alignleft")
            if ble.logs.isEmpty { Text("暂无日志").font(.caption).foregroundStyle(.white.opacity(0.45)) }
            ForEach(Array(ble.logs.prefix(8).enumerated()), id: \.offset) { _, line in Text(line).font(.caption2.monospaced()).foregroundStyle(.white.opacity(0.6)).frame(maxWidth: .infinity, alignment: .leading) }
        }
    }

    private var footer: some View {
        Text("九号相关名称、协议及固件属于各自权利人。刷写前确认目标板和固件匹配。")
            .font(.caption2).foregroundStyle(.white.opacity(0.35)).multilineTextAlignment(.center).padding(.horizontal, 16)
    }

    private func cardTitle(_ title: String, subtitle: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 19, weight: .semibold)).foregroundStyle(.cyan).frame(width: 42, height: 42).background(.cyan.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) { Text(title).font(.headline).foregroundStyle(.white); Text(subtitle).font(.caption).foregroundStyle(.white.opacity(0.5)) }
            Spacer()
        }
    }

    private func importFirmware(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard !data.isEmpty else { throw NinebotError.firmware("选择的固件文件为空") }
            selectedFile = url
            if importingTFT { firmwareData = data; firmwareName = url.lastPathComponent; rawBackupData = data; rawBackupName = url.lastPathComponent + ".original"; importedFirmwareIsEncrypted = true }
            else { disFirmwareData = data; disFirmwareName = url.lastPathComponent }
            ble.status = "固件已导入 · \(data.count) bytes · SHA-256 \(SHA256.hash(data: data).hexString)"
        } catch { ble.status = "导入失败：\(error.localizedDescription)" }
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

    private func loadRecommendedTFT() {
        let filename = "TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin"
        guard let url = Bundle.main.url(forResource: filename, withExtension: nil, subdirectory: "FirmwareAssets"),
              let data = try? Data(contentsOf: url), data.count == 1_791_280,
              SHA256.hash(data: data).hexString == "6610f143cc2c11b0ede7815db923e775f0751aea42653995b7eb063c02583bfa" else {
            ble.status = "内置 TFT 原厂固件缺失或 SHA-256 校验失败"; return
        }
        firmwareData = data; rawBackupData = data; firmwareName = filename; rawBackupName = filename + ".backup"; importedFirmwareIsEncrypted = true
        ble.status = "已加载并验证原厂 TFT v341 · SHA-256 OK"
    }

    private func loadRecommendedDIS(_ filename: String, label: String, hash: String) {
        guard let url = Bundle.main.url(forResource: filename, withExtension: nil, subdirectory: "FirmwareAssets"),
              let data = try? Data(contentsOf: url), SHA256.hash(data: data).hexString == hash else {
            ble.status = "DIS 固件缺失或 SHA-256 校验失败"; return
        }
        disFirmwareData = data; disFirmwareName = label + " · " + filename
        ble.status = "已加载并验证 \(label) · SHA-256 OK"
    }

    private func exportCurrent() {
        guard let firmwareData else { return }
        exportDocument = FirmwareDocument(data: firmwareData); exportName = firmwareName; showExport = true
    }
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View { VStack(alignment: .leading, spacing: 13) { content }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(Color(red: 0.075, green: 0.09, blue: 0.12), in: RoundedRectangle(cornerRadius: 20)).overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.055), lineWidth: 1)) }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.font(.caption.weight(.semibold)).foregroundStyle(Color.black.opacity(0.9)).padding(.horizontal, 13).padding(.vertical, 11).frame(maxWidth: .infinity).background(Color.cyan.opacity(configuration.isPressed ? 0.7 : 0.95), in: RoundedRectangle(cornerRadius: 12)).scaleEffect(configuration.isPressed ? 0.98 : 1) }
}
struct SecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.9)).padding(.horizontal, 12).padding(.vertical, 10).background(.white.opacity(configuration.isPressed ? 0.12 : 0.065), in: RoundedRectangle(cornerRadius: 11)) }
}

private struct RGBPreset: Identifiable {
    let name: String
    let bytes: Data
    var id: String { name }
}

private extension Digest { var hexString: String { self.map { String(format: "%02x", $0) }.joined() } }
