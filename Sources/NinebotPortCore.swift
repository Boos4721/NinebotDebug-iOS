import Foundation
import CryptoKit

enum NinebotModelProfile: String, CaseIterable, Identifiable {
    case mzmix2024 = "MZMIX2024"
    case mz3 = "MZ3 30"
    case fz330 = "FZ330"
    case fz3110 = "Fz3 110"
    case mmax2 = "Mmax2 110P"
    case mzmix25 = "MZ MIX 25"
    case mzmax2025 = "MzMAX 2025"
    case f2z = "F2z 110"
    case f2zMax = "F2z 110 Max"
    case cz90 = "Cz90"
    case nzmix = "NZMIX"
    case f90m = "F90M / 老款 FZMix"
    case genericTFT = "通用 TFT"

    var id: String { rawValue }

    static func suggested(for serial: String?) -> Self? {
        switch NinebotModelCatalog.suggestedFirmwareProfile(serial) {
        case "MZMIX2024": return .mzmix2024
        case "MZ3 30": return .mz3
        case "FZ330": return .fz330
        case "Fz3 110": return .fz3110
        case "Mmax2 110P": return .mmax2
        case "MZ MIX 25": return .mzmix25
        case "MzMAX 2025": return .mzmax2025
        case "F2z 110": return .f2z
        case "F2z 110 Max": return .f2zMax
        case "Cz90": return .cz90
        default: return nil
        }
    }

    var disFirmware: [String] {
        switch self {
        case .mzmix2024: return [
            "DIS_WMDLB25FKA0960_v601_blueEncrypt.bin",
            "DIS_WMDLB25FKA0960_v601_speed.bin",
            "DIS_WMDLB25FKA0960_v601_time_voltage_v1_blueEncrypt.bin",
            "DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin",
            "DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v1_blueEncrypt.bin",
            "DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v2_index33_blueEncrypt.bin",
            "DIS_v601_v4_Lighting_BLE_v7_blueEncrypt.bin",
            "DIS_v601_v4_Lighting_BLE_v8_Alternating_blueEncrypt.bin",
            "DIS_v601_v4_Lighting_BLE_v9_Rainbow_blueEncrypt.bin",
            "DIS_v601_v4_Lighting_BLE_v10_Rainbow_Strobe_blueEncrypt.bin",
            "DIS_v601_v4_Lighting_BLE_v12_DisplayFix_blueEncrypt.bin"
        ]
        case .mz3: return ["MZ3_30_original.bin", "MZ3_30_speed.bin", "MZ3_30_speed_toggle.bin"]
        case .fz330: return ["FZ330_DIS_61358_stock.bin", "FZ330_DIS_61358_speed_v4.bin"]
        case .fz3110: return ["FZ3_110_DIS_v14_1_11_stock.bin", "FZ3_110_DIS_v14_1_11_speed.bin"]
        case .mmax2: return ["MMAX2_110P_stock.bin", "MMAX2_110P_speed.bin"]
        case .mzmix25: return ["MZMIX25_stock.bin", "MZMIX25_speed.bin"]
        case .mzmax2025: return ["MZMIX25_stock.bin", "MZMAX2025_DIS_candidate.bin"]
        case .f2z: return ["F2Z_DIS_v865_stock.bin", "F2Z_DIS_v865_25.bin", "F2Z_DIS_v865_rescue.bin"]
        case .f2zMax: return ["F2Z_110MAX_DIS_2401_stock.bin", "F2Z_110MAX_DIS_2401_speed.bin"]
        case .cz90: return ["CZ90_DIS_v1323_stock.bin", "CZ90_DIS_v1323_speed.bin"]
        case .nzmix: return ["NZMIX_DIS_v318_stock.bin", "NZMIX_DIS_v314_displayv4.bin"]
        case .f90m: return ["F90M_DIS_v2_5_11_speed.bin"]
        case .genericTFT: return []
        }
    }

    var tftFirmware: [String] {
        switch self {
        case .mzmix2024: return ["TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin", "TFT_Z019CYX25E8C8297_v341_power_panel_v17_blueEncrypt.bin"]
        case .mz3, .fz330, .fz3110, .mzmax2025: return ["MZ3_30_TFT_v607_stock.bin", "MZ3_30_TFT_v607_egg.bin"]
        case .f2z: return []
        case .f2zMax: return ["F2Z_110MAX_TFT_v342.bin"]
        case .mmax2, .mzmix25, .cz90, .nzmix, .f90m: return []
        case .genericTFT: return ["tft_2.5.15_firmware.bin"]
        }
    }

    var usesMZ3TFTPayload: Bool { self == .fz330 || self == .fz3110 }
    var hasThrottleDiagnostics: Bool { self == .mzmix2024 }
}

struct TFTWifiInfo: Equatable {
    let ssid: String
    let password: String
    let host: String

    var hasCredentials: Bool { !ssid.isEmpty && password.count >= 8 }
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

struct ReleaseFirmware: Identifiable, Hashable {
    let fileName: String
    let sha256: String
    let size: Int
    let displayName: String
    let note: String?

