import XCTest
@testable import NinebotDebug

final class NinebotCoreTests: XCTestCase {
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

    func testGenericTFTProfileOnlyUsesImportedFirmware() {
        XCTAssertTrue(NinebotModelProfile.genericTFT.disFirmware.isEmpty)
        XCTAssertTrue(NinebotModelProfile.genericTFT.tftFirmware.isEmpty)
        XCTAssertFalse(NinebotModelProfile.genericTFT.hasThrottleDiagnostics)
        XCTAssertNil(NinebotModelProfile.suggested(for: "UNKNOWN"))
        XCTAssertNil(NinebotModelProfile.suggested(for: nil))
    }

    func testFirmwareCatalogHasUniqueNamesAndValidBundledAssets() throws {
        XCTAssertEqual(Set(FirmwareAssetCatalog.all.map(\.fileName)).count, FirmwareAssetCatalog.all.count)
        for firmware in FirmwareAssetCatalog.all {
            XCTAssertEqual(firmware.sha256.count, 64, firmware.fileName)
            XCTAssertTrue(firmware.sha256.allSatisfy(\.isHexDigit), firmware.fileName)
            XCTAssertGreaterThan(firmware.size, 0, firmware.fileName)
            XCTAssertEqual(try firmware.load().count, firmware.size, firmware.fileName)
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
