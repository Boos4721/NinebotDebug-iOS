import Foundation
import CryptoKit

enum NinebotModelProfile: String, CaseIterable, Identifiable {
    case mzmix2024 = "MZMIX2024"
    case mz3 = "MZ3 30"
    case fz330 = "FZ330"
    case fz3110 = "Fz3 110"
    case mmax2 = "Mmax2 110P"
    case mmax110Mk2 = "MMax110MK2"
    case mzmix25 = "MZ MIX 25"
    case mzmax2025 = "MzMAX 2025"
    case f2z = "F2z 110"
    case f2zMax = "F2z 110 Max"
    case cz90 = "Cz90"
    case nzmix = "NZMIX"
    case f90m = "F90M / 老款 FZMix"
    case genericTFT = "通用 TFT"

    var id: String { rawValue }
    // Older catalogs and caches use the original profile key.
    var displayName: String { self == .genericTFT ? "TFT 2.5.15" : rawValue }

    static func suggested(for serial: String?) -> Self? {
        switch NinebotModelCatalog.suggestedFirmwareProfile(serial) {
        case "MZMIX2024": return .mzmix2024
        case "MZ3 30": return .mz3
        case "FZ330": return .fz330
        case "Fz3 110": return .fz3110
        case "Mmax2 110P": return .mmax2
        case "MMax110MK2": return .mmax110Mk2
        case "MZ MIX 25": return .mzmix25
        case "MzMAX 2025": return .mzmax2025
        case "F2z 110": return .f2z
        case "F2z 110 Max": return .f2zMax
        case "Cz90": return .cz90
        default: return nil
        }
    }

    var disFirmware: [String] { FirmwareAssetCatalog.bundled.items(for: self, kind: .dis).map(\.fileName) }
    var tftFirmware: [String] { FirmwareAssetCatalog.bundled.items(for: self, kind: .tft).map(\.fileName) }

    var usesMZ3TFTPayload: Bool { self == .fz330 || self == .fz3110 }
    var hasThrottleDiagnostics: Bool { self == .mzmix2024 }
}

struct TFTWifiInfo: Equatable {
    let ssid: String
    let password: String
    let host: String

    var hasCredentials: Bool { !ssid.isEmpty && password.count >= 8 }
}

struct BFGSnapshot: Equatable {
    let profile: UInt8
    let charge: UInt8
    let reportedCapacityMAh: UInt16
    let displayVoltageConfig: UInt16?

    // BFG voltage codes are zero-based. The DIS configuration starts at one.
    private static let voltages = [72, 60, 48]
    private static let capacities = [20000, 10500, 18000, 36000, 10500, 26000, 14000, 38000,
                                     13000, 22000, 39000, 45000, 46000, 55000, 52000, 18000]

    var chargePercent: Int? { charge <= 100 ? Int(charge) : nil }
    var nominalVoltage: Int? {
        let code = Int(profile & 0x0F)
        return Self.voltages.indices.contains(code) ? Self.voltages[code] : nil
    }
    var nominalCapacityMAh: Int? {
        guard nominalVoltage != nil else { return nil }
        // The 48 V variant of capacity slot 5 uses 24.5 Ah, not the usual 26 Ah.
        return profile == 0x52 ? 24500 : Self.capacities[Int(profile >> 4)]
    }
    var displayVoltage: Int? {
        guard let displayVoltageConfig else { return nil }
        let index = Int(displayVoltageConfig & 0x0F) - 1
        return Self.voltages.indices.contains(index) ? Self.voltages[index] : nil
    }
    var voltageMismatch: Bool {
        guard let nominalVoltage, let displayVoltage else { return false }
        return nominalVoltage != displayVoltage
    }
}

enum BFGRegister: UInt8, CaseIterable {
    case profile = 0x00, charge = 0x02, capacity = 0x1C, displayVoltage = 0x92

