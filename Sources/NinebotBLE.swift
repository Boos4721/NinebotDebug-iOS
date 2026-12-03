import Foundation
import CoreBluetooth
import Combine
import Security
import CryptoKit

struct NearbyNinebot: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
    var model: String? { NinebotModelCatalog.displayName(name) }
}

@MainActor
final class NinebotBLEController: NSObject, ObservableObject {
    @Published private(set) var devices: [NearbyNinebot] = []
    @Published var status = "开启蓝牙并扫描附近仪表"
    @Published private(set) var logs: [String] = []
    @Published private(set) var identitySerial: String?
    @Published private(set) var authenticated = false
    @Published private(set) var isBusy = false
    @Published private(set) var isScanning = false
    @Published private(set) var extractionSupported = false

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var rxBuffer = Data()
    private var encryption: Encryption2?
    private var frameCounter: UInt16 = 2
    private var highestReceived: UInt16 = 0
    private var savedKeyAvailable = false
    private var currentDeviceName = ""
    private var scanUnfiltered = false
    private var authParameter = Data()
    private var serialBytes = Data()
    private var pending: ((Data) -> Bool, Bool, CheckedContinuation<Data, Error>)?
    private var writeQueue: [Data] = []
    private var writeTimeout: Task<Void, Never>?

    private let nordicService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private let nordicTX = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private let nordicRX = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    private let ninebotService = CBUUID(string: "6E400001-0000-0000-006E-696E65626F74")
    private let ninebotTX = CBUUID(string: "6E400002-0000-0000-006E-696E65626F74")
    private let ninebotRX = CBUUID(string: "6E400003-0000-0000-006E-696E65626F74")

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func scan(unfiltered: Bool = false) {
        guard central.state == .poweredOn else { status = "请先打开 iPhone 蓝牙"; return }
        devices.removeAll(); isScanning = true; scanUnfiltered = unfiltered
        status = unfiltered ? "正在扫描全部 BLE 广播…" : "正在扫描 Ninebot 仪表…"
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        Task { try? await Task.sleep(nanoseconds: 12_000_000_000); if isScanning { central.stopScan(); isScanning = false; status = devices.isEmpty ? "未发现 BLE 设备" : "扫描完成，请选择设备" } }
    }

    func stopScan() { central.stopScan(); isScanning = false }

    func connect(_ device: NearbyNinebot) {
        stopScan(); resetSession()
        peripheral = device.peripheral; peripheral?.delegate = self; currentDeviceName = device.name
        status = "正在连接 \(device.name)…"
        central.connect(device.peripheral)
    }

    func disconnect() {
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        resetSession(); status = "已断开"
    }

    func loginWithSavedKey() {
        guard savedKeyAvailable, let key = PairingKeyStore.load(for: peripheral?.identifier.uuidString ?? "") else { status = "没有保存的配对密钥，请先配对"; return }
        Task {
            do {
                try establishSession(password: key)
                let response = try await sendEncrypted(Data([0x5A,0xA5,0x0E,0x3E,0x04,0x5D,0x00]) + serialBytes, timeout: 6)
                guard response.count >= 7, response[6] == 1 else { throw NinebotError.authenticationFailed }
                authenticated = true; status = "车辆认证成功"
            } catch { status = "认证失败：\(error.localizedDescription)" }
        }
    }

