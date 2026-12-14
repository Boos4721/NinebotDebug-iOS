import XCTest
import UniformTypeIdentifiers
import UIKit
@testable import NinebotDebug

@MainActor
final class NinebotPairingTests: XCTestCase {
    func testPairingBurstDuringPreparationDoesNotAffectNextReply() async throws {
        let dashboard = try PairingDashboard()
        defer { dashboard.controller.disconnect() }
        try await dashboard.identify()
        dashboard.controller.pairTemporarily()
        try await dashboard.waitForWrites(2)

        // The dashboard can answer the warm-up writes before we ask for confirmation.
        let waiting = try dashboard.pairingResponse(result: 0, counter: 6)
        dashboard.controller.receiveNotification(waiting + waiting)
        dashboard.controller.receiveNotification(waiting.prefix(5))
        try await dashboard.waitForWrites(5)
        XCTAssertTrue(dashboard.controller.isHandshaking)
        let rejection = try dashboard.pairingResponse(result: 2, counter: 6)
        dashboard.controller.receiveNotification(waiting.suffix(8) + rejection)
        try await dashboard.waitForCompletion()
        XCTAssertTrue(dashboard.controller.status.contains("拒绝临时配对"))
        XCTAssertTrue(dashboard.saved.isEmpty)
    }

    func testPairingFramesAcceptNonZeroBasedNotificationSlices() throws {
        let dashboard = try PairingDashboard()
        let cipher = try dashboard.session(for: Data(repeating: 0xCA, count: 16))
        let reply = dashboard.reply(command: 0x5D, result: 1)
        let wire = try cipher.encryptFrame(counter: 8, frame: reply)
        let burst = wire + wire
        let decoded = try cipher.decryptFrame(burst.dropFirst(wire.count))
        XCTAssertEqual(decoded.counter, 8)
        XCTAssertTrue(decoded.valid)
        XCTAssertEqual(decoded.plain, reply)
        XCTAssertEqual(try cipher.encryptFrame(counter: 8, frame: (reply + reply).suffix(reply.count)), wire)
        XCTAssertThrowsError(try cipher.decryptFrame(wire.dropFirst()))
        XCTAssertThrowsError(try cipher.encryptFrame(counter: 8, frame: reply.dropFirst()))
    }

    func testTemporaryPairingCompletesWithFragmentedAndCombinedNotifications() async throws {
        let dashboard = try PairingDashboard()
        defer { dashboard.controller.disconnect() }
        try await dashboard.identify()
        let pairing = try await dashboard.startPairing(tapTwice: true)

        let waiting = try dashboard.pairingResponse(result: 0, counter: 6)
        var invalid = try dashboard.pairingResponse(result: 1, counter: 7)
        invalid[7] ^= 1
        dashboard.controller.receiveNotification(waiting + invalid + waiting)
        XCTAssertTrue(dashboard.controller.isHandshaking)
        XCTAssertFalse(dashboard.controller.authenticated)
        XCTAssertTrue(dashboard.saved.isEmpty)

        let confirmed = try dashboard.pairingResponse(result: 1, counter: 7)
        dashboard.controller.receiveNotification(Data([0xFF, 0x00]) + confirmed.prefix(1))
        dashboard.controller.receiveNotification(confirmed.dropFirst())
        try await dashboard.waitForWrites(6)
        try dashboard.verifyAuthenticationRequest(using: pairing.session, counter: 8)
        XCTAssertTrue(dashboard.saved.isEmpty)

        let accepted = try pairing.session.encryptFrame(counter: 9, frame: dashboard.reply(command: 0x5D, result: 1))
        dashboard.controller.receiveNotification(confirmed + accepted)
        try await dashboard.waitForCompletion()

        XCTAssertTrue(dashboard.controller.authenticated)
        XCTAssertEqual(dashboard.saved, [PairingDashboard.SavedKey(password: pairing.password, device: dashboard.id.uuidString)])
        XCTAssertTrue(dashboard.controller.status.contains("配对和认证成功"))
    }

    func testTemporaryPairingRejectionAllowsRetry() async throws {
        let dashboard = try PairingDashboard()
        defer { dashboard.controller.disconnect() }
        try await dashboard.identify()
        _ = try await dashboard.startPairing()
        dashboard.controller.receiveNotification(try dashboard.pairingResponse(result: 2, counter: 6))
        try await dashboard.waitForCompletion()

        XCTAssertFalse(dashboard.controller.authenticated)
        XCTAssertTrue(dashboard.saved.isEmpty)
        XCTAssertEqual(dashboard.writes.count, 5)
        XCTAssertTrue(dashboard.controller.status.contains("拒绝临时配对"))
        dashboard.controller.pairTemporarily()
        XCTAssertTrue(dashboard.controller.isHandshaking)
    }

    func testAuthenticationRejectionDoesNotSaveTemporaryKey() async throws {
        let dashboard = try PairingDashboard()
        defer { dashboard.controller.disconnect() }
        try await dashboard.identify()
        let pairing = try await dashboard.startPairing()
        dashboard.controller.receiveNotification(try dashboard.pairingResponse(result: 1, counter: 6))
        try await dashboard.waitForWrites(6)
        try dashboard.verifyAuthenticationRequest(using: pairing.session, counter: 7)
        dashboard.controller.receiveNotification(try pairing.session.encryptFrame(counter: 8, frame: dashboard.reply(command: 0x5D, result: 0)))
        try await dashboard.waitForCompletion()

        XCTAssertFalse(dashboard.controller.authenticated)
        XCTAssertTrue(dashboard.saved.isEmpty)
        XCTAssertTrue(dashboard.controller.status.contains("认证失败"))
    }

    func testDisconnectWhileWaitingForPairingKeepsNextConnectionUsable() async throws {
        let dashboard = try PairingDashboard()
        defer { dashboard.controller.disconnect() }
        try await dashboard.identify()
        _ = try await dashboard.startPairing()
        dashboard.controller.disconnect()
        XCTAssertFalse(dashboard.controller.isHandshaking)
        XCTAssertNil(dashboard.controller.identitySerial)
        XCTAssertEqual(dashboard.controller.status, "已断开")

        try await dashboard.identify()
        XCTAssertFalse(dashboard.controller.authenticated)
        XCTAssertTrue(dashboard.saved.isEmpty)
    }

    func testKeyStoreFailureKeepsAuthenticatedSessionUsable() async throws {
        let dashboard = try PairingDashboard(keyStoreAvailable: false)
        defer { dashboard.controller.disconnect() }
        try await dashboard.identify()
        let pairing = try await dashboard.startPairing()
        dashboard.controller.receiveNotification(try dashboard.pairingResponse(result: 1, counter: 6))
        try await dashboard.waitForWrites(6)
        dashboard.controller.receiveNotification(try pairing.session.encryptFrame(counter: 8, frame: dashboard.reply(command: 0x5D, result: 1)))
        try await dashboard.waitForCompletion()

        XCTAssertTrue(dashboard.controller.authenticated)
        XCTAssertTrue(dashboard.saved.isEmpty)
        XCTAssertTrue(dashboard.controller.status.contains("无法安全保存"))
    }

    func testSavedKeyAuthenticatesWithResultByteSet() async throws {
        let password = Data(repeating: 0xCA, count: 16)
        let dashboard = try PairingDashboard(storedKey: password)
        defer { dashboard.controller.disconnect() }
        try await dashboard.identify()
        dashboard.controller.loginWithSavedKey()
        try await dashboard.waitForWrites(2)
        let session = try dashboard.session(for: password)
        try dashboard.verifyAuthenticationRequest(using: session, counter: 2)
        dashboard.controller.receiveNotification(try session.encryptFrame(counter: 3, frame: dashboard.reply(command: 0x5D, result: 1)))
        try await dashboard.waitForCompletion()

        XCTAssertTrue(dashboard.controller.authenticated)
        XCTAssertTrue(dashboard.saved.isEmpty)
        XCTAssertEqual(dashboard.controller.status, "车辆认证成功")
    }
}