    private var module: UInt8 { self == .displayVoltage ? 0x01 : 0x10 }
    private var length: UInt8 { self == .profile || self == .charge ? 1 : 2 }
    var request: Data { Data([0x5A, 0xA5, 1, 0x3E, module, 0x01, rawValue, length]) }

    func value(from frame: Data) -> UInt16? {
        let bytes = Data(frame)
        guard bytes.count >= 7 + Int(length), bytes.count <= 9,
              bytes.prefix(7) == Data([0x5A, 0xA5, UInt8(bytes.count - 7), module, 0x3E, 0x04, rawValue]) else { return nil }
        // Some meters return a full word for single-byte reads.
        return length == 1 ? UInt16(bytes[7]) : u16(bytes, 7)
    }
}

struct RGBColorValue: Equatable {
    var red: Int
    var green: Int
    var blue: Int

    init(red: Int, green: Int, blue: Int) {
        precondition([red, green, blue].allSatisfy { (0...255).contains($0) })
        self.red = red; self.green = green; self.blue = blue
    }

    static let pBreathDefault = Self(red: 255, green: 105, blue: 180)
}

enum PBreathProtocol {
    static let index: UInt8 = 0xF0
    static let readRequest = frame([])
    static let resetRequest = frame([0, 0, 0, 0])

    static func setRequest(_ color: RGBColorValue) -> Data {
        frame([UInt8(color.red), UInt8(color.green), UInt8(color.blue), 0xA5])
    }

    static func parse(_ data: Data) -> RGBColorValue? {
        guard data.count == 11, Array(data.prefix(7)) == [0x5A, 0xA5, 4, 1, 0x3E, 0x71, index], data[10] == 0xA5 else { return nil }
        return RGBColorValue(red: Int(data[7]), green: Int(data[8]), blue: Int(data[9]))
    }

    private static func frame(_ payload: [UInt8]) -> Data { Data([0x5A, 0xA5, UInt8(payload.count), 0x3E, 1, 0x70, index] + payload) }
}

enum FirmwareKind: String, Codable, Hashable { case tft, dis }

struct ReleaseFirmware: Identifiable, Hashable {
    let fileName: String
    let sha256: String
    let size: Int
    let displayName: String
    let note: String?
    let downloadURL: URL
    let kind: FirmwareKind
    let profiles: [String]
    let isEncrypted: Bool

    var id: String { fileName }

    init(fileName: String, sha256: String, size: Int, displayName: String, note: String?,
         downloadURL: URL? = nil, kind: FirmwareKind = .tft, profiles: [String] = [], isEncrypted: Bool = false) {
        self.fileName = fileName; self.sha256 = sha256; self.size = size; self.displayName = displayName; self.note = note
        self.downloadURL = downloadURL ?? FirmwareAssetCatalog.releaseBaseURL.appendingPathComponent(fileName)
        self.kind = kind; self.profiles = profiles; self.isEncrypted = isEncrypted
    }

    func validate(_ data: Data) throws {
        guard data.count == size, SHA256.hash(data: data).hexString == sha256 else {
            throw NinebotError.firmware("固件大小或 SHA-256 校验失败：\(fileName)")
        }
    }
}

enum FirmwareAssetCatalog {
    static let repositoryRawURL = URL(string: "https://raw.githubusercontent.com/Boos4721/NinebotDebug-iOS/main/")!
    static let manifestURL = repositoryRawURL.appendingPathComponent("package_firmware.json")
    static let repositoryPageURL = URL(string: "https://github.com/Boos4721/NinebotDebug-iOS/tree/main/FirmwareAssets")!
    static let releasePageURL = URL(string: "https://github.com/Boos4721/NinebotDebug-iOS/releases/latest")!
    static let releaseBaseURL = releasePageURL.appendingPathComponent("download")
    static let ipaURL = releaseBaseURL.appendingPathComponent("NinebotDebug-iOS-unsigned.ipa")
    static let appBundle = Bundle(for: FirmwareBundleMarker.self)
    static let bundled: FirmwareManifest = {
        guard let url = appBundle.url(forResource: "package_firmware", withExtension: "json"),
              let data = try? Data(contentsOf: url), let manifest = try? FirmwareManifest.parse(data) else {
            return FirmwareManifest(revision: "本地清单不可用", firmware: [], configuration: RemoteConfiguration(iosUpdate: nil))
        }
        return manifest
    }()
    static var all: [ReleaseFirmware] { bundled.firmware }
    static func item(named name: String) -> ReleaseFirmware? { all.first { $0.fileName == name } }
}

