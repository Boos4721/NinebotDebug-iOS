import XCTest
import Combine
import CryptoKit
import SwiftUI
import UIKit
import NinebotTFTQEMU
@testable import NinebotDebug

private extension XCTestCase {
    @MainActor
    func makeTestWindow() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        return window
    }

    @MainActor
    func attachPage(_ view: UIView, name: String) {
        let rendered = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        let snapshot = XCTAttachment(image: rendered)
        snapshot.name = name
        snapshot.lifetime = .keepAlways
        add(snapshot)
    }
}

@MainActor
final class DashboardPresentationTests: XCTestCase {
    func testEmulatorStartupLayouts() async throws {
        let window = try makeTestWindow()
        defer { window.isHidden = true }
        let root = try XCTUnwrap(window.rootViewController)
        for hasBIN in [false, true] {
            let view = TFTEmulatorView(firmware: hasBIN ? Data([0]) : nil, name: "tft_2.5.15_firmware_stock.bin")
            XCTAssertEqual(view.source != nil, hasBIN)
            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = hasBIN ? .dark : .light
            root.addChild(host)
            host.view.frame = CGRect(x: 0, y: root.view.safeAreaInsets.top, width: 320, height: 568)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            attachPage(host.view, name: hasBIN ? "Startup_BIN" : "Startup_Empty")
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
    }

    func testDownloadLayouts() async throws {
        let window = try makeTestWindow()
        defer { window.isHidden = true }
        let root = try XCTUnwrap(window.rootViewController)
        let cases: [(String, ColorScheme, DynamicTypeSize, DownloadProgress)] = [
            ("Light", .light, .large, DownloadProgress(route: .github, received: 2_480_000, total: 4_000_000)),
            ("Dark", .dark, .large, DownloadProgress(route: .ghProxyCom, received: 640_000, total: nil)),
            ("LargeText", .light, .accessibility2, DownloadProgress(route: .ghProxyCDN, received: 983_000, total: 1_000_000))
        ]
        for (name, scheme, size, progress) in cases {
            let meter = DownloadMeter()
            meter.progress = progress
            let preview = VStack(spacing: 18) {
                DashboardHeader(title: "固件管理", symbol: "cpu", status: NinebotModelProfile.genericTFT.displayName)
                Panel {
                    DownloadActivity(meter: meter, title: "TFT 2.5.15 原厂优化版 · tft_2.5.15_firmware_optimize.bin",
                                     preparing: "检查本地缓存", cancel: {})
                }
            }.padding(16).background(Color(uiColor: .systemGroupedBackground))
                .environment(\.colorScheme, scheme).dynamicTypeSize(size)
            let host = UIHostingController(rootView: preview)
            host.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            root.addChild(host)
            let bounds = host.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
            XCTAssertLessThanOrEqual(bounds.width, 320)
            XCTAssertGreaterThan(bounds.height, 100)
            host.view.frame = CGRect(origin: CGPoint(x: 0, y: root.view.safeAreaInsets.top), size: bounds)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            attachPage(host.view, name: "Download_\(name)")
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
    }
}

final class TFTEmulatorTests: XCTestCase {
    func testJITPreferenceAndFallback() throws {
        var attempts: [TFTExecutionMode] = []
        let jit = try TFTExecutionMode.start(preferJIT: true) { attempts.append($0); return 0 }
        XCTAssertEqual(jit, .jit)
        XCTAssertEqual(attempts, [.jit])

        attempts.removeAll()
        let fallback = try TFTExecutionMode.start(preferJIT: true) {
            attempts.append($0)
            return $0 == .jit ? TFT_JIT_UNAVAILABLE : 0
        }
        XCTAssertEqual(fallback, .tci)
        XCTAssertEqual(attempts, [.jit, .tci])

        attempts.removeAll()
        let interpreter = try TFTExecutionMode.start(preferJIT: false) { attempts.append($0); return 0 }
        XCTAssertEqual(interpreter, .tci)
        XCTAssertEqual(attempts, [.tci])
    }

    func testBackendErrorsDoNotStartAnotherWorker() {
        for preferJIT in [true, false] {
            var attempts: [TFTExecutionMode] = []
            XCTAssertThrowsError(try TFTExecutionMode.start(preferJIT: preferJIT) {
                attempts.append($0)
                return -1
            })
            XCTAssertEqual(attempts, preferJIT ? [.jit] : [.tci])
        }
        var attempts: [TFTExecutionMode] = []
        XCTAssertThrowsError(try TFTExecutionMode.start(preferJIT: true) {
            attempts.append($0)
            return $0 == .jit ? TFT_JIT_UNAVAILABLE : -1
        })
        XCTAssertEqual(attempts, [.jit, .tci])
    }

    private func firmware(_ suffix: String = "") throws -> Data {
        #if targetEnvironment(simulator)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = source.appendingPathComponent("FirmwareAssets/tft_2.5.15_firmware\(suffix).bin")
        return try Data(contentsOf: url)
        #else
        throw XCTSkip("固件样本只从模拟器宿主仓库读取，不打入 App。")
        #endif
    }

    func testKnownPackagesExtractExpectedImages() throws {
        let hashes = [
            "_stock": "acc94b4b4a66eb70ef097796c4c9f57162ee3050dffb708f0ec47b2ec062d775",
            "_optimize": "71de005e190d85866f0ca4d545aad575ecac0d7c06cdfe20ccff469f190eac25",
            "": "fa567e0687e7433e37332de42c7633e74f09b3bd4fac41784473e1d1085d77ca"
        ]
        for (suffix, expected) in hashes {
            let input = try firmware(suffix)
            let slice = (Data([1, 2]) + input).dropFirst(2)
            let images = try TFTBootImages(firmware: slice)
            XCTAssertEqual(SHA256.hash(data: images.xip).map { String(format: "%02x", $0) }.joined(), expected)
            XCTAssertEqual(SHA256.hash(data: images.ram).map { String(format: "%02x", $0) }.joined(),
                           "bb43d813c36e37d54541529eae5c1e5b031814e6be6cc369c702d7990d971b97")
        }
    }

    private func writeFolder(_ images: TFTBootImages, at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try images.xip.write(to: directory.appendingPathComponent("nuttx_a7_psram_xip.bin"))
        try images.ram.write(to: directory.appendingPathComponent("nuttx_a7.bin"))
    }

    func testOutFolderMatchesEncryptedAndDecryptedPackageAndReloadsChanges() throws {
        let encrypted = try firmware("_stock")
        let stock = try TFTBootSource.package(encrypted).load()
        let decrypted = try TFTBootSource.package(NinebotTEA().decrypt(encrypted)).load()
        XCTAssertEqual(stock.xip, decrypted.xip)
        XCTAssertEqual(stock.ram, decrypted.ram)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for layout in ["out", "Out", "build/release/out", "build/release", ""] {
            let directory = root.appendingPathComponent(layout, isDirectory: true)
            try writeFolder(stock, at: directory)
            let source = TFTBootSource.folder(root)
            let images = try source.load()
            XCTAssertEqual(images.xip, stock.xip)
            XCTAssertEqual(images.ram, stock.ram)
            var edited = stock.xip
            edited[edited.count - 1] ^= 1
            try edited.write(to: directory.appendingPathComponent("nuttx_a7_psram_xip.bin"), options: .atomic)
            XCTAssertEqual(try source.load().xip, edited)
            try FileManager.default.removeItem(at: root)
        }
    }

    func testOutFolderRejectsIncompleteOrDamagedImages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stock = try TFTBootImages(firmware: firmware("_stock"))
        let source = TFTBootSource.folder(root)
        XCTAssertThrowsError(try source.load())
        try writeFolder(stock, at: root)
        let ram = root.appendingPathComponent("nuttx_a7.bin")
        let xip = root.appendingPathComponent("nuttx_a7_psram_xip.bin")
        try FileManager.default.removeItem(at: ram)
        XCTAssertThrowsError(try source.load()) { XCTAssertTrue($0.localizedDescription.contains("nuttx_a7.bin")) }
        try FileManager.default.createSymbolicLink(at: ram, withDestinationURL: xip)
        XCTAssertThrowsError(try source.load())
        try FileManager.default.removeItem(at: ram)
        for data in [Data(), stock.ram.dropLast(), Data(count: 0x7e2400 + 5)] {
            try data.write(to: ram)
            XCTAssertThrowsError(try source.load())
        }
        try stock.ram.write(to: ram)
        var invalid = stock.xip
        invalid[36] ^= 1
        try invalid.write(to: xip)
        XCTAssertThrowsError(try source.load())
        try FileManager.default.removeItem(at: xip)
        XCTAssertThrowsError(try source.load()) { XCTAssertTrue($0.localizedDescription.contains("nuttx_a7_psram_xip.bin")) }
    }

    func testRejectsUnsupportedContainersAndTruncatedDirectories() throws {
        let plain = try firmware()
        for size in [0, 4, 128, 150, 1024, plain.count - 1] {
            XCTAssertThrowsError(try TFTBootImages(firmware: plain.prefix(size)))
        }
        XCTAssertThrowsError(try TFTBootImages(firmware: Data(repeating: 0, count: (16 << 20) + 1)))
        for offset in [19, 23, 128, 134, 142, 150, 154, 156, plain.count - 22, plain.count - 12, plain.count - 6] {
            var bad = plain
            bad[offset] ^= 0xff
            XCTAssertThrowsError(try TFTBootImages(firmware: bad), "offset \(offset)")
        }
    }

    func testRejectsMissingImageAndDamagedDeflateOrDigest() throws {
        let plain = try firmware()
        let imageName = Data("nuttx_a7_psram_xip.bin".utf8)
        let first = try XCTUnwrap(plain.range(of: imageName))
        var corrupt = plain
        corrupt[first.upperBound + 500] ^= 0x40
        XCTAssertThrowsError(try TFTBootImages(firmware: corrupt))
        let digest = try XCTUnwrap(plain.range(of: imageName + Data(".md5".utf8)))
        var brokenDigest = plain
        brokenDigest[digest.upperBound] ^= 0xff
        XCTAssertThrowsError(try TFTBootImages(firmware: brokenDigest))
        var missing = plain
        while let range = missing.range(of: imageName) { missing[range.lowerBound] = 0x7a }
        XCTAssertThrowsError(try TFTBootImages(firmware: missing)) { error in
            XCTAssertTrue(error.localizedDescription.contains("缺少"))
        }
    }

    @MainActor
    func testStopDuringPreparationAndRejectConcurrentWindow() async throws {
        let simulator = TFTEmulator(), other = TFTEmulator()
        simulator.start(source: .package(Data()), playIntro: true)
        XCTAssertEqual(simulator.phase, .preparing)
        other.start(source: .package(Data()), playIntro: false)
        guard case .failed = other.phase else { return XCTFail("第二个窗口不应抢占模拟器") }
        other.stop()
        XCTAssertTrue(simulator.active)
        simulator.stop()
        simulator.stop()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(simulator.phase, .idle)
        XCTAssertNil(simulator.executionMode)
        XCTAssertNil(simulator.screen)
        simulator.start(source: .package(Data()), playIntro: false)
        for _ in 0..<100 where simulator.active { try await Task.sleep(nanoseconds: 10_000_000) }
        guard case .failed(let reason) = simulator.phase else { return XCTFail("空固件应报错") }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertFalse(simulator.active)
    }

    @MainActor
    func testReleasingEmulatorWhileStartingAllowsNewWindow() async throws {
        var first: TFTEmulator? = TFTEmulator()
        let released = { [weak first] in first == nil }
        first?.start(source: .package(try firmware()), playIntro: true, preferJIT: false)
        for _ in 0..<500 where first?.phase == .preparing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(first?.phase, .starting)
        XCTAssertEqual(first?.executionMode, .tci)
        first = nil
        XCTAssertTrue(released())
        let second = TFTEmulator()
        defer { second.stop() }
        second.start(source: .package(try firmware()), playIntro: false, preferJIT: false)
        XCTAssertEqual(second.phase, .preparing)
        for _ in 0..<500 where second.phase == .preparing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(second.active)
        XCTAssertEqual(second.executionMode, .tci)
        XCTAssertTrue([TFT_VM_STARTING, TFT_VM_RUNNING].contains(Int(tft_vm_tci.state())))
    }

    @MainActor
    func testBootAndRestartDashboardFromBINAndOutFolder() async throws {
        let emulator = TFTEmulator()
        defer { emulator.stop() }
        let window = try makeTestWindow()
        defer { window.isHidden = true }
        let root = try XCTUnwrap(window.rootViewController)
        let rootFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rootFolder) }
        let out = rootFolder.appendingPathComponent("Out", isDirectory: true)
        try writeFolder(TFTBootImages(firmware: firmware("_stock")), at: out)
        for suffix in ["_stock", "_optimize", "", "_out"] {
            let folder = suffix == "_out" ? out : nil
            let input = folder == nil ? try firmware(suffix) : nil
            let started = ContinuousClock.now
            let name = folder?.lastPathComponent ?? "tft_2.5.15_firmware\(suffix).bin"
            let view = TFTEmulatorView(firmware: input, name: name, folder: folder, emulator: emulator)
            let page = UIHostingController(rootView: view)
            root.present(page, animated: false)
            emulator.start(source: try XCTUnwrap(view.source), playIntro: false, preferJIT: folder == nil)
            XCTAssertNil(emulator.screen)
            let deadline = ContinuousClock.now.advanced(by: .seconds(300))
            var last: CGImage?
            var stable = false
            while ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 100_000_000)
                if case .failed(let message) = emulator.phase { return XCTFail(message) }
                guard let screen = emulator.screen, screen !== last else { continue }
                last = screen
                if hasDashboard(screen, theme: suffix.isEmpty) {
                    // A complete static panel may remain unchanged until the clock ticks.
                    let elapsed = started.duration(to: .now)
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    last = emulator.screen
                    if let last, hasDashboard(last, theme: suffix.isEmpty) {
                        let mode = try XCTUnwrap(emulator.executionMode)
                        if folder != nil { XCTAssertEqual(mode, .tci) }
                        print("\(name) \(mode.rawValue) dashboard after \(elapsed)")
                        stable = true
                        break
                    }
                }
            }
            let screen = try XCTUnwrap(last)
            XCTAssertEqual(emulator.phase, .running)
            XCTAssertTrue(stable, "启动后未见稳定的完整仪表 \(suffix)")
            let attachment = XCTAttachment(image: UIImage(cgImage: screen))
            attachment.name = "TFT" + (suffix.isEmpty ? "_theme" : suffix)
            attachment.lifetime = .keepAlways
            add(attachment)
            attachPage(page.view, name: "Page" + (suffix.isEmpty ? "_theme" : suffix))
            if suffix == "_stock" {
                try await exerciseDashboard(emulator, page: page.view, initial: screen)
            }
            await withCheckedContinuation { continuation in
                root.dismiss(animated: false) { continuation.resume() }
            }
            for _ in 0..<100 where emulator.active { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(emulator.active, "关闭模拟页面时应停止 QEMU")
            XCTAssertEqual(emulator.phase, .idle)
            XCTAssertNil(emulator.executionMode)
            XCTAssertNil(emulator.screen)
        }
    }

    @MainActor
    private func exerciseDashboard(_ emulator: TFTEmulator, page: UIView, initial: CGImage) async throws {
        let controls = emulator.controls
        // Exclude the clock and any changes to the speed dial from the menu check.
        let menu = CGRect(x: 0, y: 115, width: 210, height: 240)
        let dial = CGRect(x: 300, y: 205, width: 250, height: 115)
        func region(_ image: CGImage, _ rect: CGRect) throws -> Data {
            let cropped = try XCTUnwrap(image.cropping(to: rect))
            return try XCTUnwrap(UIImage(cgImage: cropped).pngData())
        }
        func waitForChange(_ rect: CGRect, from prior: CGImage, settle: Bool = false) async throws -> CGImage {
            let before = try region(prior, rect)
            var last = prior
            var changed: ContinuousClock.Instant?
            var latest = before
            for _ in 0..<600 {
                try await Task.sleep(for: .milliseconds(100))
                if let frame = emulator.screen, frame !== last {
                    let current = try region(frame, rect)
                    if current != latest {
                        latest = current
                        changed = .now
                    }
                    last = frame
                }
                if latest != before, let changed, !settle || changed.duration(to: .now) > .seconds(1.2) { return last }
            }
            throw NSError(domain: "TFTEmulatorTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "仪表区域在 60 秒内没有响应 \(rect)"])
        }
        controls.press(.down)
        let selected = try await waitForChange(menu, from: initial)
        XCTAssertNotNil(emulator.display.keyDelay)
        attachPage(page, name: "Page_down")
        controls.press(.up)
        _ = try await waitForChange(menu, from: selected)
        controls.setSpeed(61)
        let speed = try await waitForChange(dial, from: initial, settle: true)
        attachPage(page, name: "Page_61")
        controls.setSpeed(100)
        _ = try await waitForChange(dial, from: speed, settle: true)
        attachPage(page, name: "Page_100")
        controls.setClock(minutes: 23 * 60 + 59)
        let started = ContinuousClock.now
        controls.runDemo()
        // A single timer tick can publish both edges of a call while CI is taking a screenshot.
        var events: [TFTProperty] = []
        let observation = controls.$values.sink { values in
            for key in [TFTProperty.left, .music, .incoming, .brake] where values[key] == 1 && !events.contains(key) {
                events.append(key)
            }
            if values[.gear] == TFTGear.x2.rawValue, values[.speed] == 1000, !events.contains(.speed) {
                events.append(.speed)
            }
        }
        defer { observation.cancel() }
        var snapshots = [5.0, 15, 20, 28, 36]
        while let time = controls.demoTime {
            guard started.duration(to: .now) < .seconds(120) else {
                throw NSError(domain: "TFTEmulatorTests", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "120 秒内演示未完成"])
            }
            if let beat = snapshots.last(where: { $0 <= time }) {
                snapshots.removeAll { $0 <= beat }
                XCTAssertEqual(emulator.phase, .running)
                XCTAssertNil(controls.warning)
                _ = try XCTUnwrap(emulator.screen)
                attachPage(page, name: "Demo_\(beat)")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(TFTControls.duration))
        XCTAssertEqual(events.filter { $0 != .speed }, [.left, .music, .incoming, .brake])
        XCTAssertTrue(events.contains(.speed), "演示应在 X2 挡达到 100 km/h")
        XCTAssertEqual(emulator.phase, .running)
        XCTAssertNil(controls.warning)
        XCTAssertNil(controls.demoTime)
        XCTAssertTrue(controls.isOn(.parked))
        XCTAssertEqual(controls.value(.speed), 0)
        controls.setClock(minutes: nil)
        controls.toggle(.charging)
        _ = try await waitForChange(dial, from: try XCTUnwrap(emulator.screen), settle: true)
        attachPage(page, name: "Page_charge")
    }

    @MainActor
    func testFullscreenLayoutsAtWideAndCompactHeights() async throws {
        let window = try makeTestWindow()
        defer { window.isHidden = true }
        let root = try XCTUnwrap(window.rootViewController)
        let controls = TFTControls { _ in true }
        controls.connect()
        let display = TFTDisplay()
        let host = UIHostingController(rootView: TFTFullscreen(controls: controls, display: display, close: {}))
        root.addChild(host)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        for (layout, height) in [("wide", 700), ("compact", 480)] {
            host.view.frame = CGRect(x: 0, y: 60, width: 320, height: height)
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            attachPage(host.view, name: "Fullscreen_\(layout)")
        }
    }

    /// Require content across both sides of the panel and the status bars, not just a splash logo.
    private func hasDashboard(_ screen: CGImage, theme: Bool) -> Bool {
        guard screen.width == 854, screen.height == 480, screen.bytesPerRow == 854 * 4,
              let data = screen.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return false }
        var left = 0, right = 0, top = 0, bottom = 0, center = 0, red = 0
        for y in stride(from: 0, to: 480, by: 3) {
            for x in stride(from: 0, to: 854, by: 3) {
                let offset = 4 * (y * 854 + x)
                if (300..<554).contains(x), (330..<420).contains(y), p[offset + 2] > 80,
                   p[offset + 2] / 2 > max(p[offset], p[offset + 1]) { red += 1 }
                guard max(p[offset], p[offset + 1], p[offset + 2]) > 128 else { continue }
                if (120..<340).contains(y) {
                    if x < 220 { left += 1 }
                    if x >= 634 { right += 1 }
                }
                if y < 60 { top += 1 }
                if y >= 420 { bottom += 1 }
                if (240..<614).contains(x) && (110..<370).contains(y) { center += 1 }
            }
        }
        return min(left, right, top) > 150 && bottom > 400 && center > 250 && (red > 1000) == theme
    }
}

