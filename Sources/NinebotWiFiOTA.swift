import Foundation
import Network
import CryptoKit

enum NinebotWiFiOTA {
    private static let port: NWEndpoint.Port = 16_868
    private static let packetSize = 128
    private static let defaultWindow = 128

    static func write(
        wifi: TFTWifiInfo,
        firmware: Data,
        onStatus: @escaping @MainActor @Sendable (String) -> Void,
        onProgress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        guard !wifi.ssid.isEmpty, !firmware.isEmpty, firmware.count <= Int(UInt32.max) else {
            throw NinebotError.firmware("TFT Wi-Fi 名称或固件大小无效")
        }

        await onStatus("请先在 iPhone「设置 > Wi-Fi」加入热点 \(wifi.ssid)，返回后开始 TFT OTA")
        try await Task.sleep(for: .milliseconds(250))
        let connection = NWConnection(to: .hostPort(host: NWEndpoint.Host(wifi.host), port: port), using: .tcp)
        try await connect(connection)
        defer { connection.cancel() }

        let md5 = Data(Insecure.MD5.hash(data: firmware))
        var beginPayload = littleEndian(UInt32(firmware.count))
        beginPayload.append(md5)
        await onStatus("发送 TFT Wi-Fi IAP BEGIN · \(firmware.count.formatted()) bytes")
        try await send(frame(command: 7, index: 0, payload: beginPayload), through: connection)
        let beginReply = try await receiveResponse(from: connection, timeout: .seconds(8))
        try requireSuccess(beginReply, stage: "BEGIN")
        let beginData = responsePayload(beginReply)
        let advertisedWindow = beginData.count >= 3 ? Int(readU16(beginData, 1)) : defaultWindow
        let window = (1...255).contains(advertisedWindow) ? advertisedWindow : defaultWindow
        let resume = beginData.count >= 7 ? Int(Int32(bitPattern: readU32(beginData, 3))) : -1
        let packetCount = (firmware.count + packetSize - 1) / packetSize
        var packetIndex = resume >= 0 ? resume + 1 : 0
        guard (0...packetCount).contains(packetIndex) else {
            throw NinebotError.firmware("TFT Wi-Fi 断点索引无效：\(resume) / \(packetCount)")
        }
        await onStatus("TFT Wi-Fi OTA 已连接 · window \(window) · \(packetCount) 包")

        var retries = 0
        while packetIndex < packetCount {
            try Task.checkCancellation()
            let windowEnd = min(packetCount - 1, ((packetIndex / window) + 1) * window - 1)
            var batch = Data()
            for packet in packetIndex...windowEnd {
                let start = packet * packetSize
                let end = min(start + packetSize, firmware.count)
                batch.append(frame(command: 8, index: UInt8(packet % window), payload: Data(firmware[start..<end])))
            }
            try await send(batch, through: connection)
            let reply = try await receiveResponse(from: connection, timeout: .seconds(10))
            let ack = reply[6]
            let payload = responsePayload(reply)
            let acknowledged = payload.count >= 4 ? Int(Int32(bitPattern: readU32(payload, 0))) : windowEnd
            if ack == 5, retries < 5 {
                retries += 1
                if acknowledged >= -1 && acknowledged < packetCount { packetIndex = acknowledged + 1 }
                await onStatus("TFT Wi-Fi 请求重传 \(retries)/5 · 从包 \(packetIndex) 继续")
                continue
            }
            guard ack == 0 else { throw NinebotError.firmware("TFT Wi-Fi IAP WRITE 错误 \(ack)，包 \(windowEnd)") }
            retries = 0
            packetIndex = windowEnd + 1
            await onProgress(Double(packetIndex) / Double(packetCount))
        }

        await onStatus("传输完成，正在校验 TFT 固件…")
        let crc = ~firmware.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        try await send(frame(command: 9, index: 0, payload: littleEndian(crc)), through: connection)
        try requireSuccess(try await receiveResponse(from: connection, timeout: .seconds(20)), stage: "CRC")
        await onStatus("固件校验通过，正在重启 TFT…")
        try await send(frame(command: 10, index: 0, payload: Data()), through: connection)
        try await Task.sleep(for: .milliseconds(600))
        await onProgress(1)
    }

