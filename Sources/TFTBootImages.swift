import Foundation
import CryptoKit
import zlib

enum TFTBootSource {
    case package(Data)
    case folder(URL)

    func load() throws -> TFTBootImages {
        try Task.checkCancellation()
        switch self {
        case .package(let data): return try TFTBootImages(firmware: data)
        case .folder(let url): return try TFTBootImages(folder: url)
        }
    }
}

/// Only the two A7 images are needed. Keep the original BIN and the OTA path untouched.
struct TFTBootImages {
    private static let xipName = "nuttx_a7_psram_xip.bin"
    private static let ramName = "nuttx_a7.bin"
    private static let xipLimit = (8 << 20) + 4
    private static let ramLimit = 0x7e2400 + 4
    let xip: Data
    let ram: Data

    init(firmware: Data) throws {
        guard (150...16 * 1024 * 1024).contains(firmware.count) else {
            throw NinebotError.firmware("请选择完整的 TFT 2.5.15 固件包（不超过 16 MB）。")
        }
        let magic = Data("D2X5".utf8)
        let plain: Data
        if firmware.starts(with: magic) {
            plain = Data(firmware)
        } else {
            do { plain = try NinebotTEA().decrypt(Data(firmware)) }
            catch { throw NinebotError.firmware("无法识别固件。请选择 D2X5 明文包或原厂 TEA 加密包。") }
        }
        try Task.checkCancellation()
        guard plain.starts(with: magic), plain[16..<20].elementsEqual([0, 0, 0, 128]),
              plain[20..<24].elementsEqual([0, 2, 5, 15]) else {
            throw NinebotError.firmware("当前模拟器仅支持 BES2600 的 D2X5 2.5.15 固件。")
        }
        let archive = try TFTArchive(data: plain)
        try self.init(xip: archive.image(Self.xipName, limit: Self.xipLimit),
                      ram: archive.image(Self.ramName, limit: Self.ramLimit))
    }

    /// Match the desktop console's known layouts. Never combine images from different builds.
    fileprivate init(folder: URL) throws {
        guard folder.isFileURL else { throw NinebotError.firmware("请从「文件」选择已解包的 Out 文件夹。") }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let layouts = ["out", "Out", "", "build/release/out", "build/release/Out", "build/release"]
        for layout in layouts {
            try Task.checkCancellation()
            let directory = root.appendingPathComponent(layout, isDirectory: true)
            guard directory.resolvingSymlinksInPath().pathComponents.starts(with: root.pathComponents) else { continue }
            let xip = directory.appendingPathComponent(Self.xipName)
            let ram = directory.appendingPathComponent(Self.ramName)
            guard FileManager.default.fileExists(atPath: xip.path) || FileManager.default.fileExists(atPath: ram.path) else { continue }
            try self.init(xip: Self.readImage(xip, limit: Self.xipLimit),
                          ram: Self.readImage(ram, limit: Self.ramLimit))
            return
        }
        throw NinebotError.firmware("未找到 A7 镜像。请选包含 \(Self.xipName) 和 \(Self.ramName) 的 Out 文件夹。")
    }

    private static func readImage(_ url: URL, limit: Int) throws -> Data {
        try Task.checkCancellation()
        let name = url.lastPathComponent
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw NinebotError.firmware("Out 文件夹缺少 \(name)。请将两份镜像放在同一目录。")
        }
        let unreadable = NinebotError.firmware("无法读取 \(name)。请确认文件已下载到本机并重新选择文件夹。")
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false else { throw unreadable }
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { file in
            result = Result {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard info.isRegularFile == true, let size = info.fileSize else { throw unreadable }
                guard (8...limit).contains(size) else { throw NinebotError.firmware("\(name) 的文件大小不正确。") }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: limit + 1), data.count == size else { throw unreadable }
                return data
            }
        }
        guard coordinationError == nil, let result else { throw unreadable }
        do { return try result.get() }
        catch let error as NinebotError { throw error }
        catch { throw unreadable }
    }

    private init(xip: Data, ram: Data) throws {
        for (name, image) in [(Self.xipName, xip), (Self.ramName, ram)] {
            guard image.count >= 8, image.prefix(4).reduce(0, { ($0 << 8) | Int($1) }) == image.count - 4 else {
                throw NinebotError.firmware("\(name) 的镜像长度不正确。")
            }
        }
        guard xip.count >= 0x145e8, xip[4..<8].elementsEqual([0x18, 0xf0, 0x9f, 0xe5]),
              xip[36..<40].elementsEqual([0xe0, 0x45, 0x11, 0x34]) else {
            throw NinebotError.firmware("该固件的启动地址与模拟仪表不匹配。")
        }
        self.xip = xip
        self.ram = ram
    }
}

