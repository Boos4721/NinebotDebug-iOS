import XCTest
import CryptoKit
import SwiftUI
import UIKit
@testable import NinebotDebug

final class TFTEmulatorTests: XCTestCase {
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
        first?.start(source: .package(try firmware()), playIntro: true)
        for _ in 0..<500 where first?.phase == .preparing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(first?.phase, .starting)
        first = nil
        XCTAssertTrue(released())
        let second = TFTEmulator()
        defer { second.stop() }
        second.start(source: .package(try firmware()), playIntro: false)
        XCTAssertEqual(second.phase, .preparing)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(second.active)
    }

    @MainActor
    func testBootAndRestartDashboardFromBINAndOutFolder() async throws {
        let emulator = TFTEmulator()
        defer { emulator.stop() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }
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
            emulator.start(source: try XCTUnwrap(view.source), playIntro: false)
            XCTAssertNil(emulator.screen)
            let deadline = ContinuousClock.now.advanced(by: .seconds(150))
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
                        print("\(name) dashboard after \(elapsed)")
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
            let rendered = UIGraphicsImageRenderer(bounds: page.view.bounds).image { _ in
                XCTAssertTrue(page.view.drawHierarchy(in: page.view.bounds, afterScreenUpdates: true))
            }
            let snapshot = XCTAttachment(image: rendered)
            snapshot.name = "Page" + (suffix.isEmpty ? "_theme" : suffix)
            snapshot.lifetime = .keepAlways
            add(snapshot)
            await withCheckedContinuation { continuation in
                root.dismiss(animated: false) { continuation.resume() }
            }
            for _ in 0..<100 where emulator.active { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(emulator.active, "关闭模拟页面时应停止 QEMU")
            XCTAssertEqual(emulator.phase, .idle)
            XCTAssertNil(emulator.screen)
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