    func pairTemporarily() {
        guard identitySerial != nil, authParameter.count == 16 else { status = "先连接并读取仪表身份"; return }
        guard let serial = identitySerial, serialBytes.count == 14 else { return }
        status = "正在准备临时配对…"
        Task {
            var secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            do {
                guard var session = encryption else { throw NinebotError.invalidFrame }
                try session.establish(password: Data(secret.prefix(16)), auth: authParameter); encryption = session
                let authFrame = Data([0x5A,0xA5,14,0x3E,0x04,0x5D,0x00]) + serialBytes
                for _ in 0..<3 { try await sendNoWait(authFrame); try await Task.sleep(nanoseconds: 510_000_000) }
                guard var cipher = encryption else { throw NinebotError.invalidFrame }
                try cipher.establishPairing(deviceName: currentDeviceName, auth: authParameter); encryption = cipher
                frameCounter = 2; highestReceived = 0
                status = "请在 60 秒内按仪表按键确认配对…"
                let pairRequest = Data([0x5A,0xA5,32,0x3E,0x04,0x5C,0x00]) + secret
                let reply = try await sendEncrypted(pairRequest, timeout: 60)
                guard reply.count >= 7, reply[6] == 1 else { throw NinebotError.authenticationFailed }
                try establishSession(password: Data(secret.prefix(16)))
                let authenticatedReply = try await sendEncrypted(authFrame, timeout: 8)
                guard authenticatedReply.count >= 7, authenticatedReply[6] == 1 else { throw NinebotError.authenticationFailed }
                try PairingKeyStore.save(Data(secret.prefix(16)), for: peripheral?.identifier.uuidString ?? "")
                authenticated = true; savedKeyAvailable = true; status = "临时配对和认证成功，密钥已安全保存"
            } catch { status = "配对失败：\(error.localizedDescription)" }
            secret.resetBytes(in: 0..<secret.count)
        }
    }

    func setHandleRGB(_ color: Data) {
        guard authenticated else { status = "请先认证"; return }
        guard color.count == 4 else { status = "RGB 数据应为 4 字节 RGBA/RGBW"; return }
        Task {
            do {
                let first = Data([0x5A,0xA5,4,0x3E,0x01,0x03,0x8E]) + color
                let second = Data([0x5A,0xA5,4,0x3E,0x01,0x03,0x9D]) + color
                try await sendNoWait(first); try await Task.sleep(for: .milliseconds(120)); try await sendNoWait(second)
                status = "RGB 指令已发送"
            } catch { status = "RGB 写入失败：\(error.localizedDescription)" }
        }
    }

    func writeTFTFirmware(_ data: Data, progress: @escaping (Double) -> Void) {
        writeFirmware(data, board: 0x23, isTFT: true, progress: progress)
    }

    func writeDISFirmware(_ data: Data, progress: @escaping (Double) -> Void) {
        writeFirmware(data, board: 0x01, isTFT: false, progress: progress)
    }