extension XCTestCase {
    @MainActor
    func authenticatedDashboard() async throws -> (PairingDashboard, Encryption2) {
        let password = Data(repeating: 0xAB, count: 16)
        let dashboard = try PairingDashboard(storedKey: password)
        dashboard.controller.readBFG()
        XCTAssertFalse(dashboard.controller.isReadingBFG)
        XCTAssertTrue(dashboard.writes.isEmpty)
        try await dashboard.identify()
        dashboard.controller.loginWithSavedKey()
        try await dashboard.waitForWrites(2)
        let session = try dashboard.session(for: password)
        let reply = dashboard.reply(command: 0x5D, result: 1)
        dashboard.controller.receiveNotification(try session.encryptFrame(counter: 3, frame: reply))
        try await dashboard.waitForCompletion()
        XCTAssertTrue(dashboard.controller.authenticated)
        return (dashboard, session)
    }
}

@MainActor
final class BFGReadTests: XCTestCase {
    private func respondToRead(_ dashboard: PairingDashboard, session: Encryption2, includeVoltage: Bool) async throws {
        let requests: [[UInt8]] = [[0x10, 0, 1], [0x10, 2, 1], [0x10, 0x1C, 2], [1, 0x92, 2]]
        let replies: [[UInt8]] = [[0x52], [86], [0xB4, 0x5F], [0x03, 0xAB]]
        dashboard.controller.readBFG()
        dashboard.controller.readBFG()
        XCTAssertTrue(dashboard.controller.isBusy)
        XCTAssertFalse(dashboard.controller.isWritingFirmware)
        for (index, fields) in requests.enumerated() {
            try await dashboard.waitForWrites(index + 3)
            let request = try session.decryptFrame(XCTUnwrap(dashboard.writes.last))
            XCTAssertTrue(request.valid)
            XCTAssertEqual(request.plain, Data([0x5A, 0xA5, 1, 0x3E, fields[0], 1, fields[1], fields[2]]))
            if !includeVoltage && index == 3 { break }
            let frame = Data([0x5A, 0xA5, fields[2], fields[0], 0x3E, 4, fields[1]] + replies[index])
            let packet = try session.encryptFrame(counter: UInt16(5 + index * 2), frame: frame)
            dashboard.controller.receiveNotification(packet.prefix(3))
            dashboard.controller.receiveNotification(packet.dropFirst(3))
        }
        try await dashboard.waitForBFG()
        XCTAssertEqual(dashboard.writes.count, 6)
    }

    func testAuthenticatedReadsAreSerializedAndDisconnectClearsSample() async throws {
        let (dashboard, session) = try await authenticatedDashboard()
        try await respondToRead(dashboard, session: session, includeVoltage: true)
        XCTAssertEqual(dashboard.controller.bfgSnapshot, BFGSnapshot(profile: 0x52, charge: 86, reportedCapacityMAh: 24500,
                                                                     displayVoltageConfig: 0xAB03))
        XCTAssertFalse(dashboard.controller.isBusy)
        dashboard.controller.disconnect()
        XCTAssertNil(dashboard.controller.bfgSnapshot)
    }

    func testMissingDisplayReplyPreservesBFGSample() async throws {
        let (dashboard, session) = try await authenticatedDashboard()
        defer { dashboard.controller.disconnect() }
        try await respondToRead(dashboard, session: session, includeVoltage: false)
        let snapshot = try XCTUnwrap(dashboard.controller.bfgSnapshot)
        XCTAssertNil(snapshot.displayVoltage)
        XCTAssertEqual(snapshot.chargePercent, 86)
        XCTAssertEqual(snapshot.reportedCapacityMAh, 24500)
    }

    func testDisconnectDuringReadCancelsRemainingRequests() async throws {
        let (dashboard, _) = try await authenticatedDashboard()
        dashboard.controller.readBFG()
        try await dashboard.waitForWrites(3)
        dashboard.controller.disconnect()
        await Task.yield()
        XCTAssertNil(dashboard.controller.bfgSnapshot)
        XCTAssertFalse(dashboard.controller.isBusy)
        XCTAssertEqual(dashboard.controller.status, "已断开")
        XCTAssertEqual(dashboard.writes.count, 3)
    }
}

@MainActor
final class PairingDashboard {
    struct SavedKey: Equatable {
        let password: Data
        let device: String
    }

    let id = UUID()
    let name = "4LDA1234567890"
    private let auth = Data(0..<16)
    private let initialCipher: Encryption2
    private var pairingCipher: Encryption2
    private let keyStoreAvailable: Bool
    private let storedKey: Data?
    private(set) var writes: [Data] = []
    var onWrite: ((Data) throws -> Void)?
    private(set) var saved: [SavedKey] = []
    lazy var controller = NinebotBLEController(loadPairingKey: { [unowned self] device in
        device == id.uuidString ? storedKey : nil
    }, tftPacketInterval: .zero) { [unowned self] password, device in
        guard keyStoreAvailable else { throw NinebotError.bluetooth("无法安全保存配对密钥") }
        saved.append(SavedKey(password: password, device: device))
    }

    init(keyStoreAvailable: Bool = true, storedKey: Data? = nil) throws {
        self.keyStoreAvailable = keyStoreAvailable
        self.storedKey = storedKey
        initialCipher = try Encryption2(deviceName: name)
        pairingCipher = initialCipher
        try pairingCipher.establishPairing(deviceName: name, auth: auth)
    }

    func identify() async throws {
        let nextWrite = writes.count + 1
        controller.startHandshake(deviceID: id, deviceName: name) { [unowned self] wire in
            writes.append(wire)
            try onWrite?(wire)
        }
        try await waitForWrites(nextWrite)
        // Generated with the upstream Android NinebotEncryption2 at 037ce5db.
        XCTAssertEqual(writes.last, Data([0x5A, 0xA5, 0x00, 0xC8, 0xB5, 0x4B, 0xEF, 0x00, 0x00, 0x62, 0xFF, 0x00, 0x00]))
        let identity = reply(command: 0x5B, result: storedKey == nil ? 0 : 1, payload: auth + Data(name.utf8))
        let wire = try initialCipher.encryptInitial(identity)
        controller.receiveNotification(Data([0x00, 0x10]) + wire.prefix(2))
        controller.receiveNotification(wire.dropFirst(2).prefix(7))
        controller.receiveNotification(wire.dropFirst(9))
        try await waitForCompletion()
        XCTAssertEqual(controller.identitySerial, name)
    }

    func startPairing(tapTwice: Bool = false) async throws -> (password: Data, session: Encryption2) {
        let start = writes.count
        controller.pairTemporarily()
        if tapTwice { controller.pairTemporarily() }
        try await waitForWrites(start + 4)
        let request = try pairingCipher.decryptFrame(writes[start + 3])
        XCTAssertTrue(request.valid)
        XCTAssertEqual(request.counter, 5)
        XCTAssertEqual(request.plain.prefix(7), Data([0x5A, 0xA5, 32, 0x3E, 0x04, 0x5C, 0]))
        XCTAssertEqual(request.plain.count, 39)

        let password = Data(request.plain.dropFirst(7).prefix(16))
        let session = try session(for: password)
        for (index, wire) in writes[start..<start + 3].enumerated() {
            try verifyAuthenticationRequest(wire, using: session, counter: UInt16(2 + index))
        }
        return (password, session)
    }

