import Foundation
import CryptoKit
import CommonCrypto

enum NinebotError: LocalizedError {
    case invalidFrame, invalidLength, authenticationFailed, checksumMismatch
    case unsupportedReadProtocol, notAuthenticated, bluetooth(String), firmware(String)

    var errorDescription: String? {
        switch self {
        case .invalidFrame: return "Ninebot 数据帧无效"
        case .invalidLength: return "数据长度不正确"
        case .authenticationFailed: return "Encryption2 认证失败"
        case .checksumMismatch: return "固件校验失败"
        case .unsupportedReadProtocol: return "当前仪表尚未验证支持 BLE 固件读取；未发送任何读取或写入命令。"
        case .notAuthenticated: return "请先完成车辆认证"
        case .bluetooth(let message), .firmware(let message): return message
        }
    }
}

enum NinebotModelCatalog {
    static let models: [String: [String]] = [
        "2PDE": ["MzMIX 2025"], "2PDA": ["MzMAX 2025", "MMAX2 110P"],
        "0WDA": ["MzMIX 2024"], "2PDD": ["Mz110"], "2VDA": ["MMAX110 Mk2"],
        "1RDA": ["MMAX2 110P"], "1RDF": ["MMAX2 110P EVA"], "N4DE": ["Dz110P"],
        "N4DI": ["Dz110P Mk2"], "1PDB": ["Kz110"], "0KDK": ["F2z110 MAX"],
        "0MDA": ["Cz90"], "26DA": ["Fz1 60"], "36DC": ["FZ330"],
        "36DB": ["Fz3 110"], "3QDB": ["Fz5 110"], "4LDA": ["Mz3 30"],
        "4LDB": ["Mz3 30 闪骑"], "2HDC": ["N3 70c"]
    ]

    static func displayName(_ serial: String?) -> String? {
        guard let serial else { return nil }
        return models[String(serial.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4)).uppercased()]?.joined(separator: " / ")
    }

    static func modelCode(_ serial: String?) -> String? {
        guard let serial, serial.count >= 4 else { return nil }
        let code = String(serial.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4)).uppercased()
        return models[code] == nil ? nil : code
    }

    static func suggestedFirmwareProfile(_ serial: String?) -> String? {
        guard let code = modelCode(serial) else { return nil }
        switch code {
        case "4LDA", "4LDB", "36DC": return code == "36DC" ? "FZ330" : "MZ3 30"
        case "2PDE": return "MZ MIX 25"
        case "1RDA", "1RDF": return "Mmax2 110P"
        case "2VDA": return "MMax110MK2"
        case "0WDA": return "MZMIX2024"
        case "2PDA": return nil // Shared prefix; ask the rider to choose the correct board profile.
        case "0KDK": return "F2z 110 Max"
        case "0MDA": return "Cz90"
        case "36DB": return "Fz3 110"
        default: return nil
        }
    }
}

enum NinebotTEAVariant: Equatable { case tea, xtea }

/// Ninebot's firmware container cipher. Algorithm follows the MIT licensed
/// scooterhacking/NinebotTEA implementation and the source project's TEA code.
struct NinebotTEA {
    static let defaultKey = Data([0xFE,0x80,0x1C,0xB2,0xD1,0xEF,0x41,0xA6,0xA4,0x17,0x31,0xF5,0xA0,0x68,0x24,0xF0])
    var variant: NinebotTEAVariant = .tea
    var key: Data = NinebotTEA.defaultKey

