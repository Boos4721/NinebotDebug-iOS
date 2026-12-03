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
}