    func session(for password: Data) throws -> Encryption2 {
        var cipher = initialCipher
        try cipher.establish(password: password, auth: auth)
        return cipher
    }

    func verifyAuthenticationRequest(using cipher: Encryption2, counter: UInt16) throws {
        try verifyAuthenticationRequest(XCTUnwrap(writes.last), using: cipher, counter: counter)
    }

    private func verifyAuthenticationRequest(_ wire: Data, using cipher: Encryption2, counter: UInt16) throws {
        let request = try cipher.decryptFrame(wire)
        XCTAssertTrue(request.valid)
        XCTAssertEqual(request.counter, counter)
        XCTAssertEqual(request.plain, Data([0x5A, 0xA5, 14, 0x3E, 0x04, 0x5D, 0]) + Data(name.utf8))
    }

    func pairingResponse(result: UInt8, counter: UInt16) throws -> Data {
        let wire = try pairingCipher.encryptFrame(counter: counter, frame: reply(command: 0x5C, result: result))
        // Check the simulated dashboard's packet against independent Android vectors.
        switch (result, counter) {
        case (0, 6):
            XCTAssertEqual(wire, Data([0x5A, 0xA5, 0x00, 0x4B, 0xB0, 0xFB, 0x66, 0xAC, 0x99, 0xFE, 0x51, 0x00, 0x06]))
        case (1, 7):
            XCTAssertEqual(wire, Data([0x5A, 0xA5, 0x00, 0x9C, 0xFB, 0x2F, 0xD6, 0xFB, 0xA1, 0x65, 0xF7, 0x00, 0x07]))
        default:
            break
        }
        return wire
    }

    func reply(command: UInt8, result: UInt8, payload: Data = Data()) -> Data {
        Data([0x5A, 0xA5, UInt8(payload.count), 0x04, 0x3E, command, result]) + payload
    }

    func waitForWrites(_ count: Int) async throws {
        try await wait("等待第 \(count) 条 BLE 写入") { writes.count >= count }
    }

    func waitForCompletion() async throws {
        try await wait("等待蓝牙握手结束") { !controller.isHandshaking }
    }

    func waitForBFG() async throws {
        try await wait("等待电池信息读取结束") { !controller.isReadingBFG }
    }