@MainActor
final class TFTControlsTests: XCTestCase {
    func testUpgradePromptWaitsForConfirmAndBackRestoresDashboard() {
        var sent: [TFTCommand] = []
        let controls = TFTControls { sent.append($0); return true }
        controls.previewUpgrade(automatic: true)
        XCTAssertTrue(sent.isEmpty)
        controls.connect()
        controls.runDemo()
        controls.previewUpgrade(automatic: false)
        XCTAssertNil(controls.demoTime)
        XCTAssertTrue(controls.isOn(.parked))
        XCTAssertEqual(sent.last, .value(.upgradeState, 1))
        controls.advance(seconds: 30)
        XCTAssertEqual(controls.upgrade, .prompt)
        controls.press(.confirm)
        XCTAssertEqual(controls.upgrade, .installing(0))
        XCTAssertEqual(sent.last, .value(.upgradeState, 512))
        controls.press(.back)
        XCTAssertNil(controls.upgrade)
        XCTAssertEqual(Array(sent.suffix(2)), [.value(.upgradeState, 0), .press(.back)])
        controls.disconnect()
    }

    func testAutomaticUpgradeTimelineAndDisconnect() {
        var sent: [TFTCommand] = []
        let controls = TFTControls { sent.append($0); return true }
        controls.connect()
        controls.previewUpgrade(automatic: true)
        XCTAssertEqual(controls.upgrade, .preparing)
        controls.advance(seconds: 10)
        XCTAssertEqual(controls.upgrade, .installing(44))
        XCTAssertEqual(sent.last, .value(.upgradeState, 556))
        controls.advance(seconds: 9)
        XCTAssertEqual(controls.upgrade, .restarting)
        XCTAssertEqual(sent.last, .value(.upgradeState, 868))
        controls.advance(seconds: 4)
        XCTAssertNil(controls.upgrade)
        XCTAssertEqual(controls.value(.upgradeState), 0)
        controls.previewUpgrade(automatic: true)
        controls.disconnect()
        controls.connect()
        sent.removeAll()
        controls.advance(seconds: 5)
        XCTAssertNil(controls.upgrade)
        XCTAssertTrue(sent.isEmpty)
    }

