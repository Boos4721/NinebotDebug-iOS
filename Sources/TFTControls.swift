import Foundation
import Combine
import NinebotTFTQEMU

// Local AP properties from the desktop console. No BLE or OTA operations.
enum TFTProperty: UInt32 {
    case roller = 0x2b66a67a, media = 0x16875240, custom = 0x4460951b, auto = 0xa4090366
    case speed = 0x6fe56c44, realSpeed = 0x8ced06ad, power = 0x7e765289
    case parked = 0x17b28d98, gear = 0xced8cd19, ready = 0xb99b3395
    case gearMask = 0xb6d29684, maxPower = 0xcf64f87e, maxRecovery = 0x1b019a97, clock = 0x179e08bc
    case left = 0x01136e53, right = 0xa7ca577b, lowBeam = 0x2d25d65f, highBeam = 0x0874e798
    case position = 0x21c6c043, autoLight = 0x97e11307, brake = 0x20e8263b, tcs = 0xcfbc0a29
    case recovery = 0x42416f9f, cruise = 0x06bfb039, stand = 0x3ca4288e, seat = 0xa9f71c82
    case safetyLock = 0x4dd1a1a9, headLock = 0x989bfbdc, hot = 0xe3d62082, cold = 0x69174551
    case charging = 0x7e0124a1, battery = 0xb3e2e070, totalBattery = 0xa4f6d064
    case range = 0xac440ac5, odometer = 0xddaa7a89, trip = 0xd385ba55
    case frontPressure = 0x18cc0d78, rearPressure = 0x36ff0b70, temperature = 0x822f979a
    case frontTemperature = 0xd623336f, rearTemperature = 0x424a48ed
    case music = 0x8e981d41, musicConnected = 0xe24a9d84, track = 0xadd55c3b, artist = 0x6dff5871
    case incoming = 0x7195f9b8, contact = 0x3c215092, phone = 0xab8a0cc5
    case upgradeState = 0x14a41ad5
}

enum TFTUpgradePreview: Equatable {
    case prompt, preparing, installing(Int), restarting

    // The guest LCD reads the phase in bits 7...9 and the percent in bits 0...6.
    var value: Int {
        switch self {
        case .prompt, .preparing: return 1
        case .installing(let percent): return (4 << 7) | percent
        case .restarting: return (6 << 7) | 100
        }
    }
}

enum TFTKey: String, CaseIterable {
    case up = "上", down = "下", confirm = "确认", left = "左", right = "右"
    case back = "返回", longBack = "长按返回", custom = "自定义", auto = "Auto"

    var input: (TFTProperty, UInt32) {
        switch self {
        case .up: return (.roller, 1)
        case .down: return (.roller, 2)
        case .confirm: return (.roller, 3)
        case .left: return (.roller, 4)
        case .right: return (.roller, 5)
        case .back: return (.media, 1)
        case .longBack: return (.media, 2)
        case .custom: return (.custom, 1)
        case .auto: return (.auto, 1)
        }
    }
}

enum TFTGear: Int, CaseIterable {
    case eco = 0, comfort, fast, automatic, x1, x2, crown, drive, sport
    var label: String { ["E", "C", "F", "A", "X1", "X2", "皇冠", "D", "S"][rawValue] }
    var mask: Int { [0x100, 0x200, 0x400, 0, 0x1000, 0x2000, 0x4000, 1, 2][rawValue] }
}

struct TFTDrive {
    var speed = 0.0   // km/h
    var watts = 0

    // Match the desktop vehicle model, including the signed 16-bit regen value.
    mutating func advance(toward target: Double, seconds: Double, recovery: Bool,
                          maxPower: Int = 3000, maxRecovery: Int = 1000) {
        guard seconds.isFinite, seconds > 0, target.isFinite else { return }
        let change = max(-2 * seconds, min(1.2 * seconds, (target - speed) / 3.6))
        speed = max(0, speed + change * 3.6)
        if abs(speed - target) < 0.0001 { speed = max(0, target) }
        let velocity = speed / 3.6
        let drag = velocity > 0.05 ? 150 * 9.81 * 0.015 + 0.36 * velocity * velocity : 0
        let wheel = (150 * change / seconds + drag) * velocity
        let power = wheel >= 0 ? wheel / 0.85 : (recovery ? wheel * 0.6 : 0)
        watts = Int((max(-Double(maxRecovery), min(Double(maxPower), power)) / 100).rounded()) * 100
    }
}

enum TFTCommand: Equatable {
    case press(TFTKey)
    case cancelPresses
    case value(TFTProperty, UInt32)
    case text(TFTProperty, String)