    func wait(_ description: String, timeout: Duration = .seconds(5), until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NinebotError.bluetooth("\(description)超时") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

final class NinebotCoreTests: XCTestCase {
    func testFirmwareFileReaderImportsBINAndUppercaseExtension() throws {
        try withImportDirectory { directory in
            let expected = Data([0x4E, 0x39, 0x42, 0x54, 0xFF])
            for name in ["display-firmware.bin", "display-firmware.BIN", "仪表主题.Bin"] {
                let url = directory.appendingPathComponent(name)
                try expected.write(to: url)
                let imported = try FirmwareFileReader.readBIN(from: url)
                try FileManager.default.removeItem(at: url)
                XCTAssertEqual(imported, expected)
            }
        }
    }

    func testFirmwareFileReaderRejectsNonBINAndEmptyFiles() throws {
        try withImportDirectory { directory in
            let textURL = directory.appendingPathComponent("notes.txt")
            let emptyURL = directory.appendingPathComponent("empty.bin")
            try Data("not firmware".utf8).write(to: textURL)
            try Data().write(to: emptyURL)
            XCTAssertThrowsError(try FirmwareFileReader.readBIN(from: textURL)) {
                XCTAssertTrue($0.localizedDescription.contains(".bin"))
            }
            XCTAssertThrowsError(try FirmwareFileReader.readBIN(from: emptyURL)) {
                XCTAssertTrue($0.localizedDescription.contains("为空"))
            }
        }
    }

    func testFirmwareFileReaderRejectsFoldersAndReportsUnavailableBIN() throws {
        try withImportDirectory { directory in
            let missingURL = directory.appendingPathComponent("missing.bin")
            let folderURL = directory.appendingPathComponent("folder.bin", isDirectory: true)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            for url in [missingURL, folderURL] {
                XCTAssertThrowsError(try FirmwareFileReader.readBIN(from: url)) {
                    XCTAssertTrue($0.localizedDescription.contains("读取固件文件失败") ||
                                  $0.localizedDescription.contains("无法提供"))
                }
            }
        }
    }

    @MainActor
    func testFirmwarePickerAcceptsProviderSpecificItemsAndUsesCopyImport() throws {
        let picker = FirmwareDocumentPicker(onCompletion: { _ in }, onCancel: {})
        let coordinator = picker.makeCoordinator()
        let controller = picker.makePicker(delegate: coordinator)
        let allowed = FirmwareDocumentPicker.allowedContentTypes
        let providerType = try XCTUnwrap(UTType(tag: "ninebot-provider-firmware", tagClass: .filenameExtension, conformingTo: .item))
        for type in [providerType, .data, try XCTUnwrap(UTType(filenameExtension: "bin"))] {
            XCTAssertTrue(allowed.contains { type.conforms(to: $0) })
        }
        XCTAssertEqual(controller.documentPickerMode, .import)
        XCTAssertFalse(controller.allowsMultipleSelection)
        XCTAssertTrue(controller.delegate === coordinator)
        XCTAssertTrue(FirmwareFileTypes.binary.conforms(to: .data))
        XCTAssertTrue(FirmwareDocument.readableContentTypes.contains(FirmwareFileTypes.binary))
    }

    func testAppRegistersBINExtensionAsImportedData() throws {
        let importedTypes = try XCTUnwrap(FirmwareAssetCatalog.appBundle.infoDictionary?["UTImportedTypeDeclarations"] as? [[String: Any]])
        let identifier = "com.reawork.ninebot-firmware-binary"
        let firmwareType = try XCTUnwrap(importedTypes.first { $0["UTTypeIdentifier"] as? String == identifier })
        let conformsTo = try XCTUnwrap(firmwareType["UTTypeConformsTo"] as? [String])
        let tagSpecification = try XCTUnwrap(firmwareType["UTTypeTagSpecification"] as? [String: Any])
        XCTAssertTrue(conformsTo.contains(UTType.data.identifier))
        XCTAssertEqual(tagSpecification["public.filename-extension"] as? [String], ["bin"])
    }

    @MainActor
    func testFirmwarePickerSelectionAndCancellationHaveSeparateCallbacks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("display.bin")
        var selected: [URL]?
        var cancellationCount = 0
        let picker = FirmwareDocumentPicker(onCompletion: { selected = try? $0.get() },
                                            onCancel: { cancellationCount += 1 })
        let coordinator = picker.makeCoordinator()
        let controller = picker.makePicker(delegate: coordinator)
        coordinator.documentPickerWasCancelled(controller)
        XCTAssertEqual(cancellationCount, 1)
        XCTAssertNil(selected)
        coordinator.documentPicker(controller, didPickDocumentsAt: [url])
        XCTAssertEqual(selected, [url])
        XCTAssertEqual(cancellationCount, 1)
    }

    private func withImportDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    func testFirmwareCipherRoundTripsClassicAndXTEA() throws {
        let payload = Data((0..<257).map { UInt8(truncatingIfNeeded: $0 * 17) })
        for variant in [NinebotTEAVariant.tea, .xtea] {
            let cipher = NinebotTEA(variant: variant)
            let decoded = try cipher.decrypt(cipher.encrypt(payload))
            XCTAssertEqual(Data(decoded.prefix(payload.count)), payload)
            XCTAssertTrue(decoded.dropFirst(payload.count).allSatisfy { $0 == 0 })
        }
    }

    func testFirmwareCipherRejectsCorruption() throws {
        let cipher = NinebotTEA()
        var encrypted = cipher.encrypt(Data("firmware".utf8))
        encrypted[encrypted.startIndex] ^= 1
        XCTAssertThrowsError(try cipher.decrypt(encrypted))
    }

    func testModelCatalogUsesBroadcastPrefix() {
        XCTAssertEqual(NinebotModelCatalog.displayName("4LDA12345678901"), "Mz3 30")
        XCTAssertNil(NinebotModelCatalog.displayName("UNKNOWN"))
    }

    func testSharedModelPrefixDoesNotPickFirmwareProfile() {
        XCTAssertEqual(NinebotModelCatalog.displayName("2PDA1234567890"), "MzMAX 2025 / MMAX2 110P")
        XCTAssertNil(NinebotModelProfile.suggested(for: "2PDA1234567890"))
    }

    func testMmax110Mk2UsesItsDedicatedStockFirmware() {
        XCTAssertEqual(NinebotModelCatalog.displayName("2VDA1234567890"), "MMAX110 Mk2")
        XCTAssertEqual(NinebotModelProfile.suggested(for: "2VDA1234567890"), .mmax110Mk2)
        XCTAssertEqual(NinebotModelProfile.mmax110Mk2.disFirmware, ["MMAX110_MK2_stock.bin"])
    }

    func testGenericTFTProfileIncludesXiaomiTheme() {
        XCTAssertTrue(NinebotModelProfile.genericTFT.disFirmware.isEmpty)
        XCTAssertEqual(Set(NinebotModelProfile.genericTFT.tftFirmware), [
            "tft_2.5.15_firmware.bin",
            "tft_2.5.15_firmware_stock.bin",
            "tft_2.5.15_firmware_optimize.bin"
        ])
        XCTAssertFalse(NinebotModelProfile.genericTFT.hasThrottleDiagnostics)
        XCTAssertNil(NinebotModelProfile.suggested(for: "UNKNOWN"))
        XCTAssertNil(NinebotModelProfile.suggested(for: nil))
    }

    func testFirmwareCatalogHasUniqueNamesAndValidReleaseMetadata() throws {
        XCTAssertEqual(Set(FirmwareAssetCatalog.all.map(\.fileName)).count, FirmwareAssetCatalog.all.count)
        XCTAssertGreaterThanOrEqual(FirmwareAssetCatalog.all.count, 43)
        for firmware in FirmwareAssetCatalog.all {
            XCTAssertEqual(firmware.sha256.count, 64, firmware.fileName)
            XCTAssertTrue(firmware.sha256.allSatisfy(\.isHexDigit), firmware.fileName)
            XCTAssertGreaterThan(firmware.size, 0, firmware.fileName)
            XCTAssertEqual(firmware.downloadURL.lastPathComponent, firmware.fileName)
        }
        XCTAssertEqual(FirmwareAssetCatalog.releasePageURL.absoluteString,
                       "https://github.com/Boos4721/NinebotDebug-iOS/releases/latest")
        XCTAssertEqual(FirmwareAssetCatalog.item(named: "tft_2.5.15_firmware.bin")?.sha256,
                       "e4fe099ca788b1b90da9910602695ac3bbfdcb0723e3e00ea5c1bb0b50cc4be2")
    }

    func testIPAReleaseMetadataAndDownloadRoutes() throws {
        let update = try XCTUnwrap(FirmwareAssetCatalog.bundled.configuration.iosUpdate)
        let version = try XCTUnwrap(FirmwareAssetCatalog.appBundle.infoDictionary?["CFBundleShortVersionString"] as? String)
        XCTAssertEqual(update.versionName, version)
        XCTAssertEqual(update.versionCode, RemoteUpdateInfo.currentVersionCode)
        XCTAssertEqual(RemoteUpdateInfo.currentVersion, "\(version) (\(update.versionCode))")
        XCTAssertEqual(RemoteUpdateInfo.currentVersion, update.displayVersion)
        XCTAssertEqual(update.releaseIPA, update.downloadURL)
        XCTAssertFalse(update.updateAvailable)
        let releases = "https://github.com/Boos4721/NinebotDebug-iOS/releases"
        let file = "NinebotDebug-iOS-unsigned.ipa"
        XCTAssertEqual(update.downloadURL?.absoluteString, "\(releases)/download/ios-v\(version)/\(file)")
        XCTAssertEqual(FirmwareAssetCatalog.ipaURL.absoluteString, "\(releases)/latest/download/\(file)")
        XCTAssertEqual(FirmwareDownloadRoute.ghProxyCom.url(for: FirmwareAssetCatalog.ipaURL).absoluteString,
                       "https://gh-proxy.com/\(releases)/latest/download/\(file)")
    }

    func testTFTThemeNameAndOrderSurviveCatalogMerge() throws {
        let bundled = FirmwareAssetCatalog.bundled
        let profile = NinebotModelProfile.genericTFT
        XCTAssertEqual(profile.displayName, "TFT 2.5.15")
        for manifest in [bundled, bundled.merging(with: bundled)] {
            let first = try XCTUnwrap(manifest.items(for: profile, kind: .tft).first)
            XCTAssertEqual(first.fileName, "tft_2.5.15_firmware.bin")
            XCTAssertEqual(first.displayName, "小米主题固件 · TFT v2.5.15")
            XCTAssertTrue(first.profiles.contains(profile.rawValue))
        }
    }

    func testFirmwareDownloadRoutesAndProxyValidation() throws {
        let firmware = try XCTUnwrap(FirmwareAssetCatalog.item(named: "tft_2.5.15_firmware.bin"))
        XCTAssertEqual(firmware.downloadURL.absoluteString,
                       "https://raw.githubusercontent.com/Boos4721/NinebotDebug-iOS/main/FirmwareAssets/tft_2.5.15_firmware.bin")
        for route in [FirmwareDownloadRoute.ghProxyCom, .githubTbap, .ghm, .ghProxyCDN] {
            XCTAssertEqual(route.url(for: firmware).absoluteString,
                           "https://\(route.rawValue)/\(firmware.downloadURL.absoluteString)")
        }
        XCTAssertEqual(FirmwareDownloadRoute.default, .ghProxyCom)
        XCTAssertEqual(FirmwareDownloadRoute.github.fallback, .ghProxyCom)
        XCTAssertEqual(FirmwareDownloadRoute.ghm.fallback, .github)
        XCTAssertEqual(FirmwareDownloadRoute.ghProxyCDN.url(for: firmware).host, "cdn.gh-proxy.org")
    }

    func testFirmwareManifestParsesRepositoryAssetsAndAppUpdate() throws {
        let manifest = try FirmwareManifest.parse(manifestData(path: "FirmwareAssets/test.bin"))
        let item = try XCTUnwrap(manifest.item(named: "test.bin"))

        XCTAssertEqual(manifest.revision, "fixture-1")
        XCTAssertEqual(item.kind, .tft)
        XCTAssertEqual(item.profiles, [NinebotModelProfile.genericTFT.rawValue])
        XCTAssertTrue(item.isEncrypted)
        XCTAssertEqual(item.downloadURL.absoluteString,
                       "https://raw.githubusercontent.com/Boos4721/NinebotDebug-iOS/main/FirmwareAssets/test.bin")
        XCTAssertEqual(manifest.configuration.iosUpdate?.versionName, "2.8.8")
    }

    func testFirmwareManifestRejectsUnsafePathsAndDuplicateNames() throws {
        for path in ["FirmwareAssets/../test.bin", "FirmwareAssets/%2e%2e/test.bin", "FirmwareAssets\\test.bin"] {
            XCTAssertThrowsError(try FirmwareManifest.parse(manifestData(path: path)), path)
        }

        XCTAssertThrowsError(try FirmwareManifest.parse(manifestData(path: "FirmwareAssets/test.bin", duplicate: true)))
    }

    private func manifestData(path: String, duplicate: Bool = false) throws -> Data {
        let item: [String: Any] = [
            "fileName": "test.bin",
            "displayName": "Test firmware",
            "kind": "tft",
            "profiles": [NinebotModelProfile.genericTFT.rawValue],
            "path": path,
            "size": 4,
            "sha256": String(repeating: "a", count: 64),
            "encrypted": true
        ]
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "revision": "fixture-1",
            "appUpdate": ["iosVersionCode": 80, "iosVersionName": "2.8.8"],
            "firmware": duplicate ? [item, item] : [item]
        ])
    }

    func testReleaseFirmwareValidatesDownloadedBytes() throws {
        let payload = Data("release firmware".utf8)
        let firmware = ReleaseFirmware(fileName: "fixture.bin", sha256: "525b592022adbd420f11ea18051decba4165fec521fc95e029859fb180229551",
                                       size: payload.count, displayName: "Fixture", note: nil)
        XCTAssertNoThrow(try firmware.validate(payload))
        XCTAssertThrowsError(try firmware.validate(Data("corrupted".utf8)))
    }

    func testFirmwareDownloaderCachesVerifiedBytesAndClearsCache() async throws {
        try await withFirmwareDownloader { firmware, downloader, directory in
            FirmwareDownloadURLProtocol.respond(with: [.success((200, self.downloadPayload))])
            let downloaded = try await downloader.download(firmware, preferredRoute: .ghProxyCom)
            XCTAssertEqual(downloaded.data, self.downloadPayload)
            XCTAssertEqual(downloaded.source, "gh-proxy.com")
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["gh-proxy.com"])

            FirmwareDownloadURLProtocol.respond(with: [])
            let cached = try await downloader.download(firmware, preferredRoute: .github)
            XCTAssertEqual(cached.data, self.downloadPayload)
            XCTAssertEqual(cached.source, "本地缓存")
            XCTAssertTrue(FirmwareDownloadURLProtocol.requestedHosts.isEmpty)
            try await downloader.clearCache()
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            try await downloader.clearCache()
        }
    }

    @MainActor
    func testDownloadProgressUsesManifestSizeResetsOnFallbackAndSkipsCacheHits() async throws {
        try await withFirmwareDownloader { firmware, downloader, _ in
            let invalid = Data(repeating: 0, count: firmware.size)
            FirmwareDownloadURLProtocol.respond(with: [.success((200, invalid)), .success((200, self.downloadPayload))])
            var events: [DownloadProgress] = []
            let result = try await downloader.download(firmware, preferredRoute: .github) { events.append($0) }
            XCTAssertEqual(result.data, self.downloadPayload)
            XCTAssertEqual(events.filter { $0.received == 0 }.map(\.route), [.github, .ghProxyCom])
            XCTAssertEqual(events.filter(\.verifying).map(\.route), [.github, .ghProxyCom])
            XCTAssertTrue(events.allSatisfy { $0.total == firmware.size })
            XCTAssertEqual(events.last?.fraction, 1)
            XCTAssertEqual(events.last?.verifying, true)
            events.removeAll()
            _ = try await downloader.download(firmware, preferredRoute: .github) { events.append($0) }
            XCTAssertTrue(events.isEmpty)
        }
    }

    func testFirmwareDownloaderReplacesCorruptCache() async throws {
        try await withFirmwareDownloader { firmware, downloader, directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let cachedURL = directory.appendingPathComponent(firmware.sha256 + ".bin")
            try Data("corrupt".utf8).write(to: cachedURL)
            FirmwareDownloadURLProtocol.respond(with: [.success((200, self.downloadPayload))])
            let result = try await downloader.download(firmware, preferredRoute: .github)
            XCTAssertEqual(result.data, self.downloadPayload)
            XCTAssertEqual(try Data(contentsOf: cachedURL), self.downloadPayload)
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["github.com"])
        }
    }

    func testFirmwareDownloaderFallsBackAfterHTTPNetworkAndHashFailures() async throws {
        for failedReply: Result<(Int, Data), Error> in [
            .success((503, Data())),
            .failure(URLError(.cannotConnectToHost)),
            .success((200, Data(repeating: 0, count: downloadPayload.count)))
        ] {
            try await withFirmwareDownloader { firmware, downloader, _ in
                FirmwareDownloadURLProtocol.respond(with: [failedReply, .success((200, self.downloadPayload))])
                let result = try await downloader.download(firmware, preferredRoute: .ghm)
                XCTAssertEqual(result.data, self.downloadPayload)
                XCTAssertEqual(result.source, "GitHub")
                XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["ghm.078465.xyz", "github.com"])
            }
        }
    }

    func testFirmwareDownloaderDirectGitHubFallsBackToDefaultProxy() async throws {
        try await withFirmwareDownloader { firmware, downloader, _ in
            FirmwareDownloadURLProtocol.respond(with: [.success((404, Data())), .success((200, self.downloadPayload))])
            let result = try await downloader.download(firmware, preferredRoute: .github)
            XCTAssertEqual(result.source, "gh-proxy.com")
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["github.com", "gh-proxy.com"])
        }
    }

    func testFirmwareDownloaderReportsBothFailedSourcesWithoutCaching() async throws {
        try await withFirmwareDownloader { firmware, downloader, directory in
            FirmwareDownloadURLProtocol.respond(with: [.success((200, Data("invalid".utf8))), .success((500, Data()))])
            do {
                _ = try await downloader.download(firmware, preferredRoute: .ghProxyCDN)
                XCTFail("Invalid downloads must be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("cdn.gh-proxy.org"))
                XCTAssertTrue(error.localizedDescription.contains("GitHub"))
            }
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["cdn.gh-proxy.org", "github.com"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    func testFirmwareDownloaderReturnsVerifiedDataWhenCacheCannotBeWritten() async throws {
        try await withFirmwareDownloader { firmware, downloader, directory in
            try Data("cache path is a file".utf8).write(to: directory)
            FirmwareDownloadURLProtocol.respond(with: [.success((200, self.downloadPayload))])
            let result = try await downloader.download(firmware, preferredRoute: .github)
            XCTAssertEqual(result.data, self.downloadPayload)
            XCTAssertTrue(result.source.contains("未能保存缓存"))
        }
    }

    func testFirmwareDownloaderCancellationDoesNotTryAnotherSource() async throws {
        try await withFirmwareDownloader { firmware, downloader, _ in
            FirmwareDownloadURLProtocol.respond(with: [.failure(URLError(.cancelled))])
            do {
                _ = try await downloader.download(firmware, preferredRoute: .github)
                XCTFail("Cancellation must propagate")
            } catch is CancellationError {
            } catch {
                XCTFail("Expected cancellation, received \(error)")
            }
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["github.com"])
        }
    }

    private var downloadPayload: Data { Data("release firmware".utf8) }

    private func withFirmwareDownloader(
        _ body: (ReleaseFirmware, FirmwareReleaseDownloader, URL) async throws -> Void
    ) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: directory)
            FirmwareDownloadURLProtocol.respond(with: [])
        }
        let firmware = ReleaseFirmware(fileName: "fixture.bin", sha256: "525b592022adbd420f11ea18051decba4165fec521fc95e029859fb180229551",
                                       size: downloadPayload.count, displayName: "Fixture", note: nil)
        try await body(firmware, FirmwareReleaseDownloader(session: session, cacheDirectory: directory), directory)
    }

    func testBFGProfilesVoltageComparisonAndInvalidValues() {
        let sample = BFGSnapshot(profile: 0x52, charge: 100, reportedCapacityMAh: 24500, displayVoltageConfig: 0xF003)
        XCTAssertEqual(sample.nominalVoltage, 48)
        XCTAssertEqual(sample.displayVoltage, 48)
        XCTAssertFalse(sample.voltageMismatch)
        XCTAssertEqual(sample.chargePercent, 100)
        XCTAssertEqual(sample.nominalCapacityMAh, 24500)
        let other = BFGSnapshot(profile: 0x51, charge: 0, reportedCapacityMAh: 26000, displayVoltageConfig: 1)
        XCTAssertEqual(other.nominalVoltage, 60)
        XCTAssertEqual(other.nominalCapacityMAh, 26000)
        XCTAssertEqual(other.displayVoltage, 72)
        XCTAssertTrue(other.voltageMismatch)
        XCTAssertEqual(other.chargePercent, 0)
        let unknown = BFGSnapshot(profile: 0xFF, charge: 255, reportedCapacityMAh: 0, displayVoltageConfig: 0)
        XCTAssertNil(unknown.chargePercent)
        XCTAssertNil(unknown.nominalCapacityMAh)
        XCTAssertNil(unknown.nominalVoltage)
        XCTAssertNil(unknown.displayVoltage)
        XCTAssertFalse(unknown.voltageMismatch)
    }

    func testBFGValidatesReplyHeadersLengthsAndNonzeroDataIndices() {
        let reply = Data([0x5A, 0xA5, 2, 0x10, 0x3E, 4, 0x1C, 0xB4, 0x5F])
        XCTAssertEqual(BFGRegister.capacity.value(from: (Data([0]) + reply).dropFirst()), 24500)
        XCTAssertNil(BFGRegister.displayVoltage.value(from: reply))
        XCTAssertNil(BFGRegister.capacity.value(from: reply.dropLast()))
        XCTAssertNil(BFGRegister.profile.value(from: Data()))
        XCTAssertEqual(BFGRegister.profile.value(from: Data([0x5A, 0xA5, 2, 0x10, 0x3E, 4, 0, 0x52, 0x99])), 0x52)
        for i in 0..<7 {
            var invalid = reply
            invalid[i] ^= 1
            XCTAssertNil(BFGRegister.capacity.value(from: invalid))
        }
    }

    func testPowerPeakProtocolRoundTripAndRejectsInconsistentPercent() throws {
        let settings = PowerPeakSettings(enabled: true, thresholdPercent: 50, mode: LightingProtocol.strobe,
                                         red: 255, green: 105, blue: 180, secondRed: 0, secondGreen: 215,
                                         secondBlue: 255, strobeHz: 4)
        XCTAssertEqual(Array(PowerPeakProtocol.setRequest(settings)),
                       [0x5A,0xA5,11,0x3E,1,0x70,0xF5,3,1,50,25,255,105,180,0,215,255,0xA5])

        let reply = Data([0x5A,0xA5,21,1,0x3E,0x71,0xF5,3,1,50,25,255,105,180,0,215,255,
                          15,0xB0,0x04,0xD0,0x07,60,123,0,0,0,0xA5])
        XCTAssertEqual(PowerPeakProtocol.parse(reply)?.percent, 60)
        var malformed = reply
        malformed[22] = 61
        XCTAssertNil(PowerPeakProtocol.parse(malformed))
    }

    func testThrottleProtocolParsesReadingsAndRejectsBadMarker() {
        let settings = Data([0x5A,0xA5,12,1,0x3E,0x71,0xF2,1,0,50,1,255,105,180,0x10,0,0x80,0,0xA5])
        XCTAssertEqual(ThrottleLightingProtocol.parseSettings(settings)?.releasedRaw, 16)
        var malformedSettings = settings
        malformedSettings[18] = 0
        XCTAssertNil(ThrottleLightingProtocol.parseSettings(malformedSettings))

        let inputs = Data([0x5A,0xA5,10,1,0x3E,0x71,0xF3,1,15,120,0,1,2,0,3,0,0xA5])
        let parsed = ThrottleLightingProtocol.parseInputs(inputs)
        XCTAssertEqual(parsed?.value(source: 0), 120)
        XCTAssertEqual(parsed?.value(source: 1), 256)
        XCTAssertEqual(parsed?.value(source: 2), 2)
        XCTAssertEqual(parsed?.vcu5VAD, 3)
    }

    func testDisplayCapProtocolValidatesReplyVersionAndValue() {
        let enabled = Data([0x5A,0xA5,3,1,0x3E,0x71,0xF7,2,1,25])
        XCTAssertEqual(DisplayCapProtocol.parse(enabled), true)
        XCTAssertNil(DisplayCapProtocol.parse(Data([0x5A,0xA5,3,1,0x3E,0x71,0xF7,1,1,25])))
    }

    func testLightingProtocolEncodesAndParsesBothZones() throws {
        let parking = LightingProtocol.State(zone: LightingProtocol.parking, mode: LightingProtocol.breathing,
                                             red: 255, green: 105, blue: 180, secondRed: 0,
                                             secondGreen: 215, secondBlue: 255)
        let running = LightingProtocol.State(zone: LightingProtocol.running, mode: LightingProtocol.strobe,
                                             red: 20, green: 180, blue: 255, strobeHz: 5)
        let request = LightingProtocol.request([parking, running])
        XCTAssertEqual(request[2], 16)
        XCTAssertEqual(request[7], 4)
        XCTAssertEqual(request[8], 2 | (3 << 3))
        XCTAssertEqual(request[15], 1 | (4 << 3))
        let reply = Data([0x5A,0xA5,16,1,0x3E,0x71,0xF1,4,26,255,105,180,0,215,255,
                          33,20,180,255,20,180,255,0xA5])
        let states = try XCTUnwrap(LightingProtocol.parse(reply))
        XCTAssertEqual(states.first(where: { $0.zone == 0 })?.mode, LightingProtocol.breathing)
        XCTAssertEqual(states.first(where: { $0.zone == 1 })?.strobeHz, 5)
    }

    func testPBreathProtocolReadsAndVerifiesColor() {
        let color = RGBColorValue(red: 20, green: 180, blue: 255)
        XCTAssertEqual(Array(PBreathProtocol.setRequest(color)), [0x5A,0xA5,4,0x3E,1,0x70,0xF0,20,180,255,0xA5])
        XCTAssertEqual(PBreathProtocol.parse(Data([0x5A,0xA5,4,1,0x3E,0x71,0xF0,20,180,255,0xA5])), color)
        XCTAssertNil(PBreathProtocol.parse(Data([0x5A,0xA5,4,1,0x3E,0x71,0xF0,20,180,255,0])))
    }

    func testRemoteConfigurationAcceptsOnlyHTTPSDownloadURL() {
        let json: [String: Any] = [
            "iosVersionCode": 999,
            "iosVersionName": "2.9.0",
            "iosMinSupportedVersionCode": 77,
            "iosReleaseNotes": "Wi-Fi OTA 支持",
            "iosDownloadURL": "http://example.invalid/app.ipa"
        ]
        let configuration = RemoteConfigurationService.parse(json)
        XCTAssertEqual(configuration.iosUpdate?.versionName, "2.9.0")
        XCTAssertNil(configuration.iosUpdate?.downloadURL)
    }

    func testRemoteConfigurationIgnoresLegacyNotices() {
        let legacy: [String: Any] = ["fd": true, "fdTitle": "legacy", "fdContent": "legacy", "fdContact": "legacy"]
        XCTAssertEqual(RemoteConfigurationService.parse(legacy), RemoteConfigurationService.parse([:]))
        XCTAssertNil(RemoteConfigurationService.parse(legacy).iosUpdate)
    }
}