    func testKeysRepeatAndRejectInputOutsideSession() {
        var commands: [TFTCommand] = []
        let controls = TFTControls { commands.append($0); return true }
        controls.press(.down)
        controls.runDemo()
        controls.setSpeed(61)
        controls.toggle(.charging)
        XCTAssertTrue(commands.isEmpty)
        controls.connect()
        let inputs: [(TFTProperty, UInt32)] = [(.roller, 1), (.roller, 2), (.roller, 3), (.roller, 4),
                                                (.roller, 5), (.media, 1), (.media, 2), (.custom, 1), (.auto, 1)]
        XCTAssertEqual(TFTKey.allCases.count, inputs.count)
        for (key, expected) in zip(TFTKey.allCases, inputs) {
            XCTAssertEqual(key.input.0, expected.0)
            XCTAssertEqual(key.input.1, expected.1)
            controls.press(key)
            controls.press(key)
        }
        XCTAssertEqual(commands, TFTKey.allCases.flatMap { [.press($0), .press($0)] })
        controls.reset()
        XCTAssertEqual(commands.last, .cancelPresses)
        controls.disconnect()
        commands.removeAll()
        controls.press(.up)
        controls.select(.fast)
        controls.setPower(1000)
        controls.setClock(minutes: 60)
        controls.setData(.battery, 5)
        controls.reset()
        XCTAssertTrue(commands.isEmpty)
        XCTAssertTrue(controls.isOn(.parked))
    }

