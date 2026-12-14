import XCTest
import CryptoKit
@testable import NinebotDebug

private func littleEndian(_ number: Int) -> Data {
    withUnsafeBytes(of: UInt32(truncatingIfNeeded: number).littleEndian) { Data($0) }
}

private func fixture(_ name: String) throws -> Data {
    #if targetEnvironment(simulator) || os(macOS)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let bytes = try Data(contentsOf: root.appendingPathComponent("FirmwareAssets/\(name)"))
    try XCTUnwrap(FirmwareAssetCatalog.item(named: name)).validate(bytes)
    return bytes
    #else
    throw XCTSkip("仅从测试宿主仓库读取样本，设备不包含固件。")
    #endif
}

// Independent, in-memory IAP receiver. No sockets, peripherals or flash access.
private final class SimulatedInstrument {
    let board: UInt8
    let window: Int
    let original: Data
    var received = Data()
    var packets = 0
    var verified = false
    var restarted = false
    private var began = false

    init(_ bytes: Data, board: UInt8 = 0x23, window: Int = 128) {
        original = bytes
        self.board = board
        self.window = window
    }

    // Accept a plaintext frame after checking its transport integrity.
    func accept(_ frame: Data) throws -> Data? {
        guard frame.count >= 7, frame.prefix(2) == Data([0x5A, 0xA5]), frame.count == Int(frame[2]) + 7,
              frame[3] == 0x3E, frame[4] == board, !restarted else { throw NinebotError.invalidFrame }
        let payload = frame.dropFirst(7)
        switch frame[5] {
        case 7:
            var expected = littleEndian(original.count)
            if board == 0x23 { expected.append(contentsOf: Insecure.MD5.hash(data: original)) }
            guard !began, frame[6] == 0, payload == expected else { throw NinebotError.invalidFrame }
            began = true
            return board == 0x23 ? Data([1, UInt8(window), 0]) + littleEndian(-1) : Data()
        case 8:
            guard began, !verified, received.count < original.count,
                  Int(frame[6]) == packets % (board == 0x23 ? window : 256) else { throw NinebotError.invalidFrame }
            let count = min(128, original.count - received.count)
            guard payload.count == (board == 0x23 ? count : 128),
                  payload.dropFirst(count).allSatisfy({ $0 == 0 }) else { throw NinebotError.invalidLength }
            received.append(contentsOf: payload.prefix(count))
            packets += 1
            if board == 0x01 { return Data() }
            return packets.isMultiple(of: window) || received.count == original.count ? littleEndian(packets - 1) : nil
        case 9:
            guard began, !verified, frame[6] == 0, received == original,
                  payload == littleEndian(~received.reduce(0) { $0 + Int($1) }) else { throw NinebotError.checksumMismatch }
            verified = true
            return Data()
        case 10:
            guard verified, frame[6] == 0, payload.isEmpty else { throw NinebotError.invalidFrame }
            restarted = true
            return nil
        default: throw NinebotError.invalidFrame
        }
    }
}

private func checksum(_ data: Data) -> Data {
    Data(littleEndian(~data.dropFirst(2).reduce(0) { $0 + Int($1) }).prefix(2))
}

private func wifiReply(_ status: UInt8 = 0, _ data: Data = Data(), source: UInt8 = 0x23) -> Data {
    let frame = Data([0x5A, 0xA5, UInt8(data.count), source, 0x3E, 11, status]) + data
    return frame + checksum(frame)
}

final class WiFiWriteTests: XCTestCase {
    func testRealFirmwareReassemblesAcrossEveryWindow() async throws {
        for suffix in ["", "_stock", "_optimize"] {
            let name = "tft_2.5.15_firmware\(suffix).bin"
            let device = SimulatedInstrument(try fixture(name))
            var decoder = NinebotWiFiOTA.ResponseDecoder()
            var pending = false
            try await NinebotWiFiOTA.transfer(firmware: device.original, send: { batch in
                XCTAssertLessThanOrEqual(batch.count, 4 * 137)
                var offset = 0
                while offset < batch.count {
                    guard !pending, batch.count - offset >= 9 else { throw NinebotError.invalidFrame }
                    let end = offset + 7 + Int(batch[offset + 2])
                    guard end + 2 <= batch.count else { throw NinebotError.invalidLength }
                    let frame = Data(batch[offset..<end])
                    guard checksum(frame) == batch[end..<end + 2] else { throw NinebotError.checksumMismatch }
                    if let reply = try device.accept(frame) {
                        decoder.append(wifiReply(0, reply))
                        pending = true
                    }
                    offset = end + 2
                }
            }, receive: { _ in
                pending = false
                return try XCTUnwrap(decoder.next())
            }, onStatus: { _ in }, onProgress: { fraction in
                if fraction == 1 { XCTAssertTrue(device.restarted) }
            })
            XCTAssertTrue(device.restarted)
            XCTAssertEqual(device.packets, (device.original.count + 127) / 128)
            try XCTUnwrap(FirmwareAssetCatalog.item(named: name)).validate(device.received)
            print("Wi-Fi simulation passed \(name): \(device.received.count) bytes, \(device.packets) packets")
        }
    }