private final class FirmwareBundleMarker: NSObject {}

enum LightingProtocol {
    static let parking = 0, running = 1
    static let solid = 0, strobe = 1, breathing = 2, alternating = 3, rainbow = 4
    static let index: UInt8 = 0xF1

    struct State: Equatable {
        var zone: Int
        var mode: Int
        var red: Int
        var green: Int
        var blue: Int
        var secondRed: Int
        var secondGreen: Int
        var secondBlue: Int
        var strobeHz: Int

        init(zone: Int, mode: Int, red: Int, green: Int, blue: Int, secondRed: Int? = nil, secondGreen: Int? = nil, secondBlue: Int? = nil, strobeHz: Int = 4) {
            precondition((0...1).contains(zone) && (0...4).contains(mode) && (1...10).contains(strobeHz))
            let channels = [red, green, blue, secondRed ?? red, secondGreen ?? green, secondBlue ?? blue]
            precondition(channels.allSatisfy { (0...255).contains($0) })
            self.zone = zone; self.mode = mode; self.red = red; self.green = green; self.blue = blue
            self.secondRed = secondRed ?? red; self.secondGreen = secondGreen ?? green; self.secondBlue = secondBlue ?? blue; self.strobeHz = strobeHz
        }
        static func defaults(_ zone: Int) -> Self {
            zone == parking ? .init(zone: zone, mode: breathing, red: 255, green: 105, blue: 180, secondRed: 0, secondGreen: 215, secondBlue: 255) : .init(zone: zone, mode: solid, red: 135, green: 206, blue: 250, secondRed: 255, secondGreen: 79, secondBlue: 216)
        }
    }

    static func packMode(_ mode: Int, _ hz: Int) -> UInt8 { UInt8(mode | ((hz - 1) << 3)) }
    static func unpack(_ value: UInt8) -> (mode: Int, hz: Int)? {
        let mode = Int(value & 7), hz = Int((value >> 3) & 15) + 1
        return value & 0x80 == 0 && mode <= rainbow && hz <= 10 ? (mode, hz) : nil
    }
    static func request(_ states: [State]) -> Data {
        let park = states.first { $0.zone == parking } ?? .defaults(parking)
        let move = states.first { $0.zone == running } ?? .defaults(running)
        var bytes: [UInt8] = [4, packMode(park.mode, park.strobeHz)]
        bytes += [park.red, park.green, park.blue, park.secondRed, park.secondGreen, park.secondBlue].map(UInt8.init)
        bytes.append(packMode(move.mode, move.strobeHz))
        bytes += [move.red, move.green, move.blue, move.secondRed, move.secondGreen, move.secondBlue, 0xA5].map(UInt8.init)
        return frame(index: index, payload: bytes)
    }
    static func readRequest() -> Data { frame(index: index, payload: []) }
    static func isReply(_ frame: Data) -> Bool {
        guard frame.count == 23, Array(frame.prefix(8)) == [0x5A, 0xA5, 16, 1, 0x3E, 0x71, index, 4], frame[22] == 0xA5 else { return false }
        return unpack(frame[8]) != nil && unpack(frame[15]) != nil
    }
    static func parse(_ frame: Data) -> [State]? {
        guard isReply(frame), let p = unpack(frame[8]), let r = unpack(frame[15]) else { return nil }
        return [State(zone: parking, mode: p.mode, red: Int(frame[9]), green: Int(frame[10]), blue: Int(frame[11]), secondRed: Int(frame[12]), secondGreen: Int(frame[13]), secondBlue: Int(frame[14]), strobeHz: p.hz), State(zone: running, mode: r.mode, red: Int(frame[16]), green: Int(frame[17]), blue: Int(frame[18]), secondRed: Int(frame[19]), secondGreen: Int(frame[20]), secondBlue: Int(frame[21]), strobeHz: r.hz)]
    }
    private static func frame(index: UInt8, payload: [UInt8]) -> Data { Data([0x5A, 0xA5, UInt8(payload.count), 0x3E, 1, 0x70, index] + payload) }
}

