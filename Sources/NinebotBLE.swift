import Foundation
import CoreBluetooth
import Combine
import Security
import CryptoKit

struct DiagnosticEntry: Identifiable {
    enum Area: String { case ble = "蓝牙", wifi = "Wi-Fi", write = "刷写", emulator = "QEMU", download = "下载" }
    let id = UUID()
    let date = Date()
    let area: Area
    let message: String
    let failed: Bool
    var line: String {
        let time = date.formatted(date: .omitted, time: .standard)
        return "\(time) [\(area.rawValue)] \(failed ? "失败 · " : "")\(message)"
    }
}

enum FirmwareRoute: String {
    case tftWiFi = "TFT Wi-Fi", tftBLE = "TFT 蓝牙", disBLE = "DIS 蓝牙"
}

enum TransferNotice: Equatable {
    case success(String), cancelled(String), failure(String)

    var message: String {
        switch self {
        case .success(let text), .cancelled(let text), .failure(let text): return text
        }
    }
}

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
    @Published private(set) var logs: [DiagnosticEntry] = []
    @Published private(set) var identitySerial: String?
    @Published private(set) var authenticated = false
    @Published private(set) var isHandshaking = false
    @Published private(set) var writingRoute: FirmwareRoute?
    @Published private(set) var writeProgress = 0.0
    @Published var firmwareNotice: TransferNotice?
    @Published private var wifiReadTask: Task<Void, Never>?
    var isReadingWiFi: Bool { wifiReadTask != nil }
    var isWritingFirmware: Bool { writingRoute != nil }
    @Published private(set) var bfgSnapshot: BFGSnapshot?
    @Published private var bfgTask: Task<Void, Never>?
    var isReadingBFG: Bool { bfgTask != nil }
    var isBusy: Bool { isWritingFirmware || isReadingBFG || isReadingWiFi }
    @Published private(set) var isScanning = false
    @Published private(set) var extractionSupported = false
    @Published private(set) var powerSample: PowerDiagnosticSample?
    @Published private(set) var powerPeakSample: PowerPeakSnapshot?
    @Published private(set) var throttleSettings: ThrottleSettings?
    @Published private(set) var throttleInputs: ThrottleInputs?
    @Published private(set) var lightingStates = [LightingProtocol.State.defaults(0), .defaults(1)]
    @Published private(set) var pBreathColor: RGBColorValue?
    @Published private(set) var displayCapEnabled: Bool?
    @Published private(set) var mz3SpeedUnlocked: Bool?
    @Published private(set) var wifiInfo: TFTWifiInfo?
    @Published private(set) var estimatedRemaining: TimeInterval?

    private lazy var central = CBCentralManager(delegate: self, queue: .main)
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
    private var sessionDeviceID: UUID?
    private var writeFrame: ((Data) throws -> Void)?
    private var handshakeTask: Task<Void, Never>?
    private var pending: PendingResponse?
    private var writeQueue: [Data] = []
    private var writingWithResponse = false
    private var drain: CheckedContinuation<Void, Error>?
    private var firmwareTask: Task<Void, Never>?
    private(set) var connectionID = UUID()
    private var writeTimeout: Task<Void, Never>?
    private var firmwareStartedAt: Date?
    private let loadPairingKey: (String) -> Data?
    private let savePairingKey: (Data, String) throws -> Void
    private let tftPacketInterval: Duration

    private struct PendingResponse {
        let matches: (Data) -> Bool
        let initial: Bool
        let ignoresInvalidMAC: Bool
        let continuation: CheckedContinuation<Data, Error>
    }

    private let nordicService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private let nordicTX = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private let nordicRX = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    private let ninebotService = CBUUID(string: "6E400001-0000-0000-006E-696E65626F74")
    private let ninebotTX = CBUUID(string: "6E400002-0000-0000-006E-696E65626F74")
    private let ninebotRX = CBUUID(string: "6E400003-0000-0000-006E-696E65626F74")

    override convenience init() {
        self.init(loadPairingKey: PairingKeyStore.load, savePairingKey: PairingKeyStore.save)
        _ = central
    }

    init(loadPairingKey: @escaping (String) -> Data?, tftPacketInterval: Duration = .milliseconds(10),
         savePairingKey: @escaping (Data, String) throws -> Void) {
        self.loadPairingKey = loadPairingKey
        self.tftPacketInterval = tftPacketInterval
        self.savePairingKey = savePairingKey
        super.init()
    }

    func scan(unfiltered: Bool = false) {
        guard !isWritingFirmware else { return }
        guard central.state == .poweredOn else { status = "请先打开 iPhone 蓝牙"; return }
        devices.removeAll(); isScanning = true; scanUnfiltered = unfiltered
        status = unfiltered ? "正在扫描全部 BLE 广播…" : "正在扫描 Ninebot 仪表…"
        log(.ble, status)
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        Task { try? await Task.sleep(nanoseconds: 12_000_000_000); if isScanning { central.stopScan(); isScanning = false; status = devices.isEmpty ? "未发现 BLE 设备" : "扫描完成，请选择设备" } }
    }

    func stopScan() { central.stopScan(); isScanning = false }

    func connect(_ device: NearbyNinebot) {
        guard !isWritingFirmware else { return }
        stopScan()
        guard peripheral !== device.peripheral else { return }
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        resetSession()
        peripheral = device.peripheral; peripheral?.delegate = self; currentDeviceName = device.name
        status = "正在连接 \(device.name)…"
        log(.ble, "正在连接仪表")
        central.connect(device.peripheral)
    }

    func disconnect() {
        let connectedPeripheral = peripheral
        peripheral = nil
        if let connectedPeripheral { central.cancelPeripheralConnection(connectedPeripheral) }
        resetSession(); status = "已断开"
        log(.ble, "手动断开连接")
    }

    func loginWithSavedKey() {
        guard !isHandshaking, !isBusy, pending == nil else { return }
        guard savedKeyAvailable, let deviceID = sessionDeviceID,
              let key = loadPairingKey(deviceID.uuidString) else {
            status = "没有保存的配对密钥，请先配对"
            return
        }
        authenticated = false
        status = "正在使用保存的密钥认证…"
        runHandshake(failure: "认证失败") { [self] in
            try establishSession(password: key)
            frameCounter = 2
            try await authenticate(authenticationFrame, timeout: 6)
            authenticated = true
            status = "车辆认证成功"
        }
    }

    func pairTemporarily() {
        guard !isHandshaking, !isBusy, pending == nil else { return }
        guard identitySerial != nil, let deviceID = sessionDeviceID else {
            status = "先连接并读取仪表身份"
            return
        }
        authenticated = false
        status = "正在准备临时配对…"
        runHandshake(failure: "配对失败") { [self] in
            var secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            defer { secret.resetBytes(in: secret.indices) }
            let password = Data(secret.prefix(16))
            let authFrame = authenticationFrame
            try establishSession(password: password)
            frameCounter = 2
            for _ in 0..<3 {
                try await sendNoWait(authFrame)
                try await Task.sleep(for: .milliseconds(510))
            }
            try Task.checkCancellation()
            guard var cipher = encryption else { throw NinebotError.invalidFrame }
            try cipher.establishPairing(deviceName: currentDeviceName, auth: authParameter)
            encryption = cipher
            rxBuffer = Data()
            highestReceived = 0
            status = "请在 60 秒内按仪表按键确认配对…"
            let pairRequest = Data([0x5A,0xA5,32,0x3E,0x04,0x5C,0x00]) + secret
            let reply = try await sendEncrypted(pairRequest, timeout: 60, ignoresInvalidMAC: true) {
                $0[3] == 0x04 && $0[5] == 0x5C && $0[6] != 0
            }
            try Task.checkCancellation()
            guard reply[6] == 1 else { throw NinebotError.bluetooth("仪表拒绝临时配对") }
            try establishSession(password: password)
            try await authenticate(authFrame, timeout: 8)
            authenticated = true
            do {
                try savePairingKey(password, deviceID.uuidString)
                savedKeyAvailable = true
                status = "临时配对和认证成功，密钥已安全保存"
            } catch {
                status = "临时配对和认证成功，但无法安全保存配对密钥"
            }
        }
    }

    func setHandleRGB(_ color: Data) {
        guard !isBusy else { return }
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

    func readBFG() {
        guard authenticated, !isHandshaking, !isBusy, pending == nil else { return }
        bfgSnapshot = nil
        status = "正在读取 BFG 电池计量…"
        bfgTask = Task {
            defer { if !Task.isCancelled { bfgTask = nil } }
            do {
                let profile = try await readBFGRegister(.profile)
                let charge = try await readBFGRegister(.charge)
                let capacity = try await readBFGRegister(.capacity)
                let voltage: UInt16?
                do { voltage = try await readBFGRegister(.displayVoltage) }
                catch NinebotError.bluetooth { voltage = nil }
                try Task.checkCancellation()
                bfgSnapshot = BFGSnapshot(profile: UInt8(profile), charge: UInt8(charge),
                                          reportedCapacityMAh: capacity, displayVoltageConfig: voltage)
                status = voltage == nil ? "已读取 BFG，仪表电压配置暂不可用" : "BFG 电池计量已更新"
            } catch {
                if !Task.isCancelled { status = "BFG 读取失败：\(error.localizedDescription)" }
            }
        }
    }

    private func readBFGRegister(_ register: BFGRegister) async throws -> UInt16 {
        try Task.checkCancellation()
        let reply = try await sendEncrypted(register.request, timeout: 4) { register.value(from: $0) != nil }
        guard let value = register.value(from: reply) else { throw NinebotError.invalidFrame }
        return value
    }

    func readPowerDiagnostic() {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let frame = try await sendEncrypted(PowerDiagnosticProtocol.request, timeout: 3) {
                    PowerDiagnosticProtocol.parse($0) != nil
                }
                guard let sample = PowerDiagnosticProtocol.parse(frame) else { throw NinebotError.invalidFrame }
                powerSample = sample
                status = "功率诊断已更新 · 计数器 \(sample.tick)"
            } catch { status = "功率读取失败：\(error.localizedDescription)" }
        }
    }

    func readPowerPeak() {
        exchangePowerPeak(with: nil, clear: false)
    }

    func setPowerPeak(_ settings: PowerPeakSettings) {
        exchangePowerPeak(with: settings, clear: false)
    }

    func clearPowerPeak() {
        exchangePowerPeak(with: nil, clear: true)
    }

    private func exchangePowerPeak(with settings: PowerPeakSettings?, clear: Bool) {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let request = clear ? PowerPeakProtocol.clearRequest : settings.map(PowerPeakProtocol.setRequest) ?? PowerPeakProtocol.readRequest
                let reply = try await sendEncrypted(request, timeout: 5) { PowerPeakProtocol.parse($0) != nil }
                guard let sample = PowerPeakProtocol.parse(reply) else { throw NinebotError.invalidFrame }
                if let settings, sample.settings != settings { throw NinebotError.firmware("F5 功率峰值设置回执不一致") }
                if clear && (sample.flags != 0 || sample.raw != 0 || sample.peak != 0 || sample.tick != 0) {
                    throw NinebotError.firmware("F5 峰值清除回执未确认清空")
                }
                powerPeakSample = sample
                status = clear ? "功率峰值已清除" : "功率峰值状态已更新"
            } catch { status = "功率峰值操作失败：\(error.localizedDescription)" }
        }
    }

    func readThrottleDiagnostics() {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let settingsFrame = try await sendEncrypted(ThrottleLightingProtocol.readSettingsRequest, timeout: 5) { ThrottleLightingProtocol.parseSettings($0) != nil }
                guard let settings = ThrottleLightingProtocol.parseSettings(settingsFrame) else { throw NinebotError.invalidFrame }
                let inputsFrame = try await sendEncrypted(ThrottleLightingProtocol.readInputsRequest, timeout: 5) { ThrottleLightingProtocol.parseInputs($0) != nil }
                guard let inputs = ThrottleLightingProtocol.parseInputs(inputsFrame) else { throw NinebotError.invalidFrame }
                throttleSettings = settings; throttleInputs = inputs
                status = "油门灯效设置与原始通道已读取"
            } catch { status = "油门诊断读取失败：\(error.localizedDescription)" }
        }
    }

    func setThrottleSettings(_ settings: ThrottleSettings) {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let reply = try await sendEncrypted(ThrottleLightingProtocol.setRequest(settings), timeout: 5) { ThrottleLightingProtocol.parseSettings($0) != nil }
                guard let actual = ThrottleLightingProtocol.parseSettings(reply), actual == settings else {
                    throw NinebotError.firmware("油门灯效回执与请求不一致")
                }
                throttleSettings = actual
                status = "油门灯效设置已写入并验证"
            } catch { status = "油门灯效写入失败：\(error.localizedDescription)" }
        }
    }

    func readLightingSettings() {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let frame = try await sendEncrypted(LightingProtocol.readRequest(), timeout: 3) { LightingProtocol.isReply($0) }
                guard let state = LightingProtocol.parse(frame) else { throw NinebotError.invalidFrame }
                lightingStates = state
                status = "P 档灯与行车灯设置已读取"
            } catch { status = "灯效读取失败：\(error.localizedDescription)" }
        }
    }

    func setLightingSettings(_ states: [LightingProtocol.State]) {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let requested = states.sorted { $0.zone < $1.zone }
                let ack = try await sendEncrypted(LightingProtocol.request(states), timeout: 5) { LightingProtocol.isReply($0) }
                guard let acknowledged = LightingProtocol.parse(ack), acknowledged.sorted(by: { $0.zone < $1.zone }) == requested else {
                    throw NinebotError.firmware("灯效设置回执与请求不一致")
                }
                lightingStates = acknowledged
                status = "灯效设置已写入并验证"
            } catch { status = "灯效写入失败：\(error.localizedDescription)" }
        }
    }

    func readPBreathColor() {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let reply = try await sendEncrypted(PBreathProtocol.readRequest, timeout: 4) { PBreathProtocol.parse($0) != nil }
                guard let color = PBreathProtocol.parse(reply) else { throw NinebotError.invalidFrame }
                pBreathColor = color
                status = "P 档呼吸灯颜色已读取"
            } catch { status = "P 档呼吸灯读取失败：\(error.localizedDescription)" }
        }
    }

    func setPBreathColor(_ color: RGBColorValue) {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let reply = try await sendEncrypted(PBreathProtocol.setRequest(color), timeout: 4) { PBreathProtocol.parse($0) != nil }
                guard let actual = PBreathProtocol.parse(reply), actual == color else {
                    throw NinebotError.firmware("P 档呼吸灯颜色回执与设置不一致")
                }
                pBreathColor = actual
                status = "P 档呼吸灯颜色已写入并验证"
            } catch { status = "P 档呼吸灯写入失败：\(error.localizedDescription)" }
        }
    }

    func readDisplayCap() {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let frame = try await sendEncrypted(DisplayCapProtocol.request, timeout: 3) { DisplayCapProtocol.parse($0) != nil }
                guard let enabled = DisplayCapProtocol.parse(frame) else { throw NinebotError.invalidFrame }
                displayCapEnabled = enabled
                status = enabled ? "25 km/h 显示限制已关闭" : "25 km/h 显示限制已启用"
            } catch { status = "仪表设置读取失败：\(error.localizedDescription)" }
        }
    }

    func setDisplayCap(_ enabled: Bool) {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                _ = try await sendEncrypted(DisplayCapProtocol.set(enabled), timeout: 3) { DisplayCapProtocol.parse($0) != nil }
                let verify = try await sendEncrypted(DisplayCapProtocol.request, timeout: 3) { DisplayCapProtocol.parse($0) != nil }
                guard let actual = DisplayCapProtocol.parse(verify), actual == enabled else { throw NinebotError.firmware("仪表设置回读与写入不一致") }
                displayCapEnabled = actual
                status = "仪表显示设置已写入并回读验证"
            } catch { status = "仪表设置写入失败：\(error.localizedDescription)" }
        }
    }

    func readMZ3SpeedUnlock() {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let frame = try await sendEncrypted(mz3SpeedReadFrame(), timeout: 3) { self.isMZ3SpeedReadReply($0) }
                let unlocked = UInt16(frame[7]) | UInt16(frame[8]) << 8 == 0x5A01
                mz3SpeedUnlocked = unlocked
                status = unlocked ? "MZ3 速度显示已解锁" : "MZ3 速度显示锁定"
            } catch { status = "MZ3 状态读取失败：\(error.localizedDescription)" }
        }
    }

    func setMZ3SpeedUnlock(_ enabled: Bool) {
        guard authenticated, !isBusy else { return }
        Task {
            do {
                let magic: UInt16 = enabled ? 0x5A01 : 0x5A00
                let frame = Data([0x5A, 0xA5, 2, 0x3E, 1, 2, 0xFE, UInt8(magic & 0xFF), UInt8(magic >> 8)])
                _ = try await sendEncrypted(frame, timeout: 3) { self.isMZ3WriteAck($0) }
                try await Task.sleep(for: .milliseconds(150))
                let reply = try await sendEncrypted(mz3SpeedReadFrame(), timeout: 3) { self.isMZ3SpeedReadReply($0) }
                let actual = UInt16(reply[7]) | UInt16(reply[8]) << 8 == 0x5A01
                guard actual == enabled else { throw NinebotError.firmware("MZ3 写入后回读不一致") }
                mz3SpeedUnlocked = actual
                status = "MZ3 速度显示状态已写入并验证"
            } catch { status = "MZ3 设置失败：\(error.localizedDescription)" }
        }
    }

    func readTFTWifiInfo() {
        guard authenticated, !isBusy, !isHandshaking, pending == nil else { return }
        wifiInfo = nil
        firmwareNotice = nil
        status = "正在读取 TFT 热点信息…"
        log(.wifi, status)
        wifiReadTask = Task {
            defer { if !Task.isCancelled { wifiReadTask = nil } }
            do {
                let ssid = try await readTFTRegister(0xE3, count: 16)
                let password = try await readTFTRegister(0xEB, count: 8)
                let address = (try? await readTFTRegister(0xEF, count: 4)) ?? Data()
                try Task.checkCancellation()
                guard let name = String(data: ssid.prefix(while: { $0 != 0 }), encoding: .utf8), !name.isEmpty else {
                    throw NinebotError.bluetooth("仪表未返回可用的 Wi-Fi 热点")
                }
                let passphrase = String(data: password.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                let ip: String
                if address.count >= 4 && address.prefix(4).contains(where: { $0 != 0 }) {
                    let bytes = Array(address.prefix(4))
                    let ordered = bytes[0] == 192 && bytes[1] == 168 ? bytes : Array(bytes.reversed())
                    ip = ordered.map(String.init).joined(separator: ".")
                } else { ip = "192.168.1.1" }
                wifiInfo = TFTWifiInfo(ssid: name, password: passphrase, host: ip)
                status = "已读取 TFT Wi-Fi 信息。请在系统 Wi-Fi 设置中手动加入热点后继续。"
                log(.wifi, "热点信息已读取")
            } catch {
                guard !Task.isCancelled else { return }
                status = "读取 TFT Wi-Fi 信息失败：\(error.localizedDescription)"
                firmwareNotice = .failure(status)
                log(.wifi, "读取热点信息 · \(Self.diagnosticReason(error))", failed: true)
            }
        }
    }

    private func readTFTRegister(_ register: UInt8, count: UInt8) async throws -> Data {
        let request = Data([0x5A, 0xA5, 1, 0x3E, 0x23, 0x01, register, count])
        let reply = try await sendEncrypted(request, timeout: 4) { frame in
            frame.count >= 7 && frame[3] == 0x23 && frame[4] == 0x3E && frame[5] == 0x04 && frame[6] == register
        }
        let length = min(Int(reply[2]), max(0, reply.count - 7))
        guard length <= Int(count), register != 0xEF || length == 4 else { throw NinebotError.invalidLength }
        return Data(reply[7..<(7 + length)])
    }

    func writeFirmware(_ data: Data, via route: FirmwareRoute, connection: UUID) {
        guard !isWritingFirmware else { return }
        func reject(_ reason: String) {
            firmwareNotice = .failure(reason)
            log(.write, "\(route.rawValue) · \(reason)", failed: true)
        }
        guard connection == connectionID, authenticated else { return reject("连接已变化，请重新认证并确认固件") }
        guard !isBusy, !isHandshaking, pending == nil else { return reject("有其他操作正在执行，请稍后重试") }
        guard !data.isEmpty, data.count <= Int(UInt32.max) else { return reject("固件大小无效") }
        let transfer: @MainActor () async throws -> Void
        switch route {
        case .tftWiFi:
            guard let wifi = wifiInfo else { return reject("请先读取 TFT Wi-Fi 信息") }
            transfer = {
                try await NinebotWiFiOTA.write(wifi: wifi, firmware: data, onStatus: { self.stage($0) },
                                               onProgress: { self.progress($0) })
            }
        case .tftBLE, .disBLE:
            transfer = { try await self.writeBLE(data, isTFT: route == .tftBLE) }
        }
        writingRoute = route
        firmwareNotice = nil
        writeProgress = 0
        estimatedRemaining = nil
        firmwareStartedAt = Date()
        stage("\(route.rawValue) · 准备写入 \(data.count) 字节")
        firmwareTask = Task {
            defer {
                writingRoute = nil
                firmwareTask = nil
                estimatedRemaining = nil
                firmwareStartedAt = nil
            }
            do {
                try Task.checkCancellation()
                try await transfer()
                writeProgress = 1
                stage("\(route.rawValue) 校验通过，已发送重启指令")
                firmwareNotice = .success(status)
            } catch {
                let reason = Task.isCancelled ? "蓝牙已断开" : error.localizedDescription
                let position = "\(route.rawValue) · \(Int(writeProgress * 100))%"
                log(.write, "\(position) · \(Task.isCancelled ? "蓝牙已断开" : Self.diagnosticReason(error))", failed: true)
                status = "\(position) 写入失败：\(reason)"
                firmwareNotice = .failure(status)
                writeQueue.removeAll()
            }
        }
    }

    private func stage(_ message: String) {
        status = message
        log(writingRoute == .tftWiFi ? .wifi : .write, message)
    }

    private func progress(_ fraction: Double) {
        guard fraction > 0, fraction <= 1 else { return }
        let percent = Int(fraction * 100)
        guard percent != Int(writeProgress * 100) else { return }
        writeProgress = fraction
        let elapsed = max(0, Date().timeIntervalSince(firmwareStartedAt ?? Date()))
        estimatedRemaining = elapsed * (1 - fraction) / fraction
        if percent.isMultiple(of: 10) { log(.write, "已传输 \(percent)%") }
    }

    private func writeBLE(_ data: Data, isTFT: Bool) async throws {
        let board: UInt8 = isTFT ? 0x23 : 0x01
        stage("\(isTFT ? "TFT" : "DIS") 蓝牙 · IAP BEGIN…")
        var begin = le32(UInt32(data.count))
        if isTFT { begin.append(contentsOf: Insecure.MD5.hash(data: data)) }
        let beginReply = try await sendIAP(command: 7, board: board, index: 0, data: begin, timeout: 10)
        guard beginReply[6] == 0 else { throw NinebotError.firmware("IAP BEGIN 被拒绝，状态 \(beginReply[6])") }
        let beginData = beginReply.count > 7 ? Data(beginReply.dropFirst(7)) : Data()
        let newProtocol = isTFT && beginData.count >= 3
        let responsePacketCount = newProtocol ? Int(beginData[1]) | (Int(beginData[2]) << 8) : 0
        let resumeIndex = newProtocol && beginData.count >= 7 ? Self.packetIndex(beginData, at: 3) : -1
        let total = (data.count + 127) / 128
        guard (-1..<total).contains(resumeIndex), responsePacketCount <= 256 else {
            throw NinebotError.firmware("蓝牙断点或确认包数无效")
        }
        var packet = resumeIndex > 0 ? resumeIndex + 1 : 0
        var retryCount = 0
        var confirmed = packet
        stage("蓝牙正在传输 · 每 \(max(1, responsePacketCount)) 包确认 · 共 \(total) 包")
        while packet < total {
            try Task.checkCancellation()
            let start = data.startIndex + packet * 128, end = min(start + 128, data.endIndex)
            var chunk = Data(data[start..<end])
            if !isTFT && chunk.count < 128 { chunk.append(Data(repeating: 0, count: 128 - chunk.count)) }
            let needResponse = !newProtocol || responsePacketCount == 0 || (packet + 1) % responsePacketCount == 0 || packet == total - 1
            let index = newProtocol ? packet % max(1, responsePacketCount) : packet & 0xFF
            if needResponse {
                let minimum = newProtocol ? packet - index : packet
                let reply = try await sendIAP(command: 8, board: board, index: UInt8(index), data: chunk, timeout: 8,
                                              minimumAck: isTFT ? minimum : nil)
                let ack = reply[6]
                if ack == 5 && retryCount < 3 {
                    retryCount += 1
                    if isTFT, reply.count >= 11 {
                        let acknowledged = Self.packetIndex(reply, at: 7)
                        guard acknowledged >= -1 && acknowledged < packet else {
                            throw NinebotError.firmware("蓝牙重传回执超出已发送范围")
                        }
                        packet = acknowledged + 1
                    } else if responsePacketCount > 0 { packet -= packet % responsePacketCount }
                    stage("蓝牙请求重传 \(retryCount)/3 · 从包 \(packet) 继续")
                    continue
                }
                if ack != 0 { throw NinebotError.firmware("IAP WRITE 错误 \(ack)，包 \(packet)") }
                if packet + 1 > confirmed {
                    confirmed = packet + 1
                    retryCount = 0
                    progress(min(0.99, Double(confirmed) / Double(total)))
                }
            } else {
                try await sendNoWait(iapFrame(command: 8, board: board, index: UInt8(index), data: chunk))
            }
            packet += 1
            if packet < total && isTFT && tftPacketInterval > .zero { try await Task.sleep(for: tftPacketInterval) }
        }
        stage("蓝牙传输完成，正在校验固件（CRC）…")
        let crc = ~data.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        let crcReply = try await sendIAP(command: 9, board: board, index: 0, data: le32(crc), timeout: 10)
        guard crcReply[6] == 0 else { throw NinebotError.firmware("IAP CRC 校验失败，状态 \(crcReply[6])") }
        try await sendNoWait(Data([0x5A,0xA5,0,0x3E,board,10,0]))
    }

    func extractTFTFirmware() {
        // The Android source and published protocol describe IAP transfer in the
        // host-to-board direction only. Do not probe undocumented flash commands.
        extractionSupported = false
        status = NinebotError.unsupportedReadProtocol.localizedDescription
    }

    func startHandshake(deviceID: UUID, deviceName: String, send: @escaping (Data) throws -> Void) {
        guard !isHandshaking, sessionDeviceID == nil else { return }
        status = "读取仪表身份…"
        runHandshake(failure: "读取身份失败") { [self] in
            let cipher = try Encryption2(deviceName: deviceName)
            let request = Data([0x5A,0xA5,0,0x3E,0x04,0x5B,0x00])
            let wire = try cipher.encryptInitial(request)
            encryption = cipher
            writeFrame = send
            let frame = try await requestResponse(to: wire, timeout: 6, initial: true) {
                $0.count >= 37 && $0[3] == 0x04 && $0[5] == 0x5B
            }
            try Task.checkCancellation()
            currentDeviceName = deviceName
            sessionDeviceID = deviceID
            parseIdentity(frame)
        }
    }

    private func runHandshake(failure: String, operation: @escaping @MainActor () async throws -> Void) {
        isHandshaking = true
        handshakeTask = Task {
            defer {
                if !Task.isCancelled {
                    handshakeTask = nil
                    isHandshaking = false
                }
            }
            do {
                try Task.checkCancellation()
                try await operation()
                log(.ble, authenticated ? "认证完成" : "仪表身份已读取")
            } catch {
                if !Task.isCancelled {
                    status = "\(failure)：\(error.localizedDescription)"
                    log(.ble, "\(failure) · \(Self.diagnosticReason(error))", failed: true)
                }
            }
        }
    }

    private var authenticationFrame: Data {
        Data([0x5A,0xA5,14,0x3E,0x04,0x5D,0x00]) + serialBytes
    }

    private func authenticate(_ frame: Data, timeout: Double) async throws {
        let response = try await sendEncrypted(frame, timeout: timeout, ignoresInvalidMAC: true) {
            $0[3] == 0x04 && $0[5] == 0x5D
        }
        try Task.checkCancellation()
        guard response[6] == 1 else { throw NinebotError.authenticationFailed }
    }

    private func establishSession(password: Data) throws {
        guard var cipher = encryption else { throw NinebotError.invalidFrame }
        try cipher.establish(password: password, auth: authParameter)
        encryption = cipher
        rxBuffer = Data()
        highestReceived = 0
    }

    private static func packetIndex(_ data: Data, at offset: Int) -> Int {
        let value = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[offset + $1]) << ($1 * 8)) }
        return Int(Int32(bitPattern: value))
    }

    private func sendIAP(command: UInt8, board: UInt8, index: UInt8, data: Data, timeout: Double, minimumAck: Int? = nil) async throws -> Data {
        let frame = iapFrame(command: command, board: board, index: index, data: data)
        return try await sendEncrypted(frame, timeout: timeout) { reply in
            guard reply[3] == board, reply[4] == 0x3E, reply[5] == 11 || reply[5] == command else { return false }
            guard let minimumAck, reply[6] == 0, reply.count >= 11 else { return true }
            return Self.packetIndex(reply, at: 7) >= minimumAck
        }
    }
    private func iapFrame(command: UInt8, board: UInt8, index: UInt8, data: Data) -> Data {
        Data([0x5A,0xA5,UInt8(data.count),0x3E,board,command,index]) + data
    }
    private func sendEncrypted(_ frame: Data, timeout: Double, ignoresInvalidMAC: Bool = false,
                               responseMatches: ((Data) -> Bool)? = nil) async throws -> Data {
        let wire = try encryptNextFrame(frame)
        return try await requestResponse(to: wire, timeout: timeout, ignoresInvalidMAC: ignoresInvalidMAC) { response in
            if let responseMatches { return responseMatches(response) }
            return response[3] == frame[4]
                && (response[5] == frame[5] || (frame[5] == 0x70 && response[5] == 0x71))
                && response[6] == frame[6]
        }
    }

    private func requestResponse(to wire: Data, timeout: Double, initial: Bool = false,
                                 ignoresInvalidMAC: Bool = false, matches: @escaping (Data) -> Bool) async throws -> Data {
        try Task.checkCancellation()
        guard let writeFrame else { throw NinebotError.bluetooth("BLE 写入通道未就绪") }
        guard pending == nil else { throw NinebotError.bluetooth("另一条请求正在等待响应") }
        return try await withCheckedThrowingContinuation { continuation in
            pending = PendingResponse(matches: matches, initial: initial, ignoresInvalidMAC: ignoresInvalidMAC,
                                      continuation: continuation)
            writeTimeout = Task {
                do { try await Task.sleep(for: .seconds(timeout)) }
                catch { return }
                guard !Task.isCancelled else { return }
                failPending(NinebotError.bluetooth(initial ? "读取身份超时" : "仪表响应超时"))
            }
            do { try writeFrame(wire) }
            catch { failPending(error) }
        }
    }

    private func sendNoWait(_ frame: Data) async throws {
        try Task.checkCancellation()
        guard let writeFrame else { throw NinebotError.bluetooth("BLE 写入通道未就绪") }
        try writeFrame(encryptNextFrame(frame))
        // A no-ACK packet still has to leave the CoreBluetooth queue before the next packet.
        guard isWritingFirmware, !writeQueue.isEmpty || writingWithResponse else { return }
        guard drain == nil else { throw NinebotError.bluetooth("蓝牙写入队列忙") }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            finishDrain(.failure(NinebotError.bluetooth("蓝牙发送超时")))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { drain = $0 }
    }

    private func finishDrain(_ result: Result<Void, Error>) {
        let continuation = drain
        drain = nil
        continuation?.resume(with: result)
    }

    private func encryptNextFrame(_ frame: Data) throws -> Data {
        guard let cipher = encryption else { throw NinebotError.notAuthenticated }
        let ctr = frameCounter; frameCounter &+= 1
        return try cipher.encryptFrame(counter: ctr, frame: frame)
    }

    private func enqueue(_ data: Data) throws {
        guard let peripheral, peripheral.state == .connected, let tx else {
            throw NinebotError.bluetooth("BLE 写入通道未就绪")
        }
        let type: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let maximum = peripheral.maximumWriteValueLength(for: type)
        guard maximum > 0 else { throw NinebotError.bluetooth("BLE 写入通道不可用") }
        var offset = 0
        while offset < data.count {
            let end = min(offset + maximum, data.count)
            writeQueue.append(Data(data[offset..<end]))
            offset = end
        }
        pumpWrites()
    }
    private func pumpWrites() {
        guard let peripheral, let tx, !writingWithResponse else { return }
        if tx.properties.contains(.writeWithoutResponse) {
            while !writeQueue.isEmpty && peripheral.canSendWriteWithoutResponse {
                peripheral.writeValue(writeQueue.removeFirst(), for: tx, type: .withoutResponse)
            }
        } else if !writeQueue.isEmpty {
            writingWithResponse = true
            peripheral.writeValue(writeQueue.removeFirst(), for: tx, type: .withResponse)
        }
        if writeQueue.isEmpty && !writingWithResponse { finishDrain(.success(())) }
    }
    func receiveNotification(_ chunk: Data) {
        // Warm-up writes may trigger bursts of unsolicited notifications. They
        // cannot satisfy a future request, even if the last frame is incomplete.
        guard pending != nil else { return }
        rxBuffer.append(chunk)
        while rxBuffer.count >= 2 {
            guard let start = rxBuffer.range(of: Data([0x5A,0xA5]))?.lowerBound else {
                rxBuffer = rxBuffer.last == 0x5A ? Data([0x5A]) : Data()
                return
            }
            if start > rxBuffer.startIndex { rxBuffer.removeFirst(start - rxBuffer.startIndex) }
            guard rxBuffer.count >= 3 else { return }
            // Data retains its indices when bytes are removed from the front.
            let length = Int(rxBuffer[rxBuffer.startIndex + 2]) + 13
            guard rxBuffer.count >= length else { return }
            let wire = rxBuffer.prefix(length)
            rxBuffer.removeFirst(length)
            if rxBuffer.isEmpty { rxBuffer = Data() }
            guard let pending, let encryption else { continue }
            do {
                let plain: Data
                if pending.initial {
                    plain = try encryption.decryptInitial(wire)
                } else {
                    let decoded = try encryption.decryptFrame(wire)
                    guard decoded.valid else {
                        if pending.ignoresInvalidMAC { continue }
                        throw NinebotError.authenticationFailed
                    }
                    if decoded.counter <= highestReceived { continue }
                    highestReceived = decoded.counter; frameCounter = max(frameCounter, decoded.counter &+ 1); plain = decoded.plain
                }
                if plain.count >= 7, Int(plain[2]) + 7 == plain.count, pending.matches(plain) {
                    completePending(with: .success(plain))
                }
            } catch { failPending(error) }
        }
    }
    private func parseIdentity(_ frame: Data) {
        guard frame.count >= 37 else { return }
        savedKeyAvailable = frame[6] != 0; authParameter = Data(frame[7..<23]); serialBytes = Data(frame[23..<37])
        let serial = String(data: serialBytes, encoding: .ascii)?.trimmingCharacters(in: .controlCharacters).uppercased() ?? ""
        identitySerial = serial
        status = "已识别：\(NinebotModelCatalog.displayName(serial) ?? "未知型号") · \(serial)"
    }
    private func failPending(_ error: Error) {
        completePending(with: .failure(error))
    }
    private func completePending(with result: Result<Data, Error>) {
        guard let pending else { return }
        self.pending = nil
        rxBuffer = Data()
        writeTimeout?.cancel()
        writeTimeout = nil
        pending.continuation.resume(with: result)
    }
    private func resetSession() {
        connectionID = UUID()
        wifiReadTask?.cancel()
        wifiReadTask = nil
        if let writingRoute, writingRoute != .tftWiFi { firmwareTask?.cancel() }
        writingWithResponse = false
        finishDrain(.failure(NinebotError.bluetooth("BLE 连接已关闭")))
        bfgTask?.cancel()
        bfgTask = nil
        bfgSnapshot = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        isHandshaking = false
        failPending(NinebotError.bluetooth("BLE 连接已关闭"))
        sessionDeviceID = nil
        writeFrame = nil
        savedKeyAvailable = false
        authenticated = false; identitySerial = nil; encryption = nil; authParameter = Data(); serialBytes = Data(); rxBuffer = Data(); tx = nil; rx = nil; writeQueue = []; wifiInfo = nil; powerSample = nil; powerPeakSample = nil; throttleSettings = nil; throttleInputs = nil; displayCapEnabled = nil; mz3SpeedUnlocked = nil; pBreathColor = nil
    }

    // Log controlled events only. Status text can include names, serials or external paths.
    func log(_ area: DiagnosticEntry.Area, _ message: String, failed: Bool = false) {
        logs.insert(DiagnosticEntry(area: area, message: message, failed: failed), at: 0)
        if logs.count > 150 { logs.removeLast() }
    }

    func clearLogs() { logs.removeAll() }

    func diagnosticReport(errorsOnly: Bool = false) -> String {
        let header = "NinebotDebug \(RemoteUpdateInfo.currentVersion) · \(ProcessInfo.processInfo.operatingSystemVersionString)"
        let lines = logs.reversed().filter { !errorsOnly || $0.failed }.map(\.line)
        return ([header] + lines).joined(separator: "\n")
    }

    private static func diagnosticReason(_ error: Error) -> String {
        if let local = error as? NinebotError { return local.localizedDescription }
        return "系统错误 \((error as NSError).code)"
    }
    private func le32(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0*8)) }) }
    private func mz3SpeedReadFrame() -> Data { Data([0x5A, 0xA5, 1, 0x3E, 0x01, 0x01, 0xFE, 0x02]) }
    private func isMZ3SpeedReadReply(_ frame: Data) -> Bool {
        frame.count >= 9 && frame[3] == 0x01 && frame[4] == 0x3E && frame[5] == 0x04 && frame[6] == 0xFE
    }
    private func isMZ3WriteAck(_ frame: Data) -> Bool {
        guard frame.count >= 7, frame[3] == 0x01, frame[4] == 0x3E, frame[5] == 0x05 else { return false }
        return frame[6] == 0xFE || (frame.count >= 8 && frame[7] == 0xFE) || (frame.count == 7 && frame[6] == 0)
    }
}