    private func writeFirmware(_ data: Data, board: UInt8, isTFT: Bool, progress: @escaping (Double) -> Void) {
        guard authenticated else { status = "请先认证"; return }
        guard !data.isEmpty else { status = "固件文件为空"; return }
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                status = "\(isTFT ? "TFT" : "DIS") IAP BEGIN…"
                var begin = le32(UInt32(data.count))
                if isTFT { begin.append(contentsOf: Insecure.MD5.hash(data: data)) }
                let beginReply = try await sendIAP(command: 7, board: board, index: 0, data: begin, timeout: 10)
                guard beginReply.count >= 7, beginReply[6] == 0 else { throw NinebotError.firmware("IAP BEGIN 被拒绝") }
                let beginData = beginReply.count > 7 ? Data(beginReply.dropFirst(7)) : Data()
                let newProtocol = isTFT && beginData.count >= 3
                let responsePacketCount = newProtocol ? Int(beginData[1]) | (Int(beginData[2]) << 8) : 0
                let resumeIndex: Int
                if newProtocol, beginData.count >= 7, beginData[6] & 0x80 == 0 {
                    resumeIndex = Int(beginData[3]) | Int(beginData[4]) << 8 | Int(beginData[5]) << 16 | Int(beginData[6]) << 24
                } else { resumeIndex = -1 }
                let total = (data.count + 127) / 128
                var packet = resumeIndex > 0 ? resumeIndex + 1 : 0
                var retryCount = 0
                while packet < total {
                    let start = packet * 128, end = min(start + 128, data.count)
                    var chunk = Data(data[start..<end])
                    if !isTFT && chunk.count < 128 { chunk.append(Data(repeating: 0, count: 128 - chunk.count)) }
                    let needResponse = !newProtocol || responsePacketCount == 0 || (packet + 1) % responsePacketCount == 0 || packet == total - 1
                    let index = newProtocol && responsePacketCount > 0 ? packet % responsePacketCount : packet & 0xFF
                    var acknowledgedIndex = packet
                    if needResponse {
                        let reply = try await sendIAP(command: 8, board: board, index: UInt8(index), data: chunk, timeout: 8)
                        let ack = reply.count > 6 ? reply[6] : 0
                        let replyData = reply.count > 7 ? Data(reply.dropFirst(7)) : Data()
                        if replyData.count >= 4 { acknowledgedIndex = Int(replyData[0]) | Int(replyData[1]) << 8 | Int(replyData[2]) << 16 | Int(replyData[3]) << 24 }
                        if ack == 5 && retryCount < 3 { retryCount += 1; packet = acknowledgedIndex >= 0 && acknowledgedIndex < total ? acknowledgedIndex + 1 : packet + 1; continue }
                        if ack != 0 { throw NinebotError.firmware("IAP WRITE 错误 \(ack)，包 \(packet)") }
                    } else {
                        try await sendNoWait(iapFrame(command: 8, board: board, index: UInt8(index), data: chunk))
                    }
                    retryCount = 0
                    progress(Double(packet + 1) / Double(total))
                    packet += 1
                    if packet < total && isTFT { try await Task.sleep(nanoseconds: 10_000_000) }
                }
                let crc = ~data.reduce(UInt32(0)) { $0 &+ UInt32($1) }
                let crcReply = try await sendIAP(command: 9, board: board, index: 0, data: le32(crc), timeout: 10)
                guard crcReply.count >= 7, crcReply[6] == 0 else { throw NinebotError.firmware("IAP CRC 校验失败") }
                try await sendNoWait(Data([0x5A,0xA5,0,0x3E,board,10,0]))
                status = "\(isTFT ? "TFT" : "DIS") 刷写完成，仪表正在重启"
            } catch { status = "\(isTFT ? "TFT" : "DIS") 刷写失败：\(error.localizedDescription)" }
        }
    }

    func extractTFTFirmware() {
        // The Android source and published protocol describe IAP transfer in the
        // host-to-board direction only. Do not probe undocumented flash commands.
        extractionSupported = false
        status = NinebotError.unsupportedReadProtocol.localizedDescription
    }

    private func establishSession(password: Data) throws {
        guard var cipher = encryption else { throw NinebotError.invalidFrame }
        try cipher.establish(password: password, auth: authParameter); encryption = cipher
        frameCounter = 2; highestReceived = 0
    }

    private func sendIAP(command: UInt8, board: UInt8, index: UInt8, data: Data, timeout: Double) async throws -> Data {
        let frame = iapFrame(command: command, board: board, index: index, data: data)
        return try await sendEncrypted(frame, timeout: timeout)
    }
    private func iapFrame(command: UInt8, board: UInt8, index: UInt8, data: Data) -> Data {
        Data([0x5A,0xA5,UInt8(data.count),0x3E,board,command,index]) + data
    }
    private func sendEncrypted(_ frame: Data, timeout: Double) async throws -> Data {
        guard var cipher = encryption else { throw NinebotError.notAuthenticated }
        let ctr = frameCounter; frameCounter &+= 1
        let wire = try cipher.encryptFrame(counter: ctr, frame: frame); encryption = cipher
        return try await withCheckedThrowingContinuation { continuation in
            guard pending == nil else { continuation.resume(throwing: NinebotError.bluetooth("另一条请求正在等待响应")); return }
            let isIAP = (7...11).contains(frame[5])
            pending = ({ $0.count >= 7 && $0[3] == frame[4] && (isIAP ? (7...11).contains($0[5]) : $0[5] == frame[5]) }, false, continuation)
            enqueue(wire)
            writeTimeout?.cancel()
            writeTimeout = Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); if pending != nil { failPending(NinebotError.bluetooth("仪表响应超时")) } }
        }
    }
    private func sendNoWait(_ frame: Data) async throws {
        guard var cipher = encryption else { throw NinebotError.notAuthenticated }
        let ctr = frameCounter; frameCounter &+= 1
        let wire = try cipher.encryptFrame(counter: ctr, frame: frame); encryption = cipher
        enqueue(wire)
    }
    private func enqueue(_ data: Data) {
        guard let peripheral, let tx else { status = "BLE 写入通道未就绪"; return }
        writeQueue.append(data); pumpWrites()
    }
    private func pumpWrites() {
        guard let peripheral, let tx else { return }
        guard let next = writeQueue.first else { return }
        if tx.properties.contains(.writeWithoutResponse) {
            guard peripheral.canSendWriteWithoutResponse else { return }
            writeQueue.removeFirst()
            peripheral.writeValue(next, for: tx, type: .withoutResponse)
            if !writeQueue.isEmpty { Task { try? await Task.sleep(nanoseconds: 10_000_000); pumpWrites() } }
        } else {
            peripheral.writeValue(next, for: tx, type: .withResponse)
        }
    }
    private func nextWrite() {
        if !writeQueue.isEmpty { writeQueue.removeFirst() }
        pumpWrites()
    }
    private func handle(_ chunk: Data) {
        rxBuffer.append(chunk)
        while rxBuffer.count >= 3 {
            guard let start = rxBuffer.range(of: Data([0x5A,0xA5]))?.lowerBound else { rxBuffer.removeAll(); return }
            if start > rxBuffer.startIndex { rxBuffer.removeSubrange(..<start) }
            guard rxBuffer.count >= 3 else { return }
            let length = Int(rxBuffer[2]) + 13
            guard rxBuffer.count >= length else { return }
            let wire = Data(rxBuffer.prefix(length)); rxBuffer.removeFirst(length)
            guard let pending else { continue }
            do {
                let plain: Data
                if pending.1 { plain = try encryption?.decryptInitial(wire) ?? Data() }
                else {
                    guard let decoded = try encryption?.decryptFrame(wire), decoded.valid else { throw NinebotError.authenticationFailed }
                    if decoded.counter <= highestReceived { continue }
                    highestReceived = decoded.counter; frameCounter = max(frameCounter, decoded.counter &+ 1); plain = decoded.plain
                }
                if plain.count >= 7, Int(plain[2]) + 7 == plain.count, pending.0(plain) {
                    writeTimeout?.cancel(); self.pending = nil; pending.2.resume(returning: plain)
                    if plain.count >= 37, plain[3] == 0x04, plain[5] == 0x5B { parseIdentity(plain) }
                }
            } catch { failPending(error) }
        }
    }
    private func parseIdentity(_ frame: Data) {
        guard frame.count >= 37 else { return }
        savedKeyAvailable = frame[6] != 0; authParameter = Data(frame[7..<23]); serialBytes = Data(frame[23..<37])
        let serial = String(data: serialBytes, encoding: .ascii)?.trimmingCharacters(in: .controlCharacters).uppercased() ?? ""
        identitySerial = serial
        PairingKeyStore.storeAvailability(savedKeyAvailable, for: peripheral?.identifier.uuidString ?? "")
        status = "已识别：\(NinebotModelCatalog.displayName(serial) ?? "未知型号") · \(serial)"
        logs.insert("Encryption2 身份读取成功；已保存密钥：\(savedKeyAvailable)", at: 0)
    }
    private func failPending(_ error: Error) {
        guard let p = pending else { return }; pending = nil; writeTimeout?.cancel(); p.2.resume(throwing: error)
    }
    private func resetSession() {
        authenticated = false; identitySerial = nil; encryption = nil; authParameter = Data(); serialBytes = Data(); rxBuffer = Data(); tx = nil; rx = nil; writeQueue = []; pending = nil
    }
    private func log(_ text: String) { logs.insert(text, at: 0); if logs.count > 150 { logs.removeLast() } }
    private func le32(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0*8)) }) }
}