/// Small, bounded reader for the ZIP inside D2X5. No filesystem extraction, ZIP64 or split archives.
private struct TFTArchive {
    private struct Entry {
        let method: Int
        let crc: Int
        let bytes: Range<Int>
        let size: Int
    }

    private static let invalid = NinebotError.firmware("TFT 固件包损坏或 ZIP 格式不受支持。")
    private let data: Data
    private let entries: [String: Entry]

    init(data: Data) throws {
        self.data = data
        let base = 128
        // TEA containers may have up to seven trailing padding bytes after the ZIP.
        guard let end = (0...7).map({ data.count - 22 - $0 }).first(where: {
            $0 >= base && data.u32($0) == 0x06054b50 && data.u16($0 + 20) == 0 &&
                data[($0 + 22)...].allSatisfy { $0 == 0 }
        }) else { throw Self.invalid }
        let count = data.u16(end + 10)
        var cursor = base + data.u32(end + 16)
        guard data.u32(end + 4) == 0, data.u16(end + 8) == count, (2...64).contains(count),
              cursor + data.u32(end + 12) == end else { throw Self.invalid }
        let directory = cursor
        var files = [String: Entry]()
        var records = [Range<Int>]()
        for _ in 0..<count {
            guard cursor + 46 <= end, data.u32(cursor) == 0x02014b50 else { throw Self.invalid }
            let nameStart = cursor + 46, nameEnd = nameStart + data.u16(cursor + 28)
            let next = nameEnd + data.u16(cursor + 30) + data.u16(cursor + 32)
            let local = base + data.u32(cursor + 42)
            let method = data.u16(cursor + 10), flags = data.u16(cursor + 8)
            let packed = data.u32(cursor + 20), size = data.u32(cursor + 24), crc = data.u32(cursor + 16)
            guard next <= end, nameEnd > nameStart, nameEnd - nameStart <= 128,
                  let name = String(data: data[nameStart..<nameEnd], encoding: .utf8), files[name] == nil,
                  flags & ~0x806 == 0, data.u16(cursor + 34) == 0, local + 30 <= directory,
                  data.u32(local) == 0x04034b50, data.u16(local + 6) == flags, data.u16(local + 8) == method,
                  data.u32(local + 14) == crc, data.u32(local + 18) == packed, data.u32(local + 22) == size else {
                throw Self.invalid
            }
            let localNameEnd = local + 30 + data.u16(local + 26)
            let start = localNameEnd + data.u16(local + 28)
            let record = local..<(start + packed)
            guard record.upperBound <= directory, !records.contains(where: { $0.overlaps(record) }),
                  data[(local + 30)..<localNameEnd].elementsEqual(data[nameStart..<nameEnd]) else { throw Self.invalid }
            records.append(record)
            files[name] = Entry(method: method, crc: crc, bytes: start..<(start + packed), size: size)
            cursor = next
        }
        guard cursor == end else { throw Self.invalid }
        entries = files
    }

    func image(_ name: String, limit: Int) throws -> Data {
        guard let entry = entries[name] else { throw NinebotError.firmware("固件包缺少 \(name)。") }
        let image = try unpack(entry, limit: limit)
        if let digest = entries[name + ".md5"] {
            let expected = try unpack(digest, limit: 32)
            let actual = Data(Insecure.MD5.hash(data: image))
            guard expected == actual || String(data: expected, encoding: .ascii)?.lowercased() == actual.map({ String(format: "%02x", $0) }).joined() else {
                throw NinebotError.checksumMismatch
            }
        }
        return image
    }

    private func unpack(_ entry: Entry, limit: Int) throws -> Data {
        guard (1...limit).contains(entry.size), !entry.bytes.isEmpty else { throw Self.invalid }
        let result: Data
        switch entry.method {
        case 0 where entry.bytes.count == entry.size:
            result = data.subdata(in: entry.bytes)
        case 8:
            var output = Data(count: entry.size)
            try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                try output.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                    var stream = z_stream()
                    guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                        throw Self.invalid
                    }
                    defer { inflateEnd(&stream) }
                    stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress?.advanced(by: entry.bytes.lowerBound))
                    stream.avail_in = uInt(entry.bytes.count)
                    stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = uInt(buffer.count)
                    guard inflate(&stream, Z_FINISH) == Z_STREAM_END, stream.avail_in == 0, stream.avail_out == 0 else {
                        throw Self.invalid
                    }
                }
            }
            result = output
        default: throw Self.invalid
        }
        let crc = result.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
        guard crc == entry.crc else { throw NinebotError.checksumMismatch }
        return result
    }
}

private extension Data {
    // The caller validates the full fixed-size record before reading its fields.
    func u16(_ offset: Int) -> Int { Int(self[offset]) | (Int(self[offset + 1]) << 8) }
    func u32(_ offset: Int) -> Int { u16(offset) | (u16(offset + 2) << 16) }
}
