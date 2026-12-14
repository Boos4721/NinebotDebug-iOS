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

        let connection = try await open(wifi, onStatus: onStatus)
        defer { connection.cancel() }
        let reader = ResponseReader(connection: connection)
        try await transfer(firmware: firmware, send: { try await send($0, through: connection) },
                           receive: { try await reader.response(timeout: $0) }, onStatus: onStatus, onProgress: onProgress)
    }

    // Retry only the connection, never replay a firmware operation after BEGIN.
    private static func open(_ wifi: TFTWifiInfo, onStatus: @MainActor @Sendable (String) -> Void) async throws -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterfaceType = .wifi
        for attempt in 1...3 {
            try Task.checkCancellation()
            await onStatus("正在连接仪表 Wi-Fi · \(attempt)/3")
            let connection = NWConnection(host: NWEndpoint.Host(wifi.host), port: port, using: parameters)
            do {
                try await connect(connection)
                return connection
            } catch {
                let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                connection.cancel()
                if denied {
                    throw NinebotError.firmware("请在「设置 → 隐私与安全性 → 本地网络」允许 NinebotDebug 访问仪表")
                }
                if attempt == 3 {
                    throw NinebotError.firmware("连接仪表失败，请检查仪表热点和本地网络权限（错误码 \((error as NSError).code)）")
                }
                try await Task.sleep(for: .milliseconds(450))
            }
        }
        throw NinebotError.firmware("无法连接仪表热点")
    }

    static func transfer(firmware: Data, send: (Data) async throws -> Void, receive: (Duration) async throws -> Data,
                         onStatus: @MainActor @Sendable (String) -> Void, onProgress: @MainActor @Sendable (Double) -> Void) async throws {
        guard !firmware.isEmpty, firmware.count <= Int(UInt32.max) else { throw NinebotError.invalidLength }
        try Task.checkCancellation()

        let md5 = Data(Insecure.MD5.hash(data: firmware))
        var beginPayload = littleEndian(UInt32(firmware.count))
        beginPayload.append(md5)
        await onStatus("发送 TFT Wi-Fi IAP BEGIN · \(firmware.count.formatted()) bytes")
        try await send(frame(command: 7, index: 0, payload: beginPayload))
        let beginReply = try await receive(.seconds(8))
        try requireSuccess(beginReply, stage: "BEGIN")
        let beginData = responsePayload(beginReply)
        let advertisedWindow = beginData.count >= 3 ? Int(readU16(beginData, 1)) : defaultWindow
        let window = (1...255).contains(advertisedWindow) ? advertisedWindow : defaultWindow
        let resume = beginData.count >= 7 ? Int(Int32(bitPattern: readU32(beginData, 3))) : -1
        let packetCount = (firmware.count + packetSize - 1) / packetSize
        var packetIndex = resume >= 0 ? resume + 1 : 0
        guard resume >= -1, (0...packetCount).contains(packetIndex) else {
            throw NinebotError.firmware("TFT Wi-Fi 断点索引无效：\(resume) / \(packetCount)")
        }
        await onStatus("Wi-Fi 正在传输 · 每 \(window) 包确认 · 共 \(packetCount) 包")

        var retries = 0
        var confirmed = packetIndex
        while packetIndex < packetCount {
            try Task.checkCancellation()
            let windowEnd = min(packetCount - 1, ((packetIndex / window) + 1) * window - 1)
            var batch = Data()
            for packet in packetIndex...windowEnd {
                let start = firmware.startIndex + packet * packetSize
                let end = min(start + packetSize, firmware.endIndex)
                batch.append(frame(command: 8, index: UInt8(packet % window), payload: Data(firmware[start..<end])))
                // Match the dashboard's small receive buffer without changing its ACK window.
                if (packet - packetIndex + 1).isMultiple(of: 4) || packet == windowEnd {
                    try Task.checkCancellation()
                    try await send(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
            let reply = try await receive(.seconds(10))
            guard reply.count >= 9 else { throw NinebotError.invalidFrame }
            let ack = reply[6]
            let payload = responsePayload(reply)
            if ack == 5, retries < 5 {
                retries += 1
                if payload.count >= 4 {
                    let acknowledged = Int(Int32(bitPattern: readU32(payload, 0)))
                    guard acknowledged >= -1 && acknowledged < windowEnd else {
                        throw NinebotError.firmware("Wi-Fi 重传回执超出已发送范围")
                    }
                    packetIndex = acknowledged + 1
                }
                await onStatus("TFT Wi-Fi 请求重传 \(retries)/5 · 从包 \(packetIndex) 继续")
                continue
            }
            guard ack == 0 else { throw NinebotError.firmware("TFT Wi-Fi IAP WRITE 错误 \(ack)，包 \(windowEnd)") }
            packetIndex = windowEnd + 1
            if packetIndex > confirmed {
                confirmed = packetIndex
                retries = 0
                await onProgress(min(0.99, Double(packetIndex) / Double(packetCount)))
            }
        }

        try Task.checkCancellation()
        await onStatus("传输完成，正在校验 TFT 固件…")
        let crc = ~firmware.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        try await send(frame(command: 9, index: 0, payload: littleEndian(crc)))
        try requireSuccess(try await receive(.seconds(20)), stage: "CRC")
        try Task.checkCancellation()
        await onStatus("固件校验通过，正在重启 TFT…")
        try await send(frame(command: 10, index: 0, payload: Data()))
        await onProgress(1)
    }

    private static func connect(_ connection: NWConnection) async throws {
        let gate = ContinuationGate<Void>()
        defer { connection.stateUpdateHandler = nil }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            gate.install(continuation)
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .ready: gate.finish(.success(()))
                case .waiting(let error) where connection?.currentPath?.unsatisfiedReason == .localNetworkDenied:
                    gate.finish(.failure(error))
                case .failed(let error): gate.finish(.failure(error))
                case .cancelled: gate.finish(.failure(NinebotError.bluetooth("TFT Wi-Fi TCP 连接已取消")))
                default: break
                }
            }
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                gate.finish(.failure(NinebotError.firmware("连接仪表超时")))
            }
        }
    }

    private static func send(_ data: Data, through connection: NWConnection) async throws {
        let gate = ContinuationGate<Void>()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            gate.install(continuation)
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                if gate.finish(.failure(NinebotError.firmware("TFT Wi-Fi 发送超时"))) { connection.cancel() }
            }
            connection.send(content: data, completion: .contentProcessed { error in
                timeout.cancel()
                if let error { gate.finish(.failure(error)) } else { gate.finish(.success(())) }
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

    private actor ResponseReader {
        let connection: NWConnection
        private var decoder = ResponseDecoder()

        init(connection: NWConnection) { self.connection = connection }

        func response(timeout: Duration) async throws -> Data {
            let gate = ContinuationGate<Data>()
            return try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                let timer = Task { [connection] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    if gate.finish(.failure(NinebotError.firmware("等待 TFT Wi-Fi OTA 回执超时"))) { connection.cancel() }
                }
                Task {
                    defer { timer.cancel() }
                    do {
                        while true {
                            if let reply = try decoder.next() { gate.finish(.success(reply)); return }
                            decoder.append(try await NinebotWiFiOTA.receive(connection))
                        }
                    } catch { gate.finish(.failure(error)) }
                }
            }
        }
    }

    // TCP boundaries do not correspond to IAP frames. Keep the tail across reads.
    struct ResponseDecoder {
        private var buffer = Data()
        mutating func append(_ data: Data) { buffer.append(data) }

        mutating func next() throws -> Data? {
            while buffer.count >= 2 {
                guard let start = buffer.range(of: Data([0x5A, 0xA5]))?.lowerBound else {
                    buffer = buffer.last == 0x5A ? Data([0x5A]) : Data()
                    return nil
                }
                buffer.removeFirst(start - buffer.startIndex)
                guard buffer.count >= 3 else { return nil }
                let length = Int(buffer[buffer.startIndex + 2]) + 9
                guard buffer.count >= length else { return nil }
                let packet = Data(buffer.prefix(length))
                buffer.removeFirst(length)
                if buffer.isEmpty { buffer = Data() }
                guard checksumIsValid(packet) else { throw NinebotError.firmware("Wi-Fi 回执校验失败") }
                if packet[3] == 0x23, packet[4] == 0x3E, packet[5] == 0x0B { return packet }
            }
            return nil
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