    var id: String { fileName }
    var downloadURL: URL { FirmwareAssetCatalog.releaseBaseURL.appendingPathComponent(fileName) }

    func validate(_ data: Data) throws {
        guard data.count == size, SHA256.hash(data: data).hexString == sha256 else {
            throw NinebotError.firmware("固件大小或 SHA-256 校验失败：\(fileName)")
        }
    }
}

enum FirmwareAssetCatalog {
    static let releaseTag = "ios-v2.8.7"
    static let releasePageURL = URL(string: "https://github.com/Boos4721/NinebotDebug-iOS/releases/tag/\(releaseTag)")!
    static let releaseBaseURL = URL(string: "https://github.com/Boos4721/NinebotDebug-iOS/releases/download/\(releaseTag)")!
    static let all: [ReleaseFirmware] = [
        item("CZ90_DIS_v1323_speed.bin", "657e0498c52c3b9372eb41b84afc8543b04ec82545c63aaaa23d6df0c9bae927", 438024, "Cz90 显示解锁", "第三方上传固件"),
        item("CZ90_DIS_v1323_stock.bin", "9d214c1871fc2f4217e8e72eb7333d0ec6d1dfb6f70e89661e22c0fe2106c88d", 438024, "Cz90 原厂恢复"),
        item("DIS_WMDLB25FKA0960_v601_blueEncrypt.bin", "7b1fe3e991e46bd17ae0f5bfd817efcaa00b94a4c895b58752c1e3742321e6f5", 385024, "MZMIX2024 原厂"),
        item("DIS_WMDLB25FKA0960_v601_speed.bin", "896707acff852ba2c8902ad6c9b424690130e72b3b2f5094ea0f0b3939b99973", 385024, "MZMIX2024 速度显示"),
        item("DIS_WMDLB25FKA0960_v601_time_voltage_v1_blueEncrypt.bin", "406b2d3bc67ca73159d2308975d3db827d80671427859fbf133c3147034d803a", 385024, "MZMIX2024 时间与电压 v1"),
        item("DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin", "9374be930b5c176270a3c2e0001a9fbfe8b1ac5095c890a1db170822beaf23e5", 385024, "MZMIX2024 时间与电压 v2"),
        item("DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v1_blueEncrypt.bin", "aa3f4c55aab061a9b5f76fc685369572c4e5a19d352325501c93997c66763260", 385024, "MZMIX2024 全屏显示与电压 v1"),
        item("DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v2_index33_blueEncrypt.bin", "eefcb3c7a4a13f295e041a79b0ff09ac0cc434e37a0f8db7102446c5ae1c74dc", 385024, "MZMIX2024 全屏显示与电压 v2"),
        item("DIS_v601_v4_Lighting_BLE_v10_Rainbow_Strobe_blueEncrypt.bin", "8518e04999eacaa852b7494fbae94b948fd790732d08d906cc55e93daf0dbeca", 392968, "灯效固件 v10"),
        item("DIS_v601_v4_Lighting_BLE_v12_DisplayFix_blueEncrypt.bin", "7478532c51c43a8bd57964f1f51de03bf58fbbbdc72ef06936a63b15ad061f46", 392968, "灯效 v12 与显示修复"),
        item("DIS_v601_v4_Lighting_BLE_v7_blueEncrypt.bin", "86c6906a5bc358d158902eb5a68ec6f907bdede15a8ec4c1679dd892b9a1691f", 392968, "灯效固件 v7"),
        item("DIS_v601_v4_Lighting_BLE_v8_Alternating_blueEncrypt.bin", "ccf928b2641a2a0330bafdad909f0f5f8396ee6350fe00b8e1d8574ecbc5c5d7", 392968, "灯效固件 v8"),
        item("DIS_v601_v4_Lighting_BLE_v9_Rainbow_blueEncrypt.bin", "d568492960b319e03029b80f1828e8133211421801ec52fa6665608f190d8796", 392968, "灯效固件 v9"),
        item("F2Z_110MAX_DIS_2401_speed.bin", "30f8b20f906e0fbe3b8988970099cb7aa4873ebe4c53358f57671ee8e0fb37e0", 423320, "F2z 110 Max 速度显示"),
        item("F2Z_110MAX_DIS_2401_stock.bin", "d75f06bab03a5d5c774066b00f5dfb3878c66dee5dfe8e1d795459dbad4740f2", 423320, "F2z 110 Max 原厂恢复"),
        item("F2Z_110MAX_TFT_v342.bin", "65973f1858607d63f0a0f2e98580fcb1f835e1afc5280c5bcfcae788775acfc1", 1791552, "F2z TFT v342"),
        item("F2Z_DIS_v865_25.bin", "8ada27246f41818f41cc9333c0eff4798119b578fa7abb0e6c61165f21861672", 412840, "F2z 110 25 显示修复"),
        item("F2Z_DIS_v865_rescue.bin", "3737f0a709b95820035c4f44ec458784eaab8545e5068dded0aa653a5baf72c9", 412840, "F2z 110 兼容恢复"),
        item("F2Z_DIS_v865_stock.bin", "67550fb0783ce6d202b0437d656d4a0c5049b34d567785166303061c66bea9d4", 412840, "F2z 110 原厂恢复"),
        item("F90M_DIS_v2_5_11_speed.bin", "a55c25797249abb41282b1095c1d096d46562d8d8e8e663c3e4d99c56ea9a12c", 103688, "F90M 速度显示", "第三方上传；无原厂包，尚未实车验证"),
        item("FZ330_DIS_61358_speed_v4.bin", "911364703f9833233b3b25f21ce02428cae53942d85f029fe1f1bcb85bf0f7f0", 404728, "FZ330 速度显示"),
        item("FZ330_DIS_61358_stock.bin", "87b9c481a582a1d8f7ee98728470778fda569b98ef75d44415e075ffdbc2d86d", 404728, "FZ330 原厂恢复"),
        item("FZ3_110_DIS_v14_1_11_speed.bin", "50e9ca9994b63bfc79838fe1b64b61970be5cf5f5dddf9264849f0616ccc720e", 412776, "Fz3 110 速度显示"),
        item("FZ3_110_DIS_v14_1_11_stock.bin", "6517df9504977b51fd071415f57978ce337fef766abdae7f0cdf4d25277c25d4", 412776, "Fz3 110 原厂恢复"),
        item("MMAX2_110P_speed.bin", "0e463517e5e06d547525681e459807b21bc81496dd5c38d7d322e5e330a82641", 431312, "Mmax2 110P 速度显示"),
        item("MMAX2_110P_stock.bin", "412b037f2ddc043316cfb90625535be7cca685c630ff4b65d0d29f38c536d28c", 431312, "Mmax2 110P 原厂恢复"),
        item("MZ3_30_TFT_v607_egg.bin", "7f2810f16761186f21523a213d3c5a3bdf3430c1408f0dd57ff5a4ada0223d93", 3891272, "MZ3 TFT v607 彩蛋功能"),
        item("MZ3_30_TFT_v607_stock.bin", "3b5a729d2f7977b278bd0588fa9f93934cd593255ccc00df68ff369f127c4034", 4019008, "MZ3 TFT v607 原厂恢复"),
        item("MZ3_30_original.bin", "05ce8df3d7e987291254e627da1e5dcac31f27fdbb03bb125ce5d23c099cd1ac", 418104, "MZ3 30 原厂恢复"),
        item("MZ3_30_speed.bin", "120cae28f60ea52fcf0f595800867916f84127822aebfc741eb09438649a6d24", 418104, "MZ3 30 速度显示"),
        item("MZ3_30_speed_toggle.bin", "2525ee29e400560ed312f5c793b0e392b3385cfd13959441069f72be44a22919", 418160, "MZ3 30 可控速度显示"),
        item("MZMIX25_speed.bin", "c0023c8fbddc0ad9cc258203511becc8228633adf437f8a322c0b1369bc519bc", 412736, "MZ MIX 25 速度显示"),
        item("MZMIX25_stock.bin", "10c06f9fb2fafeeefa9d6b5b5f2a23a571afa5b0392d961de9343c7299b835fe", 412736, "MZ MIX 25 原厂恢复"),
        item("MZMAX2025_DIS_candidate.bin", "1193810dc6e84fab9ebcdbff7bb91c771389c7f80ccad8a0d03e89953274480b", 412736, "MZMAX2025 候选固件", "第三方候选；非完整解锁固件"),
        item("NZMIX_DIS_v314_displayv4.bin", "d074a84e0ce663bb2f620964222ac7c4d69b177df6d53a136374b70f42503d67", 102408, "NZMIX displayv4", "第三方上传；格式及板卡兼容性未验证"),
        item("NZMIX_DIS_v318_stock.bin", "1e38af0528ecd3727ba160701afa93f089bee0ffbb3f7b97a86c382d15760cd5", 102408, "NZMIX 原厂包", "第三方上传；格式及板卡兼容性未验证"),
        item("TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin", "6610f143cc2c11b0ede7815db923e775f0751aea42653995b7eb063c02583bfa", 1791280, "TFT Z019CYX25E8C8297 v341 原厂"),
        item("TFT_Z019CYX25E8C8297_v341_power_panel_v17_blueEncrypt.bin", "5d0d1864988425474c3e712601915f7e7b07e0c43cdfce8267c58a31862a8310", 1796400, "MZMIX2024 TFT 电压·电流·功率 v17", "模拟测试通过；实车通信与电流精度未验证"),
        item("tft_2.5.15_firmware.bin", "e4fe099ca788b1b90da9910602695ac3bbfdcb0723e3e00ea5c1bb0b50cc4be2", 4116326, "通用 TFT v2.5.15 · 小米主题", "来源于用户提供的 OTA 包；属于通用 TFT 资源，实际板卡兼容性仍需验证")
    ]

    static func item(named name: String) -> ReleaseFirmware? { all.first { $0.fileName == name } }
    private static func item(_ name: String, _ hash: String, _ size: Int, _ label: String, _ note: String? = nil) -> ReleaseFirmware {
        ReleaseFirmware(fileName: name, sha256: hash, size: size, displayName: label, note: note)
    }
}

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
private extension Digest { var hexString: String { map { String(format: "%02x", $0) }.joined() } }