    func decrypt(_ input: Data) throws -> Data {
        guard !input.isEmpty, input.count.isMultiple(of: 8), key.count == 16 else { throw NinebotError.invalidLength }
        var words = (0..<4).map { inputWord(key, $0 * 4) }
        var previous: UInt64 = 0
        var result = Data()
        var processed = 0
        for offset in stride(from: 0, to: input.count, by: 8) {
            if processed == 1024 { words = Self.update(words); processed = 0 }
            let block = UInt64(inputWord(input, offset)) | (UInt64(inputWord(input, offset + 4)) << 32)
            let (lo, hi) = Self.decryptBlock(UInt32(truncatingIfNeeded: block), UInt32(truncatingIfNeeded: block >> 32), words, variant)
            let clear = ((UInt64(hi) << 32) | UInt64(lo)) ^ previous
            appendWord(UInt32(truncatingIfNeeded: clear), to: &result)
            appendWord(UInt32(truncatingIfNeeded: clear >> 32), to: &result)
            previous = block
            processed += 8
        }
        guard result.count >= 4 else { throw NinebotError.invalidLength }
        let body = result.dropLast(4)
        guard checksum(Data(body)) == inputWord(result, result.count - 4) else { throw NinebotError.checksumMismatch }
        return Data(body)
    }

    func encrypt(_ input: Data) -> Data {
        var padded = input
        while !padded.count.isMultiple(of: 4) { padded.append(0) }
        if padded.count.isMultiple(of: 8) { padded.append(contentsOf: [0,0,0,0]) }
        let sum = checksum(padded)
        appendWord(sum, to: &padded)
        var words = (0..<4).map { inputWord(key, $0 * 4) }
        var previous: UInt64 = 0
        var result = Data()
        var processed = 0
        for offset in stride(from: 0, to: padded.count, by: 8) {
            if processed == 1024 { words = Self.update(words); processed = 0 }
            let block = UInt64(inputWord(padded, offset)) | (UInt64(inputWord(padded, offset + 4)) << 32)
            let mixed = block ^ previous
            let (lo, hi) = Self.encryptBlock(UInt32(truncatingIfNeeded: mixed), UInt32(truncatingIfNeeded: mixed >> 32), words, variant)
            let cipher = (UInt64(hi) << 32) | UInt64(lo)
            appendWord(UInt32(truncatingIfNeeded: cipher), to: &result)
            appendWord(UInt32(truncatingIfNeeded: cipher >> 32), to: &result)
            previous = cipher
            processed += 8
        }
        return result
    }

    private static func update(_ words: [UInt32]) -> [UInt32] {
        var bytes = words.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        for i in bytes.indices { bytes[i] = bytes[i] &+ UInt8(i) }
        return (0..<4).map { inputWord(Data(bytes), $0 * 4) }
    }
    private static func encryptBlock(_ y0: UInt32, _ z0: UInt32, _ k: [UInt32], _ variant: NinebotTEAVariant) -> (UInt32, UInt32) {
        var y = y0, z = z0, sum: UInt32 = 0
        for _ in 0..<32 {
            switch variant {
            case .tea:
                sum &+= 0x9E3779B9
                y &+= ((z &<< 4) &+ k[0]) ^ (z &+ sum) ^ ((z >> 5) &+ k[1])
                z &+= ((y &<< 4) &+ k[2]) ^ (y &+ sum) ^ ((y >> 5) &+ k[3])
            case .xtea:
                y &+= (((z &<< 4) ^ (z >> 5)) &+ z) ^ (sum &+ k[Int(sum & 3)])
                sum &+= 0x9E3779B9
                z &+= (((y &<< 4) ^ (y >> 5)) &+ y) ^ (sum &+ k[Int((sum >> 11) & 3)])
            }
        }
        return (y,z)
    }
    private static func decryptBlock(_ y0: UInt32, _ z0: UInt32, _ k: [UInt32], _ variant: NinebotTEAVariant) -> (UInt32, UInt32) {
        var y = y0, z = z0, sum: UInt32 = 0x9E3779B9 &* 32
        for _ in 0..<32 {
            switch variant {
            case .tea:
                z &-= ((y &<< 4) &+ k[2]) ^ (y &+ sum) ^ ((y >> 5) &+ k[3])
                y &-= ((z &<< 4) &+ k[0]) ^ (z &+ sum) ^ ((z >> 5) &+ k[1])
                sum &-= 0x9E3779B9
            case .xtea:
                z &-= (((y &<< 4) ^ (y >> 5)) &+ y) ^ (sum &+ k[Int((sum >> 11) & 3)])
                sum &-= 0x9E3779B9
                y &-= (((z &<< 4) ^ (z >> 5)) &+ z) ^ (sum &+ k[Int(sum & 3)])
            }
        }
        return (y,z)
    }
}

