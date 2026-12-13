import XCTest
import UniformTypeIdentifiers
import UIKit
@testable import NinebotDebug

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
        XCTAssertEqual(FirmwareAssetCatalog.all.count, 41)
        for firmware in FirmwareAssetCatalog.all {
            XCTAssertEqual(firmware.sha256.count, 64, firmware.fileName)
            XCTAssertTrue(firmware.sha256.allSatisfy(\.isHexDigit), firmware.fileName)
            XCTAssertGreaterThan(firmware.size, 0, firmware.fileName)
            XCTAssertEqual(firmware.downloadURL.lastPathComponent, firmware.fileName)
        }
        XCTAssertEqual(FirmwareAssetCatalog.releasePageURL.absoluteString,
                       "https://github.com/Boos4721/NinebotDebug-iOS/releases/tag/ios-v2.8.8")
        XCTAssertEqual(FirmwareAssetCatalog.item(named: "tft_2.5.15_firmware.bin")?.sha256,
                       "e4fe099ca788b1b90da9910602695ac3bbfdcb0723e3e00ea5c1bb0b50cc4be2")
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