extension NinebotBLEController: @preconcurrency CBCentralManagerDelegate {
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
        guard self.peripheral === peripheral else { return }
        log(.ble, "已连接，正在发现服务")
        status = "已连接，正在发现 Ninebot 服务…"
        peripheral.discoverServices([nordicService, ninebotService])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        self.peripheral = nil
        resetSession()
        status = "连接失败：\(error?.localizedDescription ?? "未知错误")"
        log(.ble, "连接失败 · \(error.map(Self.diagnosticReason) ?? "未知原因")", failed: true)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        self.peripheral = nil
        resetSession()
        if writingRoute != .tftWiFi { status = "仪表已断开" }
        log(.ble, "仪表已断开", failed: error != nil)
    }
}

extension NinebotBLEController: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral else { return }
        guard error == nil, let services = peripheral.services else { status = "服务发现失败"; return }
        guard let service = services.first(where: { $0.uuid == nordicService }) ?? services.first(where: { $0.uuid == ninebotService }) else { status = "没有找到 Ninebot BLE 服务"; log(.ble, status, failed: true); return }
        peripheral.discoverCharacteristics(nil, for: service)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral else { return }
        guard error == nil else { status = "Ninebot 特征发现失败"; return }
        let txId = service.uuid == nordicService ? nordicTX : ninebotTX; let rxId = service.uuid == nordicService ? nordicRX : ninebotRX
        tx = service.characteristics?.first(where: { $0.uuid == txId }); rx = service.characteristics?.first(where: { $0.uuid == rxId })
        guard tx != nil else { status = "Ninebot 写入特征缺失"; return }
        guard let rx else { status = "Ninebot 通知特征缺失"; return }
        peripheral.setNotifyValue(true, for: rx)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, characteristic === rx else { return }
        guard error == nil, characteristic.isNotifying else { status = "开启 BLE 通知失败"; return }
        let deviceName = currentDeviceName.isEmpty ? (peripheral.name ?? peripheral.identifier.uuidString) : currentDeviceName
        startHandshake(deviceID: peripheral.identifier, deviceName: deviceName) { [weak self] wire in
            guard let self else { throw NinebotError.bluetooth("BLE 连接已关闭") }
            try self.enqueue(wire)
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, characteristic === rx else { return }
        if let error { failPending(error) }
        else if let data = characteristic.value { receiveNotification(data) }
    }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, characteristic === tx else { return }
        writingWithResponse = false
        if let error {
            log(.ble, "发送失败 · \(Self.diagnosticReason(error))", failed: true)
            writeQueue.removeAll()
            finishDrain(.failure(error))
            failPending(error)
            return
        }
        pumpWrites()
    }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else { return }
        pumpWrites()
    }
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
}