private func inputWord(_ data: Data, _ offset: Int) -> UInt32 {
    guard offset + 4 <= data.count else { return 0 }
    return UInt32(data[offset]) | UInt32(data[offset+1]) << 8 | UInt32(data[offset+2]) << 16 | UInt32(data[offset+3]) << 24
}
private func appendWord(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(truncatingIfNeeded: value)); data.append(UInt8(truncatingIfNeeded: value >> 8)); data.append(UInt8(truncatingIfNeeded: value >> 16)); data.append(UInt8(truncatingIfNeeded: value >> 24))
}
private func checksum(_ data: Data) -> UInt32 {
    var sum: UInt32 = 0
    for offset in stride(from: 0, to: data.count, by: 4) { sum &+= inputWord(data, offset) }
    return ~(((sum >> 16) & 0xFFFF) | ((sum & 0xFFFF) << 16))
}

struct Encryption2 {
    private static let apkConstant = Data([0x97,0xCF,0xB8,0x02,0x84,0x41,0x43,0xDE,0x56,0x00,0x2B,0x3B,0x34,0x78,0x0A,0x5D])
    private let initialMask: Data
    private var sessionKey: Data?
    private var auth: Data?

    init(deviceName: String) throws {
        let name = Data(deviceName.utf8.prefix(16))
        let first = name + Data(repeating: 0, count: max(0, 16 - name.count))
        let key = Data(Insecure.SHA1.hash(data: first + Self.apkConstant).prefix(16))
        initialMask = try Self.aes(key, Self.apkConstant)
    }
    mutating func establish(password: Data, auth: Data) throws {
        guard password.count == 16, auth.count == 16 else { throw NinebotError.invalidLength }
        sessionKey = Data(Insecure.SHA1.hash(data: password + auth).prefix(16)); self.auth = auth
    }
    mutating func establishPairing(deviceName: String, auth: Data) throws {
        let ascii = Data(deviceName.utf8)
        let fallback = ascii.count > 16 ? Data(ascii.suffix(16)) : Data(ascii.prefix(16)) + Data(repeating: 0, count: max(0, 16 - ascii.count))
        try establish(password: fallback, auth: auth)
    }
    // A second frame sliced from a BLE notification can have a nonzero startIndex.
    private func checkedFrame(_ bytes: Data, encrypted: Bool) throws -> Data {
        let overhead = encrypted ? 13 : 7
        guard bytes.count >= overhead else { throw NinebotError.invalidLength }
        let frame = Data(bytes)
        guard frame[0] == 0x5A, frame[1] == 0xA5 else { throw NinebotError.invalidFrame }
        guard Int(frame[2]) + overhead == frame.count else { throw NinebotError.invalidLength }
        return frame
    }
    func encryptInitial(_ frame: Data) throws -> Data {
        let frame = try checkedFrame(frame, encrypted: false)
        var body = Data(frame.dropFirst(3)); var sum: UInt16 = 0
        for i in body.indices { sum &+= UInt16(frame[i + 3]); body[i] ^= initialMask[i % 16] }
        let c = ~sum
        return Data(frame.prefix(3)) + body + Data([0,0,UInt8(truncatingIfNeeded:c),UInt8(truncatingIfNeeded:c >> 8),0,0])
    }
    func decryptInitial(_ frame: Data) throws -> Data {
        let frame = try checkedFrame(frame, encrypted: true)
        var out = Data(frame.dropLast(6)); for i in 3..<out.count { out[i] ^= initialMask[(i - 3) % 16] }; return out
    }
    func encryptFrame(counter: UInt16, frame: Data) throws -> Data {
        guard let key = sessionKey, let auth else { throw NinebotError.notAuthenticated }
        let frame = try checkedFrame(frame, encrypted: false)
        let body = Data(frame.dropFirst(3)); let encrypted = try crypt(body, counter: counter, key: key, auth: auth)
        let tag = try mac(frame, counter: counter, key: key, auth: auth)
        return Data(frame.prefix(3)) + encrypted + tag.prefix(4) + Data([UInt8(counter >> 8), UInt8(truncatingIfNeeded: counter)])
    }
    func decryptFrame(_ frame: Data) throws -> (counter: UInt16, valid: Bool, plain: Data) {
        guard let key = sessionKey, let auth else { throw NinebotError.notAuthenticated }
        let frame = try checkedFrame(frame, encrypted: true)
        let counter = UInt16(frame[frame.count - 1]) | UInt16(frame[frame.count - 2]) << 8
        let body = try crypt(Data(frame[3..<(frame.count - 6)]), counter: counter, key: key, auth: auth)
        let plain = Data(frame.prefix(3)) + body
        let expected = try mac(plain, counter: counter, key: key, auth: auth)
        return (counter, Data(frame.suffix(6).prefix(4)) == Data(expected.prefix(4)), plain)
    }
    private func crypt(_ data: Data, counter: UInt16, key: Data, auth: Data) throws -> Data {
        var nonce = Data(repeating: 0, count: 13); nonce[2] = UInt8(counter >> 8); nonce[3] = UInt8(truncatingIfNeeded: counter)
        nonce.replaceSubrange(4..<12, with: auth.prefix(8))
        var result = Data(); var blockIndex: UInt8 = 1
        for offset in stride(from: 0, to: data.count, by: 16) {
            var block = Data(repeating: 0, count: 16); block[0] = 1; block.replaceSubrange(1..<14, with: nonce); block[15] = blockIndex
            let mask = try Self.aes(key, block)
            for i in 0..<min(16, data.count - offset) { result.append(data[offset+i] ^ mask[i]) }; blockIndex &+= 1
        }
        return result
    }
    private func mac(_ frame: Data, counter: UInt16, key: Data, auth: Data) throws -> Data {
        var nonce = Data(repeating: 0, count: 13); nonce[2] = UInt8(counter >> 8); nonce[3] = UInt8(truncatingIfNeeded: counter); nonce.replaceSubrange(4..<12, with: auth.prefix(8))
        var block = Data(repeating: 0, count: 16); block[0] = 0x59; block.replaceSubrange(1..<14, with: nonce); block[15] = UInt8(truncatingIfNeeded: frame.count - 3)
        var state = try Self.aes(key, block)
        func padded(_ data: Data) -> Data { data + Data(repeating: 0, count: max(0, 16-data.count)) }
        func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a,b).map { $0.0 ^ $0.1 }) }
        state = try Self.aes(key, xor(state, padded(Data(frame.prefix(3)))))
        for offset in stride(from: 3, to: frame.count, by: 16) { state = try Self.aes(key, xor(state, padded(Data(frame[offset..<min(offset+16, frame.count)])))) }
        block[0] = 1; block[15] = 0
        let mask = try Self.aes(key, block)
        return Data((0..<4).map { state[$0] ^ mask[$0] })
    }
    private static func aes(_ key: Data, _ input: Data) throws -> Data {
        var output = Data(count: 16); var moved = 0
        let status = key.withUnsafeBytes { kb in input.withUnsafeBytes { ib in output.withUnsafeMutableBytes { ob in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), kb.baseAddress, kCCKeySizeAES128, nil, ib.baseAddress, 16, ob.baseAddress, 16, &moved)
        } } }
        guard status == kCCSuccess else { throw NinebotError.authenticationFailed }; return output
    }
}
