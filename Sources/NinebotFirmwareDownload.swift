import Foundation
import Combine
import CryptoKit

struct FirmwareManifest: Equatable {
    let revision: String
    let firmware: [ReleaseFirmware]
    let configuration: RemoteConfiguration

    func items(for profile: NinebotModelProfile, kind: FirmwareKind) -> [ReleaseFirmware] {
        firmware.filter { $0.kind == kind && $0.profiles.contains(profile.rawValue) }
    }

    func item(named name: String) -> ReleaseFirmware? { firmware.first { $0.fileName == name } }

    func merging(with fallback: Self) -> Self {
        var byName = Dictionary(uniqueKeysWithValues: fallback.firmware.map { ($0.fileName, $0) })
        for item in firmware { byName[item.fileName] = item }
        return Self(revision: revision, firmware: byName.values.sorted { $0.fileName < $1.fileName },
                    configuration: configuration.iosUpdate == nil ? fallback.configuration : configuration)
    }

    static func parse(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= 1024 * 1024 else {
            throw NinebotError.firmware("固件清单为空或超过大小限制")
        }
        let raw = try JSONDecoder().decode(ManifestPayload.self, from: data)
        guard raw.schemaVersion == 1, !raw.revision.isEmpty, raw.revision.count <= 80,
              raw.firmware.count <= 512 else { throw NinebotError.firmware("固件清单版本或条目数量无效") }
        var names = Set<String>()
        let entries = try raw.firmware.map { entry -> ReleaseFirmware in
            guard !entry.fileName.isEmpty, entry.fileName.count <= 200,
                  entry.fileName.lowercased().hasSuffix(".bin"),
                  !entry.fileName.contains("/"), !entry.fileName.contains("\\"),
                  !entry.fileName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  names.insert(entry.fileName).inserted,
                  !entry.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, entry.displayName.count <= 200,
                  entry.size > 0, entry.size <= 64 * 1024 * 1024,
                  entry.sha256.count == 64, entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  !entry.profiles.isEmpty, entry.profiles.count <= 64,
                  entry.profiles.allSatisfy({ !$0.isEmpty && $0.count <= 80 }),
                  (entry.note?.count ?? 0) <= 2000 else {
                throw NinebotError.firmware("固件清单条目无效：\(String(entry.fileName.prefix(200)))")
            }
            let url: URL
            if let path = entry.path, entry.url == nil {
                let components = path.split(separator: "/", omittingEmptySubsequences: false)
                guard components.count >= 2, components.first == "FirmwareAssets",
                      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                      !path.contains("\\"), !path.contains("%"), !path.contains("?"), !path.contains("#"),
                      !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      components.last == Substring(entry.fileName) else {
                    throw NinebotError.firmware("固件仓库路径无效：\(entry.fileName)")
                }
                url = components.reduce(FirmwareAssetCatalog.repositoryRawURL) { $0.appendingPathComponent(String($1)) }
            } else if let value = entry.url, entry.path == nil, let valid = validatedHTTPSURL(value) {
                url = valid
            } else { throw NinebotError.firmware("固件必须指定一个有效的 path 或 HTTPS url：\(entry.fileName)") }
            return ReleaseFirmware(fileName: entry.fileName, sha256: entry.sha256, size: entry.size,
                                   displayName: entry.displayName, note: entry.note, downloadURL: url,
                                   kind: entry.kind, profiles: entry.profiles, isEncrypted: entry.encrypted)
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let configuration = RemoteConfigurationService.parse(json?["appUpdate"] as? [String: Any] ?? [:])
        return Self(revision: raw.revision, firmware: entries, configuration: configuration)
    }

    private static func validatedHTTPSURL(_ value: String) -> URL? {
        guard value.count <= 2048, let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, parts.fragment == nil else { return nil }
        return parts.url
    }
}

private struct ManifestPayload: Decodable {
    let schemaVersion: Int
    let revision: String
    let firmware: [FirmwarePayload]
}

private struct FirmwarePayload: Decodable {
    let fileName: String
    let displayName: String
    let kind: FirmwareKind
    let profiles: [String]
    let path: String?
    let url: String?
    let size: Int
    let sha256: String
    let encrypted: Bool
    let note: String?
}

@MainActor
final class FirmwareCatalogService: ObservableObject {
    @Published private(set) var manifest: FirmwareManifest
    @Published private(set) var status: String
    @Published private(set) var isRefreshing = false