extension NinebotBLEController: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state { case .poweredOn: status = "蓝牙已就绪"; case .poweredOff: status = "请打开蓝牙"; case .unauthorized: status = "请在设置中允许蓝牙访问"; default: status = "蓝牙状态：\(central.state.rawValue)" }
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "未命名设备"
        guard !name.hasPrefix("NBNavi") else { return }
        if !scanUnfiltered {
            let known = NinebotModelCatalog.displayName(name) != nil
            let genericSerial = name.range(of: "^0W[A-Z0-9]{12}$", options: .regularExpression) != nil
            guard known || genericSerial else { return }
        }
        if let index = devices.firstIndex(where: { $0.id == peripheral.identifier }) { devices[index].rssi = RSSI.intValue }
        else { devices.append(NearbyNinebot(id: peripheral.identifier, peripheral: peripheral, name: name, rssi: RSSI.intValue)) }
        devices.sort { $0.rssi > $1.rssi }
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "已连接，正在发现 Ninebot 服务…"
        do { encryption = try Encryption2(deviceName: currentDeviceName.isEmpty ? (peripheral.name ?? peripheral.identifier.uuidString) : currentDeviceName) }
        catch { status = "Encryption2 初始化失败：\(error.localizedDescription)"; return }
        peripheral.discoverServices([nordicService, ninebotService])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) { status = "连接失败：\(error?.localizedDescription ?? "未知错误")" }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) { resetSession(); status = "仪表已断开" }
}