    func send(using backend: TFTBackend) -> Bool {
        switch self {
        case let .press(key):
            let (property, value) = key.input
            return backend.press(property.rawValue, value)
        case .cancelPresses:
            backend.cancel_presses()
            return true
        case let .value(key, value): return backend.set(key.rawValue, value)
        case let .text(key, text): return text.withCString { backend.text(key.rawValue, $0) }
        }
    }
}

@MainActor
final class TFTControls: ObservableObject {
    static let duration = 47.0
    private static let defaults: [TFTProperty: Int] = [
        .parked: 1, .ready: 1, .gear: 4, .recovery: 1, .battery: 78, .totalBattery: 78,
        .gearMask: 0x3f00, .maxPower: 3000, .maxRecovery: 1000, .clock: Int(UInt32.max),
        .range: 1330, .odometer: 1_287_000, .temperature: 95, .frontPressure: 150,
        .rearPressure: 150, .frontTemperature: 135, .rearTemperature: 125
    ]
    @Published private(set) var values = defaults
    @Published private(set) var demoTime: Double?
    @Published private(set) var upgrade: TFTUpgradePreview?
    private var upgradeTime = 0.0
    @Published private(set) var targetSpeed: Int? // tenths of a km/h in follow mode
    @Published private(set) var warning: String?
    @Published private(set) var indicators: Set<TFTProperty> = []
    @Published var contact = "张三"
    @Published var phone = "10086"
    @Published var track = "Night Ride"
    @Published var artist = "Ninebot"
    private var drive = TFTDrive()
    private var timer: Task<Void, Never>?
    private var chargingTime = 0.0
    private var blinkTime = 0.0
    private var previousTemperature: Int?
    private var previousGearMask: Int?
    private var enabled = false
    private let output: (TFTCommand) -> Bool

    init(output: @escaping (TFTCommand) -> Bool) {
        self.output = output
    }

    deinit { timer?.cancel() }

    func connect() { enabled = true }

    func disconnect() {
        enabled = false
        timer?.cancel()
        timer = nil
        demoTime = nil
        upgrade = nil
        upgradeTime = 0
        targetSpeed = nil
        indicators = []
        values = Self.defaults
        drive = TFTDrive()
        chargingTime = 0
        blinkTime = 0
        previousTemperature = nil
        previousGearMask = nil
        warning = nil
    }

    func value(_ key: TFTProperty) -> Int { values[key, default: 0] }
    func isOn(_ key: TFTProperty) -> Bool {
        key == .left || key == .right ? indicators.contains(key) : value(key) != 0
    }

    func press(_ key: TFTKey) {
        guard enabled else { return }
        if let upgrade {
            if key == .back { reset() }
            if key == .confirm && (upgrade == .prompt || upgrade == .preparing) {
                upgradeTime = 3
                displayUpgrade(.installing(0))
                schedule()
            }
            return
        }
        warning = output(.press(key)) ? nil : "操作过快，请等仪表响应后再按。"
    }

    private func send(_ key: TFTProperty, _ value: Int) {
        guard enabled, self.value(key) != value else { return }
        let wire = key == .power ? UInt32(UInt16(truncatingIfNeeded: value)) : UInt32(clamping: value)
        if output(.value(key, wire)) { values[key] = value }
        else { warning = "仪表忙，请稍后再试。" }
    }

    private func sendText(_ fields: [(TFTProperty, String)]) -> Bool {
        guard fields.allSatisfy({ key, text in
            !text.utf8.contains(0) && text.utf8.count < (key == .phone ? 20 : 64)
        }) else {
            warning = "文字过长或包含无效字符。号码最多 19 字节，其他字段最多 63 字节。"
            return false
        }
        for (key, text) in fields where !output(.text(key, text)) {
            warning = "仪表忙，请稍后再试。"
            return false
        }
        return true
    }

    func setClock(minutes: Int?) {
        guard enabled else { return }
        guard let minutes else { send(.clock, Int(UInt32.max)); return }
        guard (0..<1440).contains(minutes) else { return }
        send(.clock, (minutes / 60) << 16 | (minutes % 60) << 8)
    }

    func setData(_ key: TFTProperty, _ value: Int) {
        guard enabled else { return }
        let limit: Int
        switch key {
        case .battery: limit = 100
        case .temperature, .frontTemperature, .rearTemperature, .frontPressure, .rearPressure: limit = 255
        case .range, .trip, .maxPower, .maxRecovery: limit = 65_535
        case .odometer: limit = Int(UInt32.max)
        default: return
        }
        let minimum = key == .maxPower || key == .maxRecovery ? 100 : 0
        let clamped = min(limit, max(minimum, value))
        send(key, clamped)
        if key == .battery { send(.totalBattery, clamped) }
        if key == .temperature { previousTemperature = nil }
        if key == .battery && isOn(.charging) { schedule() }
    }