    func testManualSpeedSignedPowerAndGearConfiguration() {
        var sent: [TFTCommand] = []
        let controls = TFTControls { sent.append($0); return true }
        controls.connect()
        controls.setSpeed(61)
        XCTAssertEqual(sent, [.value(.parked, 0), .value(.speed, 610), .value(.realSpeed, 610)])
        controls.moveSpeedSlider(to: 605)
        XCTAssertEqual(controls.value(.speed), 605)
        controls.setSpeed(Int.max)
        XCTAssertEqual(controls.value(.realSpeed), 1200)
        controls.setPower(-1000)
        XCTAssertEqual(sent.last, .value(.power, 64536))
        controls.setPower(.min)
        XCTAssertEqual(controls.value(.power), -3000)
        controls.setPower(.max)
        XCTAssertEqual(controls.value(.power), 12000)
        controls.select(nil)
        XCTAssertTrue(controls.isOn(.parked))
        XCTAssertEqual(controls.value(.speed), 0)
        XCTAssertEqual(controls.value(.power), 0)
        for gear in TFTGear.allCases {
            if !controls.available(gear) { controls.toggleGear(gear) }
            controls.select(gear)
            XCTAssertEqual(controls.value(.gear), gear.rawValue)
            XCTAssertFalse(controls.isOn(.parked))
            controls.toggleGear(gear)
            XCTAssertEqual(controls.value(.gear), TFTGear.automatic.rawValue)
            XCTAssertEqual(controls.available(gear), gear == .automatic)
        }
        controls.select(.sport)
        XCTAssertEqual(controls.value(.gear), TFTGear.automatic.rawValue)
    }