    private let session: URLSession
    private let cacheURL: URL

    init(session: URLSession = .shared, cacheURL: URL? = nil) {
        self.session = session
        self.cacheURL = cacheURL ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("NinebotFirmware/package_firmware.json")
        let initialManifest: FirmwareManifest
        let initialStatus: String
        if let data = try? Data(contentsOf: self.cacheURL), let cached = try? FirmwareManifest.parse(data) {
            initialManifest = cached.merging(with: FirmwareAssetCatalog.bundled)
            initialStatus = "已加载上次清单 · \(cached.revision)"
        } else {
            initialManifest = FirmwareAssetCatalog.bundled
            initialStatus = "本地清单 · \(initialManifest.firmware.count) 个固件"
        }
        manifest = initialManifest
        status = initialStatus
    }

    func refresh(preferredRoute: FirmwareDownloadRoute = .default) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        for route in [preferredRoute, preferredRoute.fallback] {
            do {
                try Task.checkCancellation()
                status = "正在通过 \(route.title) 刷新固件列表…"
                let url = route.url(for: FirmwareAssetCatalog.manifestURL)
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue("NinebotDebug-iOS", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw NinebotError.invalidFrame }
                let updated = try FirmwareManifest.parse(data)
                try Task.checkCancellation()
                var cached = false
                do {
                    try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: cacheURL, options: .atomic)
                    cached = true
                } catch { }
                manifest = updated.merging(with: FirmwareAssetCatalog.bundled)
                status = "固件列表已更新 · \(updated.revision) · \(updated.firmware.count) 个" + (cached ? "" : "（本次未能保存清单）")
                return
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    status = "刷新已取消；保留现有固件列表"
                    return
                }
            }
        }
        status = "刷新失败；保留现有清单 · \(manifest.revision)"
    }
}

enum FirmwareDownloadRoute: String, CaseIterable, Identifiable {
    case github
    case ghProxyCom = "gh-proxy.com"
    case githubTbap = "github.tbap.top"
    case ghm = "ghm.078465.xyz"
    case ghProxyCDN = "cdn.gh-proxy.org"

    static let `default`: Self = .ghProxyCom

    var id: String { rawValue }
    var title: String { self == .github ? "GitHub" : rawValue }
    var proxyBaseURL: String? { self == .github ? nil : "https://\(rawValue)" }
    var fallback: Self { self == .github ? .default : .github }

    var proxyURL: URL? { proxyBaseURL.flatMap(URL.init(string:)) }

    func url(for firmware: ReleaseFirmware) -> URL {
        url(for: firmware.downloadURL)
    }

    func url(for original: URL) -> URL {
        guard let proxyBaseURL, ["github.com", "raw.githubusercontent.com"].contains(original.host?.lowercased() ?? "") else { return original }
        return URL(string: proxyBaseURL + "/" + original.absoluteString)!
    }
}

struct FirmwareDownloadResult {
    let data: Data
    let source: String
}

struct DownloadProgress: Equatable {
    let route: FirmwareDownloadRoute
    let received: Int
    let total: Int?
    var verifying = false

    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(total)))
    }
}

// Install a delegate on this task only. Keep the caller's session configuration and
// consume chunks in order so a failed route cannot update the next route's UI.
private final class DownloadChunks: NSObject, URLSessionDataDelegate {
    let output: AsyncThrowingStream<Data, Error>.Continuation
    let limit: Int