@MainActor
final class AppUpdateTests: XCTestCase {
    func testReleaseNotesPreferNewVersionAndFallBackToInstalledNotesOffline() async throws {
        let installed = try XCTUnwrap(FirmwareAssetCatalog.bundled.configuration.iosUpdate)
        let newer = RemoteUpdateInfo(versionCode: installed.versionCode + 1, versionName: "9.0.0", minimumVersionCode: 0,
                                     releaseNotes: "新功能", downloadURL: nil)
        let older = RemoteUpdateInfo(versionCode: installed.versionCode - 1, versionName: "1.0.0", minimumVersionCode: 0,
                                     releaseNotes: "旧说明", downloadURL: nil)
        for state in [RemoteConfigurationService.State.idle, .checking, .failed, .cached(older), .checked(older)] {
            XCTAssertEqual(state.releaseInfo, installed)
        }
        XCTAssertEqual(RemoteConfigurationService.State.checked(newer).releaseInfo, newer)
        XCTAssertEqual(RemoteConfigurationService.State.cached(newer).releaseInfo, newer)
    }

    private func withUpdateService(_ body: (RemoteConfigurationService, UserDefaults) async throws -> Void) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suite)
            FirmwareDownloadURLProtocol.respond(with: [])
        }
        try await body(RemoteConfigurationService(session: session, defaults: defaults), defaults)
    }

    private func manifest(version: String = "9.1.0", build: Int = 999, link: String? = nil) throws -> Data {
        let url = "https://github.com/Boos4721/NinebotDebug-iOS/releases/download/ios-v\(version)/NinebotDebug-iOS-unsigned.ipa"
        return try JSONSerialization.data(withJSONObject: ["appUpdate": [
            "iosVersionName": version, "iosVersionCode": build, "iosDownloadURL": link ?? url
        ]])
    }

    func testVersionComparisonAndCurrentBuildLabel() async throws {
        let installed = try XCTUnwrap(FirmwareAssetCatalog.bundled.configuration.iosUpdate)
        XCTAssertEqual(installed.displayVersion, RemoteUpdateInfo.currentVersion)
        XCTAssertEqual(RemoteConfigurationService.State.checked(installed).message, "当前版本已是最新")
        let older = RemoteUpdateInfo(versionCode: installed.versionCode - 1, versionName: "1.0.0", minimumVersionCode: 0,
                                     releaseNotes: "", downloadURL: nil)
        XCTAssertFalse(older.updateAvailable)
        XCTAssertFalse(RemoteConfigurationService.State.checked(older).message.contains("已是最新"))
        XCTAssertEqual(RemoteConfigurationService.State.checked(older).ipaURL, FirmwareAssetCatalog.ipaURL)
    }

    func testMissingUpdateUsesMirrorAndPinsDownloadToRelease() async throws {
        try await withUpdateService { service, _ in
            FirmwareDownloadURLProtocol.respond(with: [.success((200, Data("{}".utf8))), .success((200, try manifest()))])
            await service.refresh()
            let info = try XCTUnwrap(service.state.update)
            XCTAssertEqual(service.state, .checked(info))
            XCTAssertTrue(info.updateAvailable)
            XCTAssertTrue(service.state.message.contains("9.1.0 (999)"))
            XCTAssertEqual(service.state.ipaURL, info.downloadURL)
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["github.com", "gh-proxy.com"])
        }
    }

    func testFailureAndExpiredCacheCannotReportLatest() async throws {
        try await withUpdateService { service, defaults in
            let data = try manifest(version: RemoteUpdateInfo.currentVersionName, build: RemoteUpdateInfo.currentVersionCode)
            FirmwareDownloadURLProtocol.respond(with: [.success((200, data))])
            await service.refresh()
            let info = try XCTUnwrap(service.state.update)
            XCTAssertEqual(service.state, .checked(info))
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["github.com"])
            FirmwareDownloadURLProtocol.respond(with: [.failure(URLError(.notConnectedToInternet)), .success((503, data))])
            await service.refresh()
            XCTAssertEqual(service.state, .cached(info))
            XCTAssertFalse(service.state.message.contains("已是最新"))
            defaults.set(Date().addingTimeInterval(-8 * 86400).timeIntervalSince1970, forKey: "ninebot.remote-config.saved-at.v1")
            await service.refresh()
            XCTAssertEqual(service.state, .failed)
            XCTAssertNil(service.state.update)
        }
    }

    func testInvalidLinkAndStaleMirrorCannotReplaceNewerCache() async throws {
        try await withUpdateService { service, _ in
            FirmwareDownloadURLProtocol.respond(with: [.success((200, try manifest()))])
            await service.refresh()
            let info = try XCTUnwrap(service.state.update)
            FirmwareDownloadURLProtocol.respond(with: [
                .success((200, try manifest(link: "https://example.invalid/other.ipa"))),
                .success((200, try manifest(version: "9.0.0", build: 998)))
            ])
            await service.refresh()
            XCTAssertEqual(service.state, .cached(info))
            XCTAssertEqual(service.state.ipaURL, FirmwareAssetCatalog.ipaURL)
        }
    }

    func testInvalidMetadataAndCancelledCheck() async throws {
        try await withUpdateService { service, _ in
            FirmwareDownloadURLProtocol.respond(with: [.failure(URLError(.cancelled)), .success((200, try manifest()))])
            await service.refresh()
            XCTAssertEqual(service.state, .idle)
            XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["github.com"])
            FirmwareDownloadURLProtocol.respond(with: [
                .success((200, try manifest(version: ""))), .success((200, try manifest(build: 0)))
            ])
            await service.refresh()
            XCTAssertEqual(service.state, .failed)
        }
    }
}