    func testFollowSpeedCalculatesDriveAndRegenAndAllowsTakeover() {
        let controls = TFTControls { _ in true }
        controls.connect()
        controls.setData(.maxPower, 800)
        controls.setData(.maxRecovery, 400)
        controls.setFollowing(true)
        controls.moveSpeedSlider(to: 600)
        controls.advance(seconds: 4)
        XCTAssertEqual(controls.value(.speed), 173)
        XCTAssertEqual(controls.value(.power), 800)
        controls.advance(seconds: 11)
        XCTAssertEqual(controls.value(.speed), 600)
        controls.moveSpeedSlider(to: 0)
        controls.advance(seconds: 1)
        XCTAssertEqual(controls.value(.power), -400)
        controls.toggle(.recovery)
        controls.advance(seconds: 1)
        XCTAssertEqual(controls.value(.power), 0)
        controls.advance(seconds: 10)
        XCTAssertTrue(controls.isOn(.parked))
        controls.setSpeed(100)
        controls.advance(seconds: 3)
        XCTAssertNil(controls.targetSpeed)
        XCTAssertEqual(controls.value(.speed), 1000)
    }

    func testDesktopDemoSequenceAndRestore() {
        let controls = TFTControls { _ in true }
        controls.connect()
        controls.setData(.temperature, 69)
        controls.toggleGear(.x2)
        controls.runDemo()
        XCTAssertTrue(controls.available(.x2))
        XCTAssertEqual(controls.value(.gear), TFTGear.automatic.rawValue)
        XCTAssertTrue(controls.isOn(.lowBeam))
        XCTAssertEqual(controls.value(.temperature), 76)
        controls.advance(seconds: .nan)
        controls.advance(seconds: -1)
        XCTAssertEqual(controls.demoTime, 0)
        controls.advance(seconds: 3)
        XCTAssertTrue(controls.isOn(.left))
        XCTAssertGreaterThan(controls.value(.speed), 0)
        controls.advance(seconds: 4)
        XCTAssertFalse(controls.isOn(.left))
        XCTAssertTrue(controls.isOn(.right))
        controls.advance(seconds: 4)
        XCTAssertTrue(controls.indicators.isEmpty)
        XCTAssertTrue(controls.isOn(.highBeam))
        XCTAssertFalse(controls.isOn(.lowBeam))
        controls.advance(seconds: 2)
        XCTAssertTrue(controls.isOn(.music))
        XCTAssertFalse(controls.isOn(.highBeam))
        controls.advance(seconds: 5)
        XCTAssertTrue(controls.isOn(.incoming))
        controls.advance(seconds: 4)
        XCTAssertFalse(controls.isOn(.incoming))
        XCTAssertFalse(controls.isOn(.music))
        XCTAssertEqual(controls.value(.gear), TFTGear.x2.rawValue)
        controls.advance(seconds: 9)
        XCTAssertEqual(controls.value(.speed), 1000)
        XCTAssertTrue(controls.isOn(.brake))
        controls.advance(seconds: 5)
        XCTAssertLessThan(controls.value(.power), 0)
        controls.advance(seconds: 11)
        XCTAssertNil(controls.demoTime)
        XCTAssertFalse(controls.available(.x2))
        XCTAssertFalse(controls.isOn(.brake))
        XCTAssertTrue(controls.isOn(.parked))
        XCTAssertEqual(controls.value(.speed), 0)
        XCTAssertEqual(controls.value(.temperature), 69)
    }

