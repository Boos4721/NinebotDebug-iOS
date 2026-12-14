import SwiftUI
import UniformTypeIdentifiers
import NinebotTFTQEMU

enum TFTExecutionMode: String {
    case jit = "JIT"
    case tci = "TCI"

    var api: TFTBackend {
        switch self {
        case .jit: tft_vm_jit
        case .tci: tft_vm_tci
        }
    }

    static func start(preferJIT: Bool, attempt: (Self) -> Int32) throws -> Self {
        var mode: Self = preferJIT ? .jit : .tci
        var result = attempt(mode)
        // Only an unavailable JIT guarantees that no worker has started.
        if mode == .jit && result == TFT_JIT_UNAVAILABLE {
            mode = .tci
            result = attempt(mode)
        }
        guard result == 0 else { throw NinebotError.firmware("无法启动 QEMU，请检查固件是否兼容。") }
        return mode
    }
}

@MainActor
final class TFTDisplay: ObservableObject {
    @Published private(set) var image: CGImage?
    private var frames: [ContinuousClock.Instant] = []
    private var keyTime: ContinuousClock.Instant?
    private(set) var keyDelay: Int?

    func recordKey(at now: ContinuousClock.Instant = .now) { keyTime = now }

    func cancelKeys() { keyTime = nil }

    func publish(_ frame: CGImage, at now: ContinuousClock.Instant = .now) {
        frames.removeAll { $0.duration(to: now) >= .seconds(2) }
        frames.append(now)
        if let keyTime {
            let delta = keyTime.duration(to: now).components
            keyDelay = Int(delta.seconds * 1000 + delta.attoseconds / 1_000_000_000_000_000)
            self.keyTime = nil
        }
        image = frame
    }

    func updatesPerSecond(at now: ContinuousClock.Instant = .now) -> Double {
        // Count only changed frames. An idle dashboard can legitimately show zero.
        Double(frames.filter { $0.duration(to: now) < .seconds(2) }.count) / 2
    }

    func clear() {
        frames.removeAll()
        keyTime = nil
        keyDelay = nil
        image = nil
    }
}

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
    // Always assigned before publishing the corresponding phase. Keep the
    // value available to deinit without touching @Published off the main actor.
    private(set) var executionMode: TFTExecutionMode?
    let display = TFTDisplay()
    let controls: TFTControls
    var screen: CGImage? { display.image }
    private var task: Task<Void, Never>?
    private static weak var owner: TFTEmulator?
    var active: Bool { task != nil }

    init() {
        controls = TFTControls { [display] command in
            guard let owner = TFTEmulator.owner, owner.display === display,
                  let mode = owner.executionMode, command.send(using: mode.api) else { return false }
            if case .press = command { display.recordKey() }
            if case .cancelPresses = command { display.cancelKeys() }
            return true
        }
    }

    deinit {
        guard let task else { return }
        task.cancel()
        Task { @MainActor [controls, executionMode] in
            controls.disconnect()
            if let executionMode, TFTEmulator.owner?.executionMode != executionMode {
                executionMode.api.stop()
            }
        }
    }

    func start(source: TFTBootSource, playIntro: Bool, preferJIT: Bool = true) {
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
                let mode = try TFTExecutionMode.start(preferJIT: preferJIT) { mode in
                    images.xip.withUnsafeBytes { xip in
                        images.ram.withUnsafeBytes { ram in
                            mode.api.start(xip.bindMemory(to: UInt8.self).baseAddress, xip.count,
                                           ram.bindMemory(to: UInt8.self).baseAddress, ram.count, playIntro)
                        }
                    }
                }
                self?.executionMode = mode
                self?.phase = .starting
                try await Self.displayFrames(using: mode) { [weak self] image in
                    guard let self, !Task.isCancelled, Self.owner === self else { return }
                    self.display.publish(image)
                    if self.phase != .running {
                        self.controls.connect()
                        self.phase = .running
                    }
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
        controls.disconnect()
        if Self.owner === self {
            executionMode?.api.stop()
            Self.owner = nil
        }
        executionMode = nil
        display.clear()
        phase = .idle
    }

    // Only the preview observes frame changes. Rotation, copying and image
    // construction run off the main actor, with just one frame in flight.
    nonisolated private static func displayFrames(using mode: TFTExecutionMode,
                                                  _ publish: @MainActor (CGImage) -> Void) async throws {
        let backend = mode.api
        let size = Int(TFT_LCD_WIDTH * TFT_LCD_HEIGHT) * 4
        var pixels = Data(count: size)
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        var last: UInt64 = 0
        var idle = 0
        // The guest cannot make progress while the host is asleep.
        let timeout = SuspendingClock.now.advanced(by: .seconds(120))
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(idle < 12 ? 20 : 50))
            try Task.checkCancellation()
            if backend.state() == TFT_VM_FAILED {
                throw NinebotError.firmware("模拟器意外停止，请重新启动。")
            }
            var width: Int32 = 0, height: Int32 = 0
            let next = pixels.withUnsafeMutableBytes { bytes in
                backend.frame(last, bytes.bindMemory(to: UInt8.self).baseAddress,
                              bytes.count, &width, &height)
            }
            guard next != 0 else {
                if last == 0 && SuspendingClock.now >= timeout {
                    throw NinebotError.firmware("两分钟内未收到画面。请关闭开机动画重试，或换用原厂 2.5.15 固件。")
                }
                idle += 1
                continue
            }
            idle = 0
            let w = Int(width), h = Int(height)
            guard w == TFT_LCD_WIDTH, h == TFT_LCD_HEIGHT,
                  let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: w * 4, space: space, bitmapInfo: bitmap,
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
                throw NinebotError.firmware("仪表返回的画面无效。")
            }
            last = next
            try Task.checkCancellation()
            await publish(image)
            pixels = Data(count: size)
        }
    }
}