    func testSplitHeaderNoiseCoalescedResponsesAndBadChecksum() throws {
        var decoder = NinebotWiFiOTA.ResponseDecoder()
        let first = wifiReply(5, littleEndian(-1)), second = wifiReply()
        decoder.append(Data([0, 1, 0x5A]))
        XCTAssertNil(try decoder.next())
        decoder.append(wifiReply(source: 1).dropFirst() + first.prefix(5))
        XCTAssertNil(try decoder.next())
        decoder.append(first.dropFirst(5) + second)
        XCTAssertEqual(try decoder.next(), first)
        XCTAssertEqual(try decoder.next(), second)
        XCTAssertNil(try decoder.next())
        var bad = second
        bad[6] ^= 1
        decoder.append(bad)
        XCTAssertThrowsError(try decoder.next())
    }

    private func simulate(_ replies: [Data], expectFailure: Bool = false) async throws -> [Data] {
        var sent = [Data]()
        var responses = replies.makeIterator()
        do {
            try await NinebotWiFiOTA.transfer(firmware: Data((0...257).map { UInt8(truncatingIfNeeded: $0) }).dropFirst(),
                                              send: { sent.append($0) }, receive: { _ in
                guard let next = responses.next() else { throw NinebotError.bluetooth("模拟断线") }
                return next
            }, onStatus: { _ in }, onProgress: { if expectFailure { XCTAssertLessThan($0, 1) } })
            XCTAssertFalse(expectFailure)
        } catch {
            if !expectFailure { throw error }
            XCTAssertFalse(sent.contains { $0[5] == 10 })
        }
        return sent
    }

    func testResumeZeroAndRetryWithAndWithoutIndex() async throws {
        let begin = wifiReply(0, Data([1, 2, 0]) + littleEndian(0))
        let sent = try await simulate([begin, wifiReply(5), wifiReply(5, littleEndian(-1)),
                                       wifiReply(), wifiReply(), wifiReply()])
        XCTAssertEqual(sent.map { $0[5] }, [7, 8, 8, 8, 8, 9, 10])
        XCTAssertEqual(sent[1][6], 1)
        XCTAssertEqual(sent[1], sent[2])
        XCTAssertEqual(sent[3][6], 0)
        XCTAssertEqual(sent[3].count, 274)
        XCTAssertEqual(sent[4][2], 1)
    }

    func testBadResumeWriteFailureDisconnectAndCRCFailureNeverRestart() async throws {
        let cases: [([Data], [UInt8])] = [
            ([wifiReply(1)], [7]),
            ([wifiReply(0, Data([1, 2, 0]) + littleEndian(3))], [7]),
            ([wifiReply(), wifiReply(5, littleEndian(42))], [7, 8]),
            ([wifiReply(), wifiReply(2)], [7, 8]),
            ([wifiReply()], [7, 8]),
            ([wifiReply(), wifiReply(), wifiReply(3)], [7, 8, 9])
        ]
        for (replies, commands) in cases {
            let sent = try await simulate(replies, expectFailure: true)
            XCTAssertEqual(sent.map { $0[5] }, commands)
        }
    }

    func testRepeatedRewindCannotResetRetryBudget() async throws {
        let begin = wifiReply(0, Data([1, 2, 0]))
        let loop = [wifiReply(), wifiReply(5, littleEndian(-1))]
        let sent = try await simulate([begin] + Array(repeating: loop, count: 7).flatMap { $0 }, expectFailure: true)
        XCTAssertEqual(sent.count, 13)
    }
}