    private static func connect(_ connection: NWConnection) async throws {
        let gate = ContinuationGate<Void>()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            gate.install(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: gate.finish(.success(()))
                case .failed(let error): gate.finish(.failure(error))
                case .cancelled: gate.finish(.failure(NinebotError.bluetooth("TFT Wi-Fi TCP 连接已取消")))
                default: break
                }
            }
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) {
                if gate.finish(.failure(NinebotError.bluetooth("连接 TFT Wi-Fi TCP 超时"))) {
                    connection.cancel()
                }
            }
        }
    }

    private static func send(_ data: Data, through connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func receive(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if complete { continuation.resume(throwing: NinebotError.bluetooth("TFT Wi-Fi TCP 已关闭")) }
                else { continuation.resume(returning: Data()) }
            }
        }
    }

    private static func receiveResponse(from connection: NWConnection, timeout: Duration) async throws -> Data {
        let gate = ContinuationGate<Data>()
        return try await withCheckedThrowingContinuation { continuation in
            gate.install(continuation)
            Task {
                do { gate.finish(.success(try await readResponse(from: connection))) }
                catch { gate.finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if gate.finish(.failure(NinebotError.bluetooth("等待 TFT Wi-Fi OTA 回执超时"))) {
                    connection.cancel()
                }
            }
        }
    }

    private static func readResponse(from connection: NWConnection) async throws -> Data {
        var buffer = Data()
        while true {
            if let start = buffer.range(of: Data([0x5A, 0xA5]))?.lowerBound, start > buffer.startIndex {
                buffer.removeSubrange(..<start)
            } else if buffer.count > 65_536 {
                buffer = Data(buffer.suffix(1))
            }
            if buffer.count >= 3 {
                let length = Int(buffer[2]) + 9
                if buffer.count >= length {
                    let packet = Data(buffer.prefix(length))
                    buffer.removeFirst(length)
                    guard checksumIsValid(packet) else { throw NinebotError.checksumMismatch }
                    if packet[3] == 0x23 && packet[5] == 0x0B { return packet }
                    continue
                }
            }
            buffer.append(try await receive(connection))
        }
    }

    private static func requireSuccess(_ reply: Data, stage: String) throws {
        guard reply.count >= 7, reply[6] == 0 else {
            throw NinebotError.firmware("TFT Wi-Fi \(stage) 失败，状态 \(reply.count > 6 ? String(reply[6]) : "无回执")")
        }
    }

    private static func responsePayload(_ frame: Data) -> Data {
        guard frame.count >= 7, Int(frame[2]) <= frame.count - 9 else { return Data() }
        return Data(frame[7..<(7 + Int(frame[2]))])
    }

    private static func frame(command: UInt8, index: UInt8, payload: Data) -> Data {
        var result = Data([0x5A, 0xA5, UInt8(payload.count), 0x3E, 0x23, command, index])
        result.append(payload)
        var sum: UInt16 = 0
        for byte in result.dropFirst(2) { sum &+= UInt16(byte) }
        let checksum = ~sum
        result.append(UInt8(truncatingIfNeeded: checksum))
        result.append(UInt8(truncatingIfNeeded: checksum >> 8))
        return result
    }

    private static func checksumIsValid(_ frame: Data) -> Bool {
        guard frame.count >= 9, Int(frame[2]) + 9 == frame.count, frame[0] == 0x5A, frame[1] == 0xA5 else { return false }
        var sum: UInt16 = 0
        for byte in frame.dropFirst(2).dropLast(2) { sum &+= UInt16(byte) }
        return ~sum == UInt16(frame[frame.count - 2]) | (UInt16(frame[frame.count - 1]) << 8)
    }

    private static func littleEndian(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    private static func readU16(_ data: Data, _ offset: Int) -> UInt16 { UInt16(data[offset]) | UInt16(data[offset + 1]) << 8 }
    private static func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }
}

private final class ContinuationGate<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    @discardableResult
    func finish(_ result: Result<Value, Error>) -> Bool {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return false }
        continuation.resume(with: result)
        return true
    }
}
