import SwiftUI
import UniformTypeIdentifiers
import NinebotTFTQEMU

@MainActor
final class TFTEmulator: ObservableObject {
    enum Phase: Equatable {
        case idle, preparing, starting, running, failed(String)

        var label: String {
            switch self {
            case .idle: return "已停止"
            case .preparing: return "正在校验固件"
            case .starting: return "等待仪表画面"
            case .running: return "模拟运行中"
            case .failed: return "启动失败"
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var screen: CGImage?
    private var task: Task<Void, Never>?
    private static weak var owner: TFTEmulator?
    var active: Bool { task != nil }

    deinit {
        guard let task else { return }
        task.cancel()
        Task { @MainActor in
            if TFTEmulator.owner == nil { tft_vm_stop() }
        }
    }

    func start(source: TFTBootSource, playIntro: Bool) {
        if let owner = Self.owner, owner !== self {
            phase = .failed("另一个窗口正在模拟仪表，请先停止那里的模拟。")
            return
        }
        stop()
        Self.owner = self
        phase = .preparing
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let read = Task.detached(priority: .userInitiated) { try source.load() }
                let images = try await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
                try Task.checkCancellation()
                guard self != nil else { return }
                let result = images.xip.withUnsafeBytes { xip in
                    images.ram.withUnsafeBytes { ram in
                        tft_vm_start(xip.bindMemory(to: UInt8.self).baseAddress, xip.count,
                                     ram.bindMemory(to: UInt8.self).baseAddress, ram.count, playIntro)
                    }
                }
                guard result == 0 else { throw NinebotError.firmware("无法启动 QEMU，请检查固件是否兼容。") }
                self?.phase = .starting
                try await Self.displayFrames { [weak self] image in
                    self?.screen = image
                    if self?.phase != .running { self?.phase = .running }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.stop()
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if Self.owner === self {
            tft_vm_stop()
            Self.owner = nil
        }
        screen = nil
        phase = .idle
    }

    private static func displayFrames(_ publish: (CGImage) -> Void) async throws {
        var pixels = [UInt8](repeating: 0, count: Int(TFT_LCD_WIDTH * TFT_LCD_HEIGHT) * 4)
        var last: UInt64 = 0
        let timeout = ContinuousClock.now.advanced(by: .seconds(120))
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 66_000_000)
            try Task.checkCancellation()
            if tft_vm_state() == TFT_VM_FAILED {
                throw NinebotError.firmware("模拟器意外停止，请重新启动。")
            }
            if last == 0 && ContinuousClock.now >= timeout {
                throw NinebotError.firmware("两分钟内未收到画面。请关闭开机动画重试，或换用原厂 2.5.15 固件。")
            }
            var width: Int32 = 0, height: Int32 = 0
            let next = pixels.withUnsafeMutableBufferPointer {
                tft_vm_frame(last, $0.baseAddress, $0.count, &width, &height)
            }
            guard next != 0 else { continue }
            let w = Int(width), h = Int(height)
            let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
            guard w > 0, h > 0, w <= TFT_LCD_WIDTH, h <= TFT_LCD_HEIGHT,
                  let provider = CGDataProvider(data: Data(pixels.prefix(w * h * 4)) as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap,
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
                throw NinebotError.firmware("仪表返回的画面无效。")
            }
            last = next
            publish(image)
        }
    }
}

struct TFTEmulatorView: View {
    let firmware: Data?
    let name: String
    @StateObject private var emulator: TFTEmulator
    @State private var folder: URL?
    @State private var pickingFolder = false
    @State private var folderError: String?
    @State private var playIntro = false
    @State private var startedAt = Date()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    init(firmware: Data?, name: String, folder: URL? = nil, emulator: TFTEmulator? = nil) {
        self.firmware = firmware
        self.name = name
        _folder = State(initialValue: folder)
        _emulator = StateObject(wrappedValue: emulator ?? TFTEmulator())
    }

    var source: TFTBootSource? {
        if let folder { return .folder(folder) }
        return firmware.map(TFTBootSource.package)
    }

    @ViewBuilder private var sourceControls: some View {
        if let folder {
            Label(folder.lastPathComponent, systemImage: "folder").font(.subheadline.weight(.medium))
            Text("每次启动都会重新读取该目录的两份 A7 镜像。")
                .font(.caption).foregroundStyle(.secondary)
        } else if firmware != nil {
            Label(name, systemImage: "doc").font(.subheadline.weight(.medium)).textSelection(.enabled)
        } else {
            Text("选择解包目录，或返回「固件」页加载完整的 BIN。")
                .font(.subheadline.weight(.medium))
        }
        if !emulator.active {
            Button { pickingFolder = true } label: {
                Label(folder == nil ? "选择 Out 文件夹" : "更换 Out 文件夹", systemImage: "folder.badge.plus")
            }.buttonStyle(SecondaryButton())
            if folder != nil, firmware != nil {
                Button("改用已加载的 BIN") {
                    emulator.stop()
                    folderError = nil
                    folder = nil
                }.font(.subheadline)
            }
            if folder != nil || firmware == nil {
                Text("同一目录内需有 nuttx_a7_psram_xip.bin 和 nuttx_a7.bin。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let folderError { Text(folderError).font(.caption).foregroundStyle(.orange) }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Label(emulator.phase.label, systemImage: emulator.active ? "cpu" : "display")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("854 × 480").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Color.black.aspectRatio(854.0 / 480, contentMode: .fit)
                        .overlay {
                            if let screen = emulator.screen {
                                Image(screen, scale: 1, label: Text("TFT 模拟画面")).resizable().scaledToFit()
                            } else if emulator.active {
                                VStack(spacing: 10) {
                                    ProgressView().tint(.white)
                                    Text(startedAt, style: .timer).monospacedDigit().foregroundStyle(.white)
                                }
                            } else {
                                Image(systemName: "display").font(.largeTitle).foregroundStyle(.gray)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    if case let .failed(reason) = emulator.phase {
                        Label(reason, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    }
                    Panel {
                        sourceControls
                        Text("BES2600 · 双核 Cortex-A7 · QEMU TCI").font(.caption).foregroundStyle(.secondary)
                        Toggle("播放开机动画", isOn: $playIntro).disabled(emulator.active)
                        Text(playIntro ? "完整动画可能需要几分钟，请保持页面在前台。" : "跳过开机动画，启动通常需要几十秒。")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            if let source {
                                Button {
                                    startedAt = Date()
                                    emulator.start(source: source, playIntro: playIntro)
                                } label: {
                                    Label(emulator.active ? "重新启动" : "启动模拟", systemImage: emulator.active ? "arrow.clockwise" : "play.fill")
                                }.buttonStyle(PrimaryButton()).disabled(emulator.phase == .preparing)
                            }
                            if emulator.active {
                                Button { emulator.stop() } label: { Label("停止", systemImage: "stop.fill") }
                                    .buttonStyle(SecondaryButton())
                            }
                        }
                    }
                    Label("只在本机运行可信来源的 2.5.15 固件。仪表数值为模拟数据，不连接或写入车辆。关闭页面或进入后台会停止模拟。", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding(16).frame(maxWidth: 900)
            }
            .navigationTitle("TFT 模拟器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                emulator.stop()
                folderError = nil
                folder = url
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    folderError = "无法打开文件夹。请在「文件」中确认目录可用后重试。"
                }
            }
        }
        .onDisappear { emulator.stop() }
        .onChange(of: scenePhase) { if $0 == .background { emulator.stop() } }
    }
}