    func setSpeed(_ speed: Int) {
        setFollowing(false)
        moveSpeedSlider(to: min(120, max(0, speed)) * 10)
    }

    func setFollowing(_ on: Bool) {
        guard enabled else { return }
        takeOver()
        targetSpeed = on ? value(.speed) : nil
        drive = TFTDrive(speed: Double(value(.speed)) / 10)
        if on { schedule() }
    }

    func moveSpeedSlider(to tenths: Int) {
        guard enabled else { return }
        takeOver()
        send(.charging, 0)
        let speed = min(1200, max(0, tenths))
        if targetSpeed != nil {
            targetSpeed = speed
            if speed > 0 { send(.parked, 0) }
            schedule()
            return
        }
        send(.parked, speed == 0 ? 1 : 0)
        sendSpeed(speed)
        if speed == 0 { send(.power, 0) }
    }

    private func sendSpeed(_ tenths: Int) {
        send(.speed, tenths)
        send(.realSpeed, tenths)
    }

    func setPower(_ watts: Int) {
        guard enabled else { return }
        setFollowing(false)
        send(.power, max(-3000, min(12000, watts)))
    }

    func available(_ gear: TFTGear) -> Bool {
        gear == .automatic || (value(.gearMask) & gear.mask) != 0
    }

    func toggleGear(_ gear: TFTGear) {
        guard enabled, demoTime == nil, gear != .automatic else { return }
        send(.gearMask, value(.gearMask) ^ gear.mask)
        if value(.gear) == gear.rawValue && !available(gear) { send(.gear, TFTGear.automatic.rawValue) }
    }

    func select(_ gear: TFTGear?) {
        guard enabled else { return }
        guard let gear else { setSpeed(0); return }
        takeOver()
        guard available(gear) else { return }
        send(.charging, 0)
        send(.gear, gear.rawValue)
        send(.parked, 0)
    }

    private func takeOver() {
        if demoTime != nil || upgrade != nil { reset() }
        warning = nil
    }

    func toggle(_ key: TFTProperty) {
        guard enabled else { return }
        warning = nil
        let on = !isOn(key)
        switch key {
        case .charging:
            if on { setSpeed(0) }
            chargingTime = 0
            send(key, on ? 1 : 0)
        case .left, .right: setIndicator(key, on)
        case .music, .incoming: media(key, on)
        case .lowBeam, .highBeam:
            if on { send(key == .lowBeam ? .highBeam : .lowBeam, 0) }
            send(key, on ? 1 : 0)
        case .position, .autoLight, .brake, .tcs, .recovery, .cruise, .ready, .stand, .seat,
             .headLock, .safetyLock, .hot, .cold:
            send(key, on ? 1 : 0)
        default: return
        }
        schedule()
    }

    private func media(_ key: TFTProperty, _ on: Bool) {
        if on && key == .music {
            guard sendText([(.track, track), (.artist, artist)]) else { return }
            send(.musicConnected, 1)
        } else if on {
            guard sendText([(.contact, contact), (.phone, phone)]) else { return }
        }
        send(key, on ? 1 : 0)
    }

    private func setIndicator(_ key: TFTProperty, _ on: Bool) {
        if on {
            if indicators.isEmpty { blinkTime = 0 }
            indicators.insert(key)
        } else { indicators.remove(key) }
        send(key, on && blinkTime < 0.38 ? 1 : 0)
    }

    func reset() {
        guard enabled else { return }
        _ = output(.cancelPresses)
        timer?.cancel()
        timer = nil
        demoTime = nil
        targetSpeed = nil
        indicators = []
        drive = TFTDrive()
        warning = nil
        if upgrade != nil {
            upgrade = nil
            upgradeTime = 0
            send(.upgradeState, 0)
            press(.back)
        }
        if let previousTemperature { send(.temperature, previousTemperature) }
        previousTemperature = nil
        if let previousGearMask { send(.gearMask, previousGearMask) }
        previousGearMask = nil
        send(.gear, available(.x1) ? TFTGear.x1.rawValue : TFTGear.automatic.rawValue)
        for key in [TFTProperty.speed, .realSpeed, .power, .charging, .left, .right, .lowBeam, .highBeam,
                    .position, .autoLight, .brake, .tcs, .cruise, .stand, .seat, .music, .musicConnected,
                    .incoming, .ready, .parked, .recovery, .headLock, .safetyLock, .hot, .cold] {
            send(key, Self.defaults[key, default: 0])
        }
    }