@MainActor
final class AssetDownloadTests: XCTestCase {
    private let bytes = Data("release firmware".utf8)
    private let digest = "525b592022adbd420f11ea18051decba4165fec521fc95e029859fb180229551"
    private var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        return session
    }

    func testProgressAndUnknownLength() async throws {
        XCTAssertEqual(DownloadProgress(route: .github, received: 5, total: 10).fraction, 0.5)
        XCTAssertEqual(DownloadProgress(route: .github, received: 11, total: 10).fraction, 1)
        XCTAssertNil(DownloadProgress(route: .github, received: 5, total: 0).fraction)
        FirmwareDownloadURLProtocol.respond(with: [.success((200, bytes))])
        var events: [DownloadProgress] = []
        let result = try await AssetDownload.fetch(FirmwareAssetCatalog.ipaURL, session: session,
                                                    route: .github, limit: bytes.count) { events.append($0) }
        XCTAssertEqual(result, bytes)
        XCTAssertNil(events.first?.fraction)
        XCTAssertTrue(events.contains { $0.received > 0 && $0.total == nil })
        XCTAssertEqual(events.last?.verifying, true)
    }

    func testOversizedResponseAndCancellationNeverReachVerification() async throws {
        for cancel in [false, true] {
            FirmwareDownloadURLProtocol.respond(with: [.success((200, bytes))])
            var events: [DownloadProgress] = []
            let task = Task {
                try await AssetDownload.fetch(FirmwareAssetCatalog.ipaURL, session: session, route: .github,
                                              limit: cancel ? bytes.count : 1) { event in
                    events.append(event)
                    if cancel, event.received > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do {
                _ = try await task.value
                XCTFail("下载应提前终止")
            } catch {
                XCTAssertEqual(error is CancellationError, cancel)
            }
            XCTAssertFalse(events.contains(where: \.verifying))
        }
    }

    func testIPAVerifiesReleaseChecksumBeforeExport() async throws {
        let checksum = Data("\(digest)  NinebotDebug-iOS-unsigned.ipa\n".utf8)
        FirmwareDownloadURLProtocol.respond(with: [.success((200, checksum)), .success((200, bytes))])
        var events: [DownloadProgress] = []
        let data = try await AssetDownload.ipa(for: .idle, session: session) { events.append($0) }
        XCTAssertEqual(data, bytes)
        XCTAssertEqual(events.last?.received, bytes.count)
        XCTAssertEqual(events.filter(\.verifying).count, 1)
        XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts, ["github.com", "github.com"])
        for bad in [checksum, Data("\(digest) other.ipa".utf8), Data("<html>".utf8)] {
            FirmwareDownloadURLProtocol.respond(with: [.success((200, bad)), .success((200, Data([1])))])
            do {
                _ = try await AssetDownload.ipa(for: .idle, session: session)
                XCTFail("校验失败的安装包不应导出")
            } catch {
                XCTAssertEqual(FirmwareDownloadURLProtocol.requestedHosts.count, bad == checksum ? 2 : 1)
            }
        }
    }
}