struct PowerDiagnosticSample: Equatable {
    let status: UInt8; let normalized: Int16; let raw: Int16; let divisor: Int16; let tick: UInt32
    var normalizedValid: Bool { status & 1 != 0 }; var rawValid: Bool { status & 2 != 0 }; var divisorValid: Bool { status & 4 != 0 }
}

enum PowerDiagnosticProtocol {
    static let request = Data([0x5A, 0xA5, 0, 0x3E, 1, 0x70, 0xF4])
    static func parse(_ data: Data) -> PowerDiagnosticSample? {
        guard data.count == 20, Array(data.prefix(8)) == [0x5A, 0xA5, 13, 1, 0x3E, 0x71, 0xF4, 1], data[19] == 0xA5 else { return nil }
        let flags = data[8]
        guard flags & 0xF8 == 0, flags & 1 == 0 || flags & 6 == 6 else { return nil }
        return .init(status: flags, normalized: Int16(bitPattern: u16(data, 9)), raw: Int16(bitPattern: u16(data, 11)), divisor: Int16(bitPattern: u16(data, 13)), tick: u32(data, 15))
    }
}

enum DisplayCapProtocol {
    static let request = Data([0x5A, 0xA5, 0, 0x3E, 1, 0x70, 0xF7])
    static func set(_ enabled: Bool) -> Data { Data([0x5A, 0xA5, 3, 0x3E, 1, 0x70, 0xF7, 2, enabled ? 1 : 0, 0xA5]) }
    static func parse(_ data: Data) -> Bool? {
        guard data.count == 10, Array(data.prefix(7)) == [0x5A, 0xA5, 3, 1, 0x3E, 0x71, 0xF7], data[7] == 2, data[8] <= 1, data[9] == 25 else { return nil }
        return data[8] == 1
    }
}

struct PowerPeakSettings: Equatable {
    var enabled: Bool
    var thresholdPercent: Int
    var mode: Int
    var red: Int
    var green: Int
    var blue: Int
    var secondRed: Int
    var secondGreen: Int
    var secondBlue: Int
    var strobeHz: Int

    init(enabled: Bool, thresholdPercent: Int, mode: Int = LightingProtocol.strobe, red: Int, green: Int, blue: Int, secondRed: Int? = nil, secondGreen: Int? = nil, secondBlue: Int? = nil, strobeHz: Int = 4) {
        let colors = [red, green, blue, secondRed ?? red, secondGreen ?? green, secondBlue ?? blue]
        precondition((0...100).contains(thresholdPercent) && (LightingProtocol.solid...LightingProtocol.rainbow).contains(mode))
        precondition((1...10).contains(strobeHz) && colors.allSatisfy { (0...255).contains($0) })
        self.enabled = enabled; self.thresholdPercent = thresholdPercent; self.mode = mode
        self.red = red; self.green = green; self.blue = blue
        self.secondRed = secondRed ?? red; self.secondGreen = secondGreen ?? green; self.secondBlue = secondBlue ?? blue
        self.strobeHz = strobeHz
    }

    static let defaults = Self(enabled: false, thresholdPercent: 50, red: 255, green: 105, blue: 180, secondRed: 0, secondGreen: 215, secondBlue: 255)
}