    func runDemo() {
        guard enabled else { return }
        reset()
        demoTime = 0
        if !available(.x2) {
            previousGearMask = value(.gearMask)
            send(.gearMask, value(.gearMask) | TFTGear.x2.mask)
        }
        send(.gear, TFTGear.automatic.rawValue)
        send(.parked, 0)
        send(.lowBeam, 1)
        send(.position, 1)
        send(.tcs, 1)
        previousTemperature = value(.temperature)
        send(.temperature, 76)
        schedule()
    }

    // This drives only the simulated AP's display property. No firmware is transferred.
    func previewUpgrade(automatic: Bool) {
        guard enabled, upgrade == nil else { return }
        reset()
        displayUpgrade(automatic ? .preparing : .prompt)
        schedule()
    }

    private func displayUpgrade(_ stage: TFTUpgradePreview) {
        guard stage != upgrade else { return }
        send(.upgradeState, stage.value)
        guard value(.upgradeState) == stage.value else { return }
        upgrade = stage
    }

    private var needsTimer: Bool {
        (upgrade != nil && upgrade != .prompt) || demoTime != nil || targetSpeed != nil ||
            !indicators.isEmpty || (isOn(.charging) && value(.battery) < 100)
    }

    private func schedule() {
        guard timer == nil, needsTimer else { return }
        timer = Task { [weak self] in
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(190)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let now = ContinuousClock.now
                let delta = previous.duration(to: now).components
                previous = now
                self.advance(seconds: Double(delta.seconds) + Double(delta.attoseconds) / 1e18)
                if !self.needsTimer { self.timer = nil; return }
            }
        }
    }

    func advance(seconds: Double) {
        guard enabled, seconds.isFinite, seconds > 0 else { return }
        if let upgrade {
            guard upgrade != .prompt else { return }
            upgradeTime += seconds
            // Desktop sequence: three-second prompt, 4% every 600 ms, then the restart screen.
            if upgradeTime >= 22.6 { reset() }
            else if upgradeTime >= 18.6 { displayUpgrade(.restarting) }
            else if upgradeTime >= 3 { displayUpgrade(.installing(Int((upgradeTime - 3) / 0.6) * 4)) }
            return
        }
        if !indicators.isEmpty {
            blinkTime = (blinkTime + seconds).truncatingRemainder(dividingBy: 0.76)
            for key in indicators { send(key, blinkTime < 0.38 ? 1 : 0) }
        }
        if isOn(.charging) && value(.battery) < 100 {
            chargingTime += min(200, seconds)
            if chargingTime >= 2 {
                setData(.battery, value(.battery) + Int(chargingTime / 2))
                chargingTime.formTruncatingRemainder(dividingBy: 2)
            }
        }
        if let targetSpeed {
            simulate(toward: Double(targetSpeed) / 10, seconds: seconds)
            if targetSpeed == 0 && drive.speed == 0 { send(.parked, 1) }
        }
        guard let previous = demoTime else { return }
        let time = previous + seconds
        if time >= Self.duration { reset(); return }
        demoTime = time
        func crossed(_ mark: Double) -> Bool { previous < mark && time >= mark }
        if crossed(2.4) { setIndicator(.left, true) }
        if crossed(6.4) { setIndicator(.left, false); setIndicator(.right, true) }
        if crossed(10.4) { setIndicator(.right, false) }
        if crossed(10.6) { send(.lowBeam, 0); send(.highBeam, 1) }
        if crossed(12.6) { send(.highBeam, 0) }
        if crossed(13) { media(.music, true) }
        if crossed(18) { media(.incoming, true) }
        if crossed(22) { media(.incoming, false); media(.music, false); send(.gear, TFTGear.x2.rawValue) }
        if crossed(31) { send(.brake, 1); send(.recovery, 1) }
        simulate(toward: 100, seconds: min(time, 31) - max(previous, 0.6))
        simulate(toward: 0, seconds: time - max(previous, 31))
    }

    private func simulate(toward target: Double, seconds: Double) {
        guard seconds > 0 else { return }
        drive.advance(toward: target, seconds: seconds, recovery: isOn(.recovery),
                      maxPower: value(.maxPower), maxRecovery: value(.maxRecovery))
        sendSpeed(Int((drive.speed * 10).rounded()))
        send(.power, drive.watts)
    }
}