    func testDemoPublishesBothCallEventsWhenATickSpansTheEntireCall() {
        let controls = TFTControls { _ in true }
        controls.connect()
        controls.runDemo()
        controls.advance(seconds: 17)
        var incoming: [Int] = []
        let observation = controls.$values.map { $0[.incoming, default: 0] }
            .removeDuplicates().sink { incoming.append($0) }
        defer { observation.cancel() }
        controls.advance(seconds: 6)
        XCTAssertEqual(incoming, [0, 1, 0])
        XCTAssertEqual(controls.value(.gear), TFTGear.x2.rawValue)
    }

    func testResetAndRestartCancelOldTimers() async throws {
        var sent: [TFTCommand] = []
        let controls = TFTControls { sent.append($0); return true }
        controls.connect()
        controls.runDemo()
        controls.advance(seconds: 4)
        controls.setData(.temperature, 92)
        controls.setSpeed(61)
        XCTAssertNil(controls.demoTime)
        XCTAssertEqual(controls.value(.temperature), 92)
        XCTAssertTrue(controls.indicators.isEmpty)
        controls.advance(seconds: 45)
        XCTAssertEqual(controls.value(.speed), 610)
        controls.runDemo()
        controls.advance(seconds: 20)
        controls.disconnect()
        controls.connect()
        sent.removeAll()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(controls.demoTime)
        XCTAssertFalse(controls.isOn(.incoming))
        XCTAssertEqual(controls.value(.temperature), 95)
    }