struct TFTEmulatorView: View {
    let firmware: Data?
    let name: String
    private let onEvent: (String, Bool) -> Void
    @StateObject private var emulator: TFTEmulator
    @State private var folder: URL?
    @State private var pickingFolder = false
    @State private var folderError: String?
    @State private var playIntro = false
    @AppStorage("tftPreferJIT") private var preferJIT = true
    @State private var startedAt = Date()
    @State private var expanded = false
    @State private var screenshot: TFTSnapshot?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    init(firmware: Data?, name: String, folder: URL? = nil, emulator: TFTEmulator? = nil,
         onEvent: @escaping (String, Bool) -> Void = { _, _ in }) {
        self.firmware = firmware
        self.name = name
        self.onEvent = onEvent
        _folder = State(initialValue: folder)
        _emulator = StateObject(wrappedValue: emulator ?? TFTEmulator())
    }

    var source: TFTBootSource? {
        if let folder { return .folder(folder) }
        return firmware.map(TFTBootSource.package)
    }

    @ViewBuilder private var sourceControls: some View {
        if let source {
            Label(folder?.lastPathComponent ?? name, systemImage: folder == nil ? "doc" : "folder")
                .font(.subheadline.weight(.medium)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            if emulator.active && emulator.phase != .running {
                Button { emulator.stop() } label: {
                    Label("取消启动", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }.buttonStyle(SecondaryButton())
            } else {
                Button {
                    startedAt = Date()
                    emulator.start(source: source, playIntro: playIntro, preferJIT: preferJIT)
                } label: {
                    Label(emulator.active ? "重新启动" : "启动模拟", systemImage: emulator.active ? "arrow.clockwise" : "play.fill")
                }.buttonStyle(PrimaryButton())
            }
            if !emulator.active {
                Button { pickingFolder = true } label: {
                    Label(folder == nil ? "选择 Out 文件夹" : "更换 Out 文件夹", systemImage: "folder.badge.plus")
                }.buttonStyle(SecondaryButton())
            }
        } else {
            Text("选择解包目录，或返回「固件」页加载完整的 BIN。").font(.subheadline)
            Button { pickingFolder = true } label: {
                Label("选择 Out 文件夹", systemImage: "folder.badge.plus")
            }.buttonStyle(PrimaryButton())
        }
        if !emulator.active {
            if folder != nil, firmware != nil {
                Button("改用已加载的 BIN") {
                    emulator.stop()
                    folderError = nil
                    folder = nil
                }.font(.subheadline).frame(minHeight: 44)
            }
            if folder != nil || firmware == nil {
                Text("同一目录内需有 nuttx_a7_psram_xip.bin 和 nuttx_a7.bin。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let folderError { Text(folderError).font(.caption).foregroundStyle(.orange) }
        }
    }

    private var status: some View {
        HStack(spacing: 5) {
            Circle().fill(emulator.phase == .running ? Color.green : Color.secondary).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(emulator.phase == .idle ? "QEMU · BES2600" : emulator.phase.label)
                        .font(.subheadline.weight(.semibold))
                    if let mode = emulator.executionMode {
                        Text(mode.rawValue).font(.caption.bold())
                            .foregroundStyle(Color.ninebotAccent).padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.ninebotAccent.opacity(0.12), in: Capsule())
                    }
                }
                if emulator.phase == .running { TFTFrameStats(display: emulator.display) }
            }
            Spacer(minLength: 0)
            if emulator.phase == .running {
                Button { if let image = emulator.screen { screenshot = TFTSnapshot(image: image) } } label: {
                    Image(systemName: "camera").frame(width: 44, height: 44)
                }.accessibilityLabel("分享仪表截图")
                Button { expanded = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                }.accessibilityLabel("全屏预览")
                Button { emulator.stop() } label: { Image(systemName: "stop.circle.fill").frame(width: 44, height: 44) }
                    .foregroundStyle(.red).accessibilityLabel("停止模拟")
            } else {
                Text("854 × 480").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.frame(minHeight: 42)
    }

    @ViewBuilder private var startup: some View {
        Panel {
            sourceControls
            if emulator.executionMode == .tci && preferJIT {
                Text("JIT 不可用，已改用 TCI。为当前 App 开启 JIT 后，点「重新启动」再试。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if !emulator.active {
            Panel {
                Toggle(isOn: $preferJIT) {
                    Text("优先使用 JIT")
                    Text(preferJIT ? "无 JIT 权限时自动切换到 TCI。" : "TCI 模式下动态画面可能卡顿。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Toggle(isOn: $playIntro) {
                    Text("播放开机动画")
                    Text(playIntro ? "完整动画可能需要几分钟。" : "跳过动画，直接进入仪表。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.font(.subheadline)
        }
    }

    private var preview: some View {
        TFTPreview(display: emulator.display, active: emulator.active, startedAt: startedAt,
                   idleTitle: source == nil ? "等待选择固件" : "TFT 2.5.15")
            .aspectRatio(854.0 / 480, contentMode: .fit)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let availableWidth = min(900, geometry.size.width) - 32
                let previewHeight = min(availableWidth * 480 / 854, max(90, geometry.size.height * 0.37))
                VStack(spacing: 0) {
                    status.padding(.bottom, 6)
                    if !expanded {
                        preview.clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .frame(height: max(0, previewHeight))
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if case let .failed(reason) = emulator.phase {
                                Label(reason, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                            }
                            if emulator.phase == .running { Panel { TFTDebugPanel(controls: emulator.controls) } }
                            startup
                            Label("仅在本机模拟 2.5.15 固件，不连接或写入车辆。关闭页面或进入后台会停止模拟。", systemImage: "info.circle")
                                .font(.footnote).foregroundStyle(.secondary)
                        }.padding(.vertical, 14)
                    }.scrollDismissesKeyboard(.interactively)
                }.padding(.horizontal, 16).frame(maxWidth: 900).frame(maxWidth: .infinity)
                .opacity(expanded ? 0 : 1).allowsHitTesting(!expanded).accessibilityHidden(expanded)
                if expanded {
                    TFTFullscreen(controls: emulator.controls, display: emulator.display) { expanded = false }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("TFT 模拟器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(expanded ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                if emulator.phase == .running && !expanded {
                    ToolbarItem(placement: .navigationBarLeading) {
                        TFTDebugMenu(controls: emulator.controls).labelStyle(.titleOnly)
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .tint(Color.ninebotAccent)
        .sheet(item: $screenshot) { TFTShareView(image: $0.image) }
        .onChange(of: emulator.phase) { phase in
            if phase != .running { expanded = false }
            switch phase {
            case .preparing: onEvent("校验 \(folder == nil ? "BIN" : "Out") · \(playIntro ? "播放动画" : "跳过动画")", false)
            case .starting:
                let fallback = preferJIT && emulator.executionMode == .tci
                onEvent(fallback ? "JIT 不可用，已切换到 TCI" : "启动 \(emulator.executionMode?.rawValue ?? "QEMU")", false)
            case .running: onEvent("已收到画面 · \(emulator.executionMode?.rawValue ?? "QEMU")", false)
            case .failed: onEvent("启动失败或模拟器意外停止", true)
            case .idle: onEvent("已停止模拟", false)
            }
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

struct TFTFullscreen: View {
    let controls: TFTControls
    let display: TFTDisplay
    let close: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let portrait = size.height > size.width
            let width = max(size.width, size.height)
            let height = min(size.width, size.height)
            // Put controls in the unused margin, never over the LCD.
            let wide = width * 480 > height * 854
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            let strip = wide ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                TFTPreview(display: display, active: false, startedAt: .now)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                strip {
                    Button(action: close) { Image(systemName: "xmark.circle.fill").frame(width: 48, height: 44) }
                        .accessibilityLabel("退出全屏")
                    TFTDebugMenu(controls: controls).labelStyle(.iconOnly).frame(width: 48, height: 44)
                    Spacer(minLength: 0)
                    key(.up, "chevron.up")
                    key(.confirm, "checkmark.circle.fill")
                    key(.down, "chevron.down")
                    key(.back, "arrow.uturn.backward")
                }.tint(.white).font(.title2)
            }
            .frame(width: width, height: height)
            .rotationEffect(.degrees(portrait ? 90 : 0))
            .position(x: size.width / 2, y: size.height / 2)
        }.background(Color.black.ignoresSafeArea())
    }

    private func key(_ key: TFTKey, _ icon: String) -> some View {
        Button { controls.press(key) } label: {
            Image(systemName: icon).frame(width: 48, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(key.rawValue)
    }
}

private struct TFTFrameStats: View {
    let display: TFTDisplay

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let delay = display.keyDelay.map { "\($0) ms" } ?? "—"
            Text("\(display.updatesPerSecond(), specifier: "%.1f") fps · 按键→下帧 \(delay)")
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }
}

private struct TFTPreview: View {
    @ObservedObject var display: TFTDisplay
    let active: Bool
    let startedAt: Date
    var idleTitle: String?

    var body: some View {
        Color.black.overlay {
            if let screen = display.image {
                Image(screen, scale: 1, label: Text("TFT 模拟画面")).resizable().scaledToFit()
            } else if active {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(startedAt, style: .timer).monospacedDigit().foregroundStyle(.white)
                }
            } else if let idleTitle {
                ZStack {
                    LinearGradient(colors: [Color(red: 0.03, green: 0.17, blue: 0.19), .black],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    VStack(spacing: 7) {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                            .font(.system(size: 35, weight: .medium)).foregroundStyle(.mint).accessibilityHidden(true)
                        Text(idleTitle).font(.headline).foregroundStyle(.white)
                    }
                }
            }
        }
    }
}

private struct TFTSnapshot: Identifiable {
    let id = UUID()
    let image: CGImage
}

private struct TFTShareView: UIViewControllerRepresentable {
    let image: CGImage
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [UIImage(cgImage: image)], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