struct PowerPeakSnapshot: Equatable {
    let settings: PowerPeakSettings
    let flags: UInt8
    let raw: Int16
    let peak: Int16
    let percent: Int
    let tick: UInt32
}

enum PowerPeakProtocol {
    static let index: UInt8 = 0xF5
    private static let rawValid: UInt8 = 1
    private static let peakValid: UInt8 = 2
    private static let thresholdMet: UInt8 = 4
    private static let sampled: UInt8 = 8

    static let readRequest = frame([])
    static let clearRequest = frame(Array(repeating: 0, count: 8))

    static func setRequest(_ value: PowerPeakSettings) -> Data {
        frame([3, value.enabled ? 1 : 0, UInt8(value.thresholdPercent), LightingProtocol.packMode(value.mode, value.strobeHz),
               UInt8(value.red), UInt8(value.green), UInt8(value.blue), UInt8(value.secondRed), UInt8(value.secondGreen), UInt8(value.secondBlue), 0xA5])
    }

    static func parse(_ data: Data) -> PowerPeakSnapshot? {
        guard data.count == 28, Array(data.prefix(8)) == [0x5A, 0xA5, 21, 1, 0x3E, 0x71, index, 3],
              data[8] <= 1, data[9] <= 100, let mode = LightingProtocol.unpack(data[10]),
              data[17] & 0xF0 == 0, data[22] <= 100, data[27] == 0xA5 else { return nil }
        let flags = data[17], raw = Int16(bitPattern: u16(data, 18)), peakValue = u16(data, 20)
        guard peakValue <= 32767, ((flags & peakValid) != 0) == (peakValue > 0),
              (flags & sampled != 0 || (flags == 0 && raw == 0 && peakValue == 0 && data[22] == 0 && u32(data, 23) == 0)),
              (flags & rawValid != 0 || raw == 0), (flags & rawValid == 0 || raw <= Int16(peakValue)) else { return nil }
        let expectedPercent = flags & rawValid != 0 && raw > 0 && peakValue > 0 ? Int(raw) * 100 / Int(peakValue) : 0
        let met = data[8] == 1 && flags & rawValid != 0 && raw > 0 && peakValue > 0 && Int(raw) * 100 > Int(data[9]) * Int(peakValue)
        guard Int(data[22]) == expectedPercent, (flags & thresholdMet != 0) == met else { return nil }
        let settings = PowerPeakSettings(enabled: data[8] == 1, thresholdPercent: Int(data[9]), mode: mode.mode,
                                         red: Int(data[11]), green: Int(data[12]), blue: Int(data[13]),
                                         secondRed: Int(data[14]), secondGreen: Int(data[15]), secondBlue: Int(data[16]), strobeHz: mode.hz)
        return PowerPeakSnapshot(settings: settings, flags: flags, raw: raw, peak: Int16(peakValue), percent: Int(data[22]), tick: u32(data, 23))
    }

    private static func frame(_ payload: [UInt8]) -> Data { Data([0x5A, 0xA5, UInt8(payload.count), 0x3E, 1, 0x70, index] + payload) }
}

struct ThrottleSettings: Equatable {
    var enabled: Bool
    var thresholdPercent: Int
    var source: Int
    var red: Int
    var green: Int
    var blue: Int
    var releasedRaw: Int
    var fullThrottleRaw: Int

    init(enabled: Bool, thresholdPercent: Int, source: Int, red: Int, green: Int, blue: Int, releasedRaw: Int, fullThrottleRaw: Int) {
        let maximum = source == 0 ? 255 : 65535
        precondition((0...100).contains(thresholdPercent) && (0...2).contains(source))
        precondition([red, green, blue].allSatisfy { (0...255).contains($0) })
        precondition((0...maximum).contains(releasedRaw) && (0...maximum).contains(fullThrottleRaw))
        precondition(!enabled || releasedRaw != fullThrottleRaw)
        self.enabled = enabled; self.thresholdPercent = thresholdPercent; self.source = source
        self.red = red; self.green = green; self.blue = blue; self.releasedRaw = releasedRaw; self.fullThrottleRaw = fullThrottleRaw
    }
}