    func testChargeClockAndVehicleData() {
        let controls = TFTControls { _ in true }
        controls.connect()
        controls.setSpeed(60)
        controls.toggle(.charging)
        XCTAssertTrue(controls.isOn(.parked))
        controls.advance(seconds: 1.5)
        XCTAssertEqual(controls.value(.battery), 78)
        controls.advance(seconds: 0.5)
        XCTAssertEqual(controls.value(.battery), 79)
        controls.advance(seconds: 200)
        XCTAssertEqual(controls.value(.totalBattery), 100)
        controls.setData(.battery, 5)
        controls.advance(seconds: 4)
        XCTAssertEqual(controls.value(.totalBattery), 7)
        controls.select(.eco)
        XCTAssertFalse(controls.isOn(.charging))
        controls.setClock(minutes: 23 * 60 + 59)
        controls.setClock(minutes: 1440)
        controls.setClock(minutes: -1)
        XCTAssertEqual(controls.value(.clock), 0x173b00)
        controls.setClock(minutes: 0)
        XCTAssertEqual(controls.value(.clock), 0)
        controls.setClock(minutes: nil)
        XCTAssertEqual(controls.value(.clock), Int(UInt32.max))
        controls.setData(.frontPressure, .max)
        controls.setData(.odometer, .max)
        controls.setData(.trip, .max)
        controls.setData(.range, -1)
        controls.setData(.speed, 100)
        XCTAssertEqual(controls.value(.frontPressure), 255)
        XCTAssertEqual(controls.value(.odometer), Int(UInt32.max))
        XCTAssertEqual(controls.value(.trip), 65535)
        XCTAssertEqual(controls.value(.range), 0)
        XCTAssertEqual(controls.value(.speed), 0)
    }