@MainActor
final class BLEWriteTests: XCTestCase {
    // Use the app's normal authenticated transport. Only replace the radio and the inter-packet delay.
    private func respond(_ dashboard: PairingDashboard, _ session: Encryption2,
                         with handler: @escaping (Data) throws -> (UInt8, Data)?) {
        dashboard.onWrite = { [unowned dashboard] wire in
            let request = try session.decryptFrame(wire)
            guard request.valid else { throw NinebotError.authenticationFailed }
            guard let (status, payload) = try handler(request.plain) else { return }
            let command: UInt8 = request.plain[5] == 1 ? 4 : 11
            let reply = Data([0x5A, 0xA5, UInt8(payload.count), request.plain[4], 0x3E, command, status]) + payload
            let packet = try session.encryptFrame(counter: request.counter + 1, frame: reply)
            dashboard.controller.receiveNotification(packet.prefix(3))
            dashboard.controller.receiveNotification(packet.dropFirst(3))
        }
    }

    func testFullEncryptedTFTAndDISWritesReassembleOriginalBytes() async throws {
        for (name, route) in [("tft_2.5.15_firmware_stock.bin", FirmwareRoute.tftBLE),
                              ("CZ90_DIS_v1323_stock.bin", FirmwareRoute.disBLE)] {
            let (dashboard, session) = try await authenticatedDashboard()
            let controller = dashboard.controller
            defer { controller.disconnect() }
            let device = SimulatedInstrument(try fixture(name), board: route == .tftBLE ? 0x23 : 1)
            respond(dashboard, session) { try device.accept($0).map { (0, $0) } }
            controller.writeFirmware(device.original, via: route, connection: controller.connectionID)
            controller.writeFirmware(Data([1]), via: .disBLE, connection: controller.connectionID)
            XCTAssertEqual(controller.writingRoute, route)
            try await dashboard.wait("等待蓝牙传输结束", timeout: .seconds(120)) { !controller.isBusy }
            XCTAssertEqual(controller.firmwareNotice, .success(controller.status))
            XCTAssertTrue(device.restarted)
            XCTAssertEqual(controller.writeProgress, 1)
            XCTAssertNil(controller.estimatedRemaining)
            XCTAssertFalse(controller.diagnosticReport().contains(dashboard.name))
            try XCTUnwrap(FirmwareAssetCatalog.item(named: name)).validate(device.received)
            print("BLE simulation passed \(name): \(device.received.count) bytes, \(device.packets) packets")
        }
    }

    func testTFTReplaysWindowAndPreservesShortLastPacket() async throws {
        let (dashboard, session) = try await authenticatedDashboard()
        let controller = dashboard.controller
        defer { controller.disconnect() }
        var chunks = [Data]()
        let bytes = Data((0...257).map { UInt8(truncatingIfNeeded: $0) }).dropFirst()
        respond(dashboard, session) { frame in
            switch frame[5] {
            case 7: return (0, Data([1, 2, 0]) + littleEndian(-1))
            case 8:
                chunks.append(frame)
                switch chunks.count {
                case 1, 3, 5: return nil
                case 2: return (5, littleEndian(-1))
                case 4: return (5, Data())
                case 6: return (0, littleEndian(1))
                default: return (0, littleEndian(2))
                }
            case 9: return (0, Data())
            default: return nil
            }
        }
        controller.writeFirmware(bytes, via: .tftBLE, connection: controller.connectionID)
        try await dashboard.wait("等待重传") { !controller.isBusy }
        XCTAssertEqual(controller.firmwareNotice, .success(controller.status))
        XCTAssertEqual(chunks.map { $0[6] }, [0, 1, 0, 1, 0, 1, 0])
        XCTAssertEqual(Array(chunks.prefix(2)), Array(chunks.dropFirst(2).prefix(2)))
        XCTAssertEqual(Data(chunks.suffix(3).flatMap { $0.dropFirst(7) }), bytes)
        XCTAssertEqual(chunks.last?[2], 1)
    }