struct ThrottleInputs: Equatable {
    let validMask: UInt8
    let mcuHandle: Int
    let localHandleAD: Int
    let vcuCANHandleAD: Int
    let vcu5VAD: Int

    func isValid(source: Int) -> Bool { (0...3).contains(source) && validMask & (1 << source) != 0 }
    func value(source: Int) -> Int? {
        guard isValid(source: source) else { return nil }
        switch source { case 0: return mcuHandle; case 1: return localHandleAD; case 2: return vcuCANHandleAD; default: return nil }
    }
}

enum ThrottleLightingProtocol {
    static let settingsIndex: UInt8 = 0xF2
    static let inputsIndex: UInt8 = 0xF3
    static let marker: UInt8 = 0xA5

    static let readSettingsRequest = frame(settingsIndex, [])
    static let resetSettingsRequest = frame(settingsIndex, Array(repeating: 0, count: 12))
    static let readInputsRequest = frame(inputsIndex, [])

    static func setRequest(_ settings: ThrottleSettings) -> Data {
        frame(settingsIndex, [1, settings.enabled ? 1 : 0, UInt8(settings.thresholdPercent), UInt8(settings.source),
                              UInt8(settings.red), UInt8(settings.green), UInt8(settings.blue),
                              UInt8(settings.releasedRaw & 0xFF), UInt8((settings.releasedRaw >> 8) & 0xFF),
                              UInt8(settings.fullThrottleRaw & 0xFF), UInt8((settings.fullThrottleRaw >> 8) & 0xFF), marker])
    }

    static func parseSettings(_ data: Data) -> ThrottleSettings? {
        guard valid(data, index: settingsIndex, payloadLength: 12), data[7] == 1, data[8] <= 1, data[9] <= 100,
              data[10] <= 2, data[18] == marker else { return nil }
        let released = Int(u16(data, 14)), full = Int(u16(data, 16))
        guard data[10] != 0 || released <= 255 && full <= 255, data[8] == 0 || released != full else { return nil }
        return ThrottleSettings(enabled: data[8] == 1, thresholdPercent: Int(data[9]), source: Int(data[10]),
                                red: Int(data[11]), green: Int(data[12]), blue: Int(data[13]),
                                releasedRaw: released, fullThrottleRaw: full)
    }

    static func parseInputs(_ data: Data) -> ThrottleInputs? {
        guard valid(data, index: inputsIndex, payloadLength: 10), data[7] == 1, data[8] & 0xF0 == 0, data[16] == marker else { return nil }
        let mask = data[8]
        guard mask & 1 == 0 || data[9] <= 255 else { return nil }
        return ThrottleInputs(validMask: mask, mcuHandle: Int(data[9]), localHandleAD: Int(u16(data, 10)),
                              vcuCANHandleAD: Int(u16(data, 12)), vcu5VAD: Int(u16(data, 14)))
    }

    private static func valid(_ data: Data, index: UInt8, payloadLength: Int) -> Bool {
        data.count == payloadLength + 7 && Array(data.prefix(7)) == [0x5A, 0xA5, UInt8(payloadLength), 1, 0x3E, 0x71, index]
    }
    private static func frame(_ index: UInt8, _ payload: [UInt8]) -> Data { Data([0x5A, 0xA5, UInt8(payload.count), 0x3E, 1, 0x70, index] + payload) }
}

private func u16(_ data: Data, _ offset: Int) -> UInt16 { UInt16(data[offset]) | UInt16(data[offset + 1]) << 8 }
private func u32(_ data: Data, _ offset: Int) -> UInt32 { UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24 }
extension Digest { var hexString: String { map { String(format: "%02x", $0) }.joined() } }