    func testIndicatorsStatusAndRejectedOutputs() {
        var accepted = false
        let controls = TFTControls { _ in accepted }
        controls.connect()
        controls.press(.up)
        XCTAssertNotNil(controls.warning)
        controls.toggle(.incoming)
        XCTAssertFalse(controls.isOn(.incoming))
        controls.toggle(.stand)
        XCTAssertFalse(controls.isOn(.stand))
        XCTAssertNotNil(controls.warning)
        accepted = true
        controls.toggle(.left)
        controls.advance(seconds: 0.4)
        XCTAssertTrue(controls.isOn(.left))
        XCTAssertEqual(controls.value(.left), 0)
        controls.advance(seconds: 0.4)
        XCTAssertEqual(controls.value(.left), 1)
        controls.toggle(.lowBeam)
        controls.toggle(.highBeam)
        XCTAssertFalse(controls.isOn(.lowBeam))
        let states: [TFTProperty] = [.tcs, .safetyLock, .headLock, .hot, .cold, .seat, .brake, .cruise, .autoLight]
        for state in states { controls.toggle(state); XCTAssertTrue(controls.isOn(state)) }
        controls.reset()
        for state in states { XCTAssertFalse(controls.isOn(state)) }
        XCTAssertNil(controls.warning)
    }

    func testPhoneFieldsValidateBothUTF8LengthsBeforeSending() {
        var commands: [TFTCommand] = []
        let controls = TFTControls { commands.append($0); return true }
        controls.connect()
        controls.phone = String(repeating: "0", count: 20)
        controls.toggle(.incoming)
        XCTAssertTrue(commands.isEmpty)
        XCTAssertNotNil(controls.warning)
        controls.phone = String(repeating: "0", count: 19)
        controls.contact = String(repeating: "车", count: 21)
        controls.toggle(.incoming)
        XCTAssertEqual(commands, [.text(.contact, controls.contact), .text(.phone, controls.phone), .value(.incoming, 1)])
        controls.toggle(.incoming)
        commands.removeAll()
        controls.track = "test\0invalid"
        controls.toggle(.music)
        controls.track = String(repeating: "车", count: 22)
        controls.toggle(.music)
        XCTAssertTrue(commands.isEmpty)
        controls.track = "模拟音乐"
        controls.toggle(.music)
        XCTAssertEqual(commands, [.text(.track, controls.track), .text(.artist, controls.artist),
                                  .value(.musicConnected, 1), .value(.music, 1)])
        XCTAssertNil(controls.warning)
    }

    func testDisplayCountsDistinctFramesAndClearsOldTiming() throws {
        let display = TFTDisplay()
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }.cgImage)
        let start = ContinuousClock.now
        display.recordKey(at: start)
        display.publish(image, at: start.advanced(by: .milliseconds(210)))
        display.publish(image, at: start.advanced(by: .seconds(1)))
        XCTAssertEqual(display.keyDelay, 210)
        XCTAssertEqual(display.updatesPerSecond(at: start.advanced(by: .seconds(1))), 1)
        XCTAssertEqual(display.updatesPerSecond(at: start.advanced(by: .seconds(4))), 0)
        display.recordKey(at: start.advanced(by: .seconds(4)))
        display.cancelKeys()
        display.publish(image, at: start.advanced(by: .seconds(5)))
        XCTAssertEqual(display.keyDelay, 210)
        display.clear()
        XCTAssertNil(display.image)
        XCTAssertNil(display.keyDelay)
    }

    func testDebugPanelsFitCompactWidth() async throws {
        let controls = TFTControls { _ in true }
        controls.connect()
        controls.setSpeed(61)
        // UIKit-backed controls such as sliders need a live window to render.
        let window = try makeTestWindow()
        defer { window.isHidden = true }
        let root = try XCTUnwrap(window.rootViewController)
        for tab in TFTDebugPanel.Tab.allCases {
            let panel = Panel { TFTDebugPanel(controls: controls, tab: tab) }.padding(.horizontal, 16)
                .background(Color(uiColor: .systemGroupedBackground))
            let host = UIHostingController(rootView: panel)
            root.addChild(host)
            let size = host.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
            XCTAssertLessThanOrEqual(size.width, 320, tab.rawValue)
            XCTAssertGreaterThan(size.height, 200, tab.rawValue)
            host.view.frame = CGRect(origin: CGPoint(x: 0, y: root.view.safeAreaInsets.top), size: size)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            attachPage(host.view, name: "Panel_\(tab)")
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
    }
}