    init(_ output: AsyncThrowingStream<Data, Error>.Continuation, limit: Int) {
        self.output = output
        self.limit = limit
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask.countOfBytesReceived <= limit else {
            output.finish(throwing: NinebotError.firmware("下载文件超出预期大小"))
            dataTask.cancel()
            return
        }
        output.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        output.finish(throwing: error)
    }
}

enum AssetDownload {
    typealias Report = @MainActor (DownloadProgress) -> Void

    static func fetch(_ url: URL, session: URLSession, route: FirmwareDownloadRoute, limit: Int,
                      expectedSize: Int? = nil, onProgress: Report = { _ in }) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("NinebotDebug-iOS", forHTTPHeaderField: "User-Agent")
        let (chunks, output) = AsyncThrowingStream<Data, Error>.makeStream()
        let task = session.dataTask(with: request)
        task.delegate = DownloadChunks(output, limit: limit)
        defer { task.cancel() }
        await onProgress(DownloadProgress(route: route, received: 0, total: expectedSize))
        try Task.checkCancellation()
        task.resume()
        var data = Data()
        var nextUpdate = ContinuousClock.now
        for try await chunk in chunks {
            try Task.checkCancellation()
            guard (task.response as? HTTPURLResponse)?.statusCode == 200 else { break }
            guard chunk.count <= limit - data.count else { throw NinebotError.firmware("下载文件超出预期大小") }
            data.append(chunk)
            if ContinuousClock.now >= nextUpdate {
                let length = task.response?.expectedContentLength ?? -1
                let total = expectedSize ?? (length > 0 && length <= limit ? Int(length) : nil)
                await onProgress(DownloadProgress(route: route, received: data.count, total: total))
                nextUpdate = .now.advanced(by: .milliseconds(150))
            }
        }
        try Task.checkCancellation()
        guard (task.response as? HTTPURLResponse)?.statusCode == 200 else {
            let code = (task.response as? HTTPURLResponse)?.statusCode.description ?? "未知"
            throw NinebotError.firmware("下载服务器返回 HTTP \(code)")
        }
        guard !data.isEmpty, expectedSize == nil || data.count == expectedSize else {
            throw NinebotError.firmware("下载文件大小不符")
        }
        await onProgress(DownloadProgress(route: route, received: data.count, total: data.count, verifying: true))
        try Task.checkCancellation()
        return data
    }

    static func ipa(for state: RemoteConfigurationService.State, session: URLSession = .shared,
                    onProgress: Report = { _ in }) async throws -> Data {
        let url = state.ipaURL
        do {
            let checksum = try await fetch(url.appendingPathExtension("sha256"), session: session,
                                           route: .github, limit: 1024)
            let fields = String(decoding: checksum, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[1] == url.lastPathComponent, fields[0].count == 64,
                  fields[0].allSatisfy(\.isHexDigit) else {
                throw NinebotError.firmware("发布页的 IPA 校验文件无效")
            }
            let data = try await fetch(url, session: session, route: .github, limit: 128 * 1024 * 1024,
                                       onProgress: onProgress)
            guard SHA256.hash(data: data).hexString == fields[0].lowercased() else {
                throw NinebotError.firmware("IPA 的 SHA-256 与发布页不符，请重新下载")
            }
            try Task.checkCancellation()
            return data
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
    }
}

enum FirmwareFileReader {
    static func readBIN(from url: URL) throws -> Data {
        guard url.pathExtension.caseInsensitiveCompare("bin") == .orderedSame else {
            throw NinebotError.firmware("请选择 .bin 固件文件")
        }

        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var readError: Error?
        var data: Data?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            do { data = try Data(contentsOf: coordinatedURL) }
            catch { readError = error }
        }
        if let readError { throw NinebotError.firmware("读取固件文件失败：\(readError.localizedDescription)") }
        if let coordinationError { throw NinebotError.firmware("文件 App 无法提供此固件：\(coordinationError.localizedDescription)") }
        guard let data else { throw NinebotError.firmware("文件 App 未能提供固件内容") }
        guard !data.isEmpty else { throw NinebotError.firmware("选择的固件文件为空") }
        return data
    }
}