    func testCRCFailureAndRepeatedNegativeAcknowledgmentsNeverRestart() async throws {
        for rejectCRC in [true, false] {
            let (dashboard, session) = try await authenticatedDashboard()
            let controller = dashboard.controller
            defer { controller.disconnect() }
            var commands = [UInt8]()
            respond(dashboard, session) { frame in
                commands.append(frame[5])
                if frame[5] == 9 { return (4, Data()) }
                if frame[5] == 8 && !rejectCRC { return (5, Data()) }
                return (0, Data())
            }
            controller.writeFirmware(Data([42]), via: .disBLE, connection: controller.connectionID)
            try await dashboard.wait("等待刷写失败") { !controller.isBusy }
            XCTAssertEqual(commands, rejectCRC ? [7, 8, 9] : [7, 8, 8, 8, 8])
            XCTAssertLessThan(controller.writeProgress, 1)
            XCTAssertEqual(controller.firmwareNotice, .failure(controller.status))
            XCTAssertTrue(controller.diagnosticReport(errorsOnly: true).contains(rejectCRC ? "CRC" : "WRITE"))
        }
    }

    func testRejectsStaleConnectionAndDisconnectStopsPendingTransfer() async throws {
        let (dashboard, _) = try await authenticatedDashboard()
        let controller = dashboard.controller
        let connection = controller.connectionID
        controller.writeFirmware(Data([1]), via: .tftBLE, connection: UUID())
        controller.writeFirmware(Data(), via: .disBLE, connection: connection)
        controller.writeFirmware(Data([42]), via: .tftWiFi, connection: connection)
        XCTAssertEqual(dashboard.writes.count, 2)
        XCTAssertFalse(controller.isBusy)
        controller.writeFirmware(Data([1]), via: .tftBLE, connection: connection)
        try await dashboard.waitForWrites(3)
        controller.disconnect()
        try await dashboard.wait("等待断开") { !controller.isBusy }
        XCTAssertEqual(dashboard.writes.count, 3)
        XCTAssertNotEqual(connection, controller.connectionID)
        XCTAssertTrue(controller.firmwareNotice?.message.contains("断开") == true)
        controller.writeFirmware(Data([42]), via: .disBLE, connection: controller.connectionID)
        XCTAssertFalse(controller.isBusy)
    }

    func testHotspotReadIsExclusiveAndDoesNotExposePrivateValues() async throws {
        let (dashboard, session) = try await authenticatedDashboard()
        let controller = dashboard.controller
        let fields: [UInt8: Data] = [0xE3: Data("测试AP".utf8), 0xEB: Data("abc12345".utf8), 0xEF: Data([1, 4, 168, 192])]
        respond(dashboard, session) { frame in
            XCTAssertEqual(frame[4], 0x23)
            XCTAssertEqual(frame[5], 1)
            return (frame[6], try XCTUnwrap(fields[frame[6]]))
        }
        controller.readTFTWifiInfo()
        controller.readTFTWifiInfo()
        controller.writeFirmware(Data([1]), via: .disBLE, connection: controller.connectionID)
        try await dashboard.wait("等待读取热点") { !controller.isBusy }
        XCTAssertEqual(dashboard.writes.count, 5)
        XCTAssertEqual(controller.wifiInfo?.ssid, "测试AP")
        XCTAssertEqual(controller.wifiInfo?.password, "abc12345")
        XCTAssertEqual(controller.wifiInfo?.host, "192.168.4.1")
        for secret in ["测试AP", "abc12345", "192.168.4.1", dashboard.name, dashboard.id.uuidString] {
            XCTAssertFalse(controller.diagnosticReport().contains(secret))
        }
        controller.disconnect()
        XCTAssertNil(controller.wifiInfo)
    }

    func testLogLimitFilterChronologyAndClear() throws {
        let dashboard = try PairingDashboard()
        let controller = dashboard.controller
        for i in 0...150 { controller.log(.write, "event \(i)", failed: i == 78) }
        XCTAssertEqual(controller.logs.count, 150)
        let lines = controller.diagnosticReport().components(separatedBy: "\n")
        XCTAssertTrue(lines[0].contains(RemoteUpdateInfo.currentVersion))
        XCTAssertTrue(lines[1].hasSuffix("event 1"))
        XCTAssertTrue(lines.last?.hasSuffix("event 150") == true)
        XCTAssertEqual(controller.diagnosticReport(errorsOnly: true).components(separatedBy: "\n"), [lines[0], lines[78]])
        controller.clearLogs()
        XCTAssertEqual(controller.diagnosticReport(), lines[0])
    }
}