final class FirmwareCacheTests: XCTestCase {
    private let bytes = Data("release firmware".utf8)
    private let digest = "525b592022adbd420f11ea18051decba4165fec521fc95e029859fb180229551"

    private func withCache(_ body: (FirmwareReleaseDownloader, URL, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = folder.appendingPathComponent("cache")
        let original = folder.appendingPathComponent("仪表.BIN")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try bytes.write(to: original)
        try await body(FirmwareReleaseDownloader(cacheDirectory: cache), cache, original)
    }

    func testImportsSurviveRestartAndGroupIdenticalBytesByKind() async throws {
        try await withCache { store, folder, source in
            let empty = try await store.cacheEntries(manifest: .emptyForTesting, profile: nil)
            XCTAssertTrue(empty.isEmpty)
            for kind: FirmwareKind in [.tft, .tft, .dis] {
                let result = try await store.importBIN(from: source, kind: kind)
                XCTAssertEqual(result.data, self.bytes)
                XCTAssertTrue(result.source.contains("已缓存"))
            }
            try Data([1, 2, 3]).write(to: source)
            _ = try await store.importBIN(from: source, kind: .tft)
            try FileManager.default.removeItem(at: source)
            let reopened = FirmwareReleaseDownloader(cacheDirectory: folder)
            let files = try await reopened.cacheEntries(manifest: .emptyForTesting, profile: nil)
            XCTAssertEqual(files.count, 3)
            XCTAssertTrue(files.allSatisfy { $0.fileName == "仪表.BIN" && $0.isImport && $0.canLoad(for: nil) })
            XCTAssertEqual(files.reduce(0) { $0 + $1.size }, self.bytes.count * 2 + 3)
            let dis = try XCTUnwrap(files.first { $0.kind == .dis })
            let data = try await reopened.cachedData(for: dis)
            XCTAssertEqual(data, self.bytes)
            XCTAssertEqual(dis.sha256, self.digest)
            try await reopened.removeCached(dis)
            let remaining = try await reopened.cacheEntries(manifest: .emptyForTesting, profile: nil)
            XCTAssertEqual(remaining.map(\.kind), [.tft, .tft])
        }
    }

    func testLegacyDownloadChoosesProfileAliasAndAllowsExportAfterRemovalFromManifest() async throws {
        try await withCache { store, folder, _ in
            let aliases = [NinebotModelProfile.mz3, .genericTFT].map { model in
                ReleaseFirmware(fileName: model.rawValue + ".bin", sha256: self.digest, size: self.bytes.count,
                                displayName: model.rawValue, note: "note", profiles: [model.rawValue], isEncrypted: true)
            }
            let manifest = FirmwareManifest(revision: "test", firmware: aliases, configuration: .init(iosUpdate: nil))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try self.bytes.write(to: folder.appendingPathComponent(self.digest + ".bin"))
            let files = try await store.cacheEntries(manifest: manifest, profile: .genericTFT)
            XCTAssertEqual(files.count, 1)
            let entry = try XCTUnwrap(files.first)
            XCTAssertFalse(entry.isImport)
            XCTAssertTrue(entry.canLoad(for: .genericTFT))
            XCTAssertFalse(entry.canLoad(for: .mmax2))
            XCTAssertFalse(entry.canLoad(for: nil))
            XCTAssertEqual(entry.asset, aliases[1])
            let detached = try await store.cacheEntries(manifest: .emptyForTesting, profile: nil)
            let orphan = try XCTUnwrap(detached.first)
            XCTAssertFalse(orphan.canLoad(for: .genericTFT))
            let data = try await store.cachedData(for: orphan)
            XCTAssertEqual(data, self.bytes)
        }
    }

    func testCorruptAndMissingEntriesFailBeforeLoadingOrExport() async throws {
        try await withCache { store, folder, source in
            _ = try await store.importBIN(from: source, kind: .tft)
            let files = try await store.cacheEntries(manifest: .emptyForTesting, profile: nil)
            let file = try XCTUnwrap(files.first)
            let url = folder.appendingPathComponent(file.id)
            for invalid in [Data(repeating: 0, count: self.bytes.count), Data()] {
                try invalid.write(to: url)
                do { _ = try await store.cachedData(for: file); XCTFail("Accepted a corrupt BIN") }
                catch { XCTAssertTrue(error is NinebotError) }
            }
            try await store.removeCached(file)
            do { _ = try await store.cachedData(for: file); XCTFail("Accepted a missing BIN") }
            catch { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
            XCTAssertEqual(try Data(contentsOf: source), self.bytes)
        }
    }

    func testClearPreservesOriginalUnrelatedFilesAndSymlinks() async throws {
        try await withCache { store, folder, source in
            _ = try await store.importBIN(from: source, kind: .tft)
            let backup = folder.appendingPathComponent("my-backup.bin")
            let link = folder.appendingPathComponent(self.digest + ".bin")
            try self.bytes.write(to: backup)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
            try await store.clearCache()
            let files = try await store.cacheEntries(manifest: .emptyForTesting, profile: nil)
            XCTAssertTrue(files.isEmpty)
            for url in [backup, source, link] { XCTAssertEqual(try Data(contentsOf: url), self.bytes) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
        }
    }

    func testUnwritableCacheStillImportsOriginalData() async throws {
        try await withCache { store, folder, source in
            try Data([0]).write(to: folder)
            let result = try await store.importBIN(from: source, kind: .dis)
            XCTAssertEqual(result.data, self.bytes)
            XCTAssertTrue(result.source.contains("未能保存缓存"))
        }
    }
}

private extension FirmwareManifest {
    static var emptyForTesting: Self { Self(revision: "test", firmware: [], configuration: .init(iosUpdate: nil)) }
}

private final class FirmwareDownloadURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var replies: [Result<(Int, Data), Error>] = []
    private static var hosts: [String] = []

    static var requestedHosts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return hosts
    }

    static func respond(with responses: [Result<(Int, Data), Error>]) {
        lock.lock()
        defer { lock.unlock() }
        replies = responses
        hosts = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.hosts.append(request.url?.host ?? "")
        let reply = Self.replies.isEmpty ? .failure(URLError(.resourceUnavailable)) : Self.replies.removeFirst()
        Self.lock.unlock()
        do {
            let (status, data) = try reply.get()
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