struct FirmwareCacheEntry: Identifiable, Equatable {
    let sha256: String
    let fileName: String
    let size: Int
    let date: Date
    let importedKind: FirmwareKind?
    let asset: ReleaseFirmware?

    var id: String { Self.storageName(sha256: sha256, importedKind: importedKind) }
    var kind: FirmwareKind? { importedKind ?? asset?.kind }
    var isImport: Bool { importedKind != nil }

    func canLoad(for profile: NinebotModelProfile?) -> Bool {
        if isImport { return true }
        guard let profile, let asset else { return false }
        return asset.profiles.contains(profile.rawValue)
    }

    // Keep the original <sha256>.bin layout for downloads. User filenames are display metadata only.
    fileprivate static func storageName(sha256: String, importedKind: FirmwareKind?) -> String {
        let prefix = importedKind.map { "import-\($0.rawValue)-" } ?? ""
        return prefix + sha256 + ".bin"
    }

    fileprivate static func validName(_ name: String) -> Bool {
        name.lowercased().hasSuffix(".bin") && name.utf8.count <= 1024 && !name.contains("/") && !name.contains("\\")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    fileprivate init?(url: URL, catalog: [String: [ReleaseFirmware]], profile: NinebotModelProfile?) throws {
        guard url.pathExtension == "bin" else { return nil }
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-", omittingEmptySubsequences: false)
        guard let digest = parts.last, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        if parts.count == 1 { importedKind = nil }
        else if parts.count == 3, parts[0] == "import", let kind = FirmwareKind(rawValue: String(parts[1])) { importedKind = kind }
        else { return nil }

        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let length = values.fileSize else { return nil }
        size = length
        date = values.contentModificationDate ?? .distantPast
        sha256 = String(digest)
        let savedName = Self.savedName(for: url)
        // One BIN can be listed for several models under different names.
        let aliases = importedKind == nil ? catalog[sha256] ?? [] : []
        let matching = profile.map { model in aliases.filter { $0.profiles.contains(model.rawValue) } } ?? []
        let candidates = matching.isEmpty ? aliases : matching
        asset = candidates.first { $0.fileName == savedName } ?? candidates.first
        fileName = asset?.fileName ?? savedName ?? url.lastPathComponent
    }

    private static func savedName(for url: URL) -> String? {
        let metadata = url.appendingPathExtension("name")
        guard let info = try? metadata.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= 1024,
              let name = try? String(contentsOf: metadata, encoding: .utf8), validName(name) else { return nil }
        return name
    }
}

actor FirmwareReleaseDownloader {
    static let shared = FirmwareReleaseDownloader()

    private let session: URLSession
    private let cacheDirectory: URL

    init(session: URLSession = .shared, cacheDirectory: URL? = nil) {
        self.session = session
        self.cacheDirectory = cacheDirectory ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("NinebotFirmware", isDirectory: true)
    }

    func download(_ firmware: ReleaseFirmware, preferredRoute: FirmwareDownloadRoute,
                  onProgress: AssetDownload.Report = { _ in }) async throws -> FirmwareDownloadResult {
        try Task.checkCancellation()
        let cacheURL = cacheDirectory.appendingPathComponent(firmware.sha256 + ".bin")
        if let data = try? Data(contentsOf: cacheURL), (try? firmware.validate(data)) != nil {
            return FirmwareDownloadResult(data: data, source: "本地缓存")
        }
        var failures: [String] = []
        var attemptedURLs = Set<URL>()
        for route in [preferredRoute, preferredRoute.fallback] {
            try Task.checkCancellation()
            let data: Data
            do {
                let url = route.url(for: firmware)
                guard attemptedURLs.insert(url).inserted else { continue }
                let received = try await AssetDownload.fetch(url, session: session, route: route,
                                                             limit: firmware.size, expectedSize: firmware.size,
                                                             onProgress: onProgress)
                try firmware.validate(received)
                data = received
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                failures.append("\(route.title)：\(error.localizedDescription)")
                continue
            }

            try Task.checkCancellation()
            do {
                try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                try data.write(to: cacheURL, options: .atomic)
                try? firmware.fileName.write(to: cacheURL.appendingPathExtension("name"), atomically: true, encoding: .utf8)
                return FirmwareDownloadResult(data: data, source: route.title)
            } catch {
                return FirmwareDownloadResult(data: data, source: route.title + "（本次未能保存缓存）")
            }
        }
        throw NinebotError.firmware("固件下载失败。" + failures.joined(separator: "；"))
    }

    func importBIN(from url: URL, kind: FirmwareKind) throws -> FirmwareDownloadResult {
        try Task.checkCancellation()
        let data = try FirmwareFileReader.readBIN(from: url)
        try Task.checkCancellation()
        do {
            let digest = try cacheImport(data, fileName: url.lastPathComponent, kind: kind)
            return FirmwareDownloadResult(data: data, source: "已缓存 · SHA-256 \(digest.prefix(12))…")
        } catch {
            return FirmwareDownloadResult(data: data, source: "本次未能保存缓存，请保留源文件")
        }
    }

    private func cacheImport(_ data: Data, fileName: String, kind: FirmwareKind) throws -> String {
        guard FirmwareCacheEntry.validName(fileName), !data.isEmpty, data.count <= 64 * 1024 * 1024 else {
            throw NinebotError.firmware("缓存仅支持不超过 64 MiB 的非空 BIN 文件")
        }
        let digest = SHA256.hash(data: data).hexString
        let url = cacheDirectory.appendingPathComponent(FirmwareCacheEntry.storageName(sha256: digest, importedKind: kind))
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try fileName.write(to: url.appendingPathExtension("name"), atomically: true, encoding: .utf8)
        return digest
    }

    func cacheEntries(manifest: FirmwareManifest, profile: NinebotModelProfile?) throws -> [FirmwareCacheEntry] {
        guard FileManager.default.fileExists(atPath: cacheDirectory.path) else { return [] }
        let catalog = Dictionary(grouping: manifest.firmware, by: \.sha256)
        let files = try FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey
        ])
        return try files.compactMap { try FirmwareCacheEntry(url: $0, catalog: catalog, profile: profile) }
            .sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }

    func cachedData(for entry: FirmwareCacheEntry) throws -> Data {
        let url = cacheDirectory.appendingPathComponent(entry.id)
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == entry.size,
              entry.size > 0, entry.size <= 64 * 1024 * 1024, (entry.asset?.size ?? entry.size) == entry.size else {
            throw NinebotError.firmware("缓存文件大小异常，请重新导入或下载")
        }
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).hexString == entry.sha256 else {
            throw NinebotError.firmware("缓存 SHA-256 校验失败，请重新导入或下载")
        }
        return data
    }

    func removeCached(_ entry: FirmwareCacheEntry) throws {
        let url = cacheDirectory.appendingPathComponent(entry.id)
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw NinebotError.invalidFrame }
        try FileManager.default.removeItem(at: url)
        let metadata = url.appendingPathExtension("name")
        if (try? metadata.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            try FileManager.default.removeItem(at: metadata)
        }
    }

    func clearCache() throws {
        guard FileManager.default.fileExists(atPath: cacheDirectory.path) else { return }
        for entry in try cacheEntries(manifest: FirmwareAssetCatalog.bundled, profile: nil) {
            try removeCached(entry)
        }
        if try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path).isEmpty {
            try FileManager.default.removeItem(at: cacheDirectory)
        }
    }
}