extension NinebotBLEController: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { status = "服务发现失败"; return }
        guard let service = services.first(where: { $0.uuid == nordicService }) ?? services.first(where: { $0.uuid == ninebotService }) else { status = "没有找到 Ninebot BLE 服务"; log("GATT services: \(services.map(\.uuid.uuidString))"); return }
        peripheral.discoverCharacteristics(nil, for: service)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let txId = service.uuid == nordicService ? nordicTX : ninebotTX; let rxId = service.uuid == nordicService ? nordicRX : ninebotRX
        tx = service.characteristics?.first(where: { $0.uuid == txId }); rx = service.characteristics?.first(where: { $0.uuid == rxId })
        guard let rx else { status = "Ninebot 通知特征缺失"; return }
        peripheral.setNotifyValue(true, for: rx)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil else { status = "开启 BLE 通知失败"; return }
        status = "读取仪表身份…"
        let request = Data([0x5A,0xA5,0,0x3E,0x04,0x5B,0x00])
        do {
            let wire = try encryption?.encryptInitial(request) ?? Data()
            Task { do { _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                self.pending = ({ $0.count >= 37 && $0[3] == 0x04 && $0[5] == 0x5B }, true, continuation)
                self.enqueue(wire)
                self.writeTimeout = Task { try? await Task.sleep(nanoseconds: 6_000_000_000); if self.pending != nil { self.failPending(NinebotError.bluetooth("读取身份超时")) } }
            } } catch { self.status = "读取身份失败：\(error.localizedDescription)" } }
        } catch { status = "Encryption2 初始握手失败：\(error.localizedDescription)" }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) { if let data = characteristic.value { handle(data) } }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) { if let error { log("BLE write: \(error.localizedDescription)") }; nextWrite() }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { pumpWrites() }
}

enum PairingKeyStore {
    private static let service = "NinebotDebug.PairingKey"
    static func save(_ key: Data, for id: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id]
        SecItemDelete(query as CFDictionary)
        var item = query; item[kSecValueData as String] = key; item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw NinebotError.bluetooth("无法安全保存配对密钥") }
    }
    static func load(for id: String) -> Data? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?; guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }; return result as? Data
    }
    static func storeAvailability(_ available: Bool, for id: String) { UserDefaults.standard.set(available, forKey: service + id) }
}
