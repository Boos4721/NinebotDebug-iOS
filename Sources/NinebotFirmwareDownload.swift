import Foundation
import Combine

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
                  onStatus: @MainActor (String) -> Void = { _ in }) async throws -> FirmwareDownloadResult {
        try Task.checkCancellation()
        let cacheURL = cacheDirectory.appendingPathComponent(firmware.sha256 + ".bin")
        if let data = try? Data(contentsOf: cacheURL), (try? firmware.validate(data)) != nil {
            return FirmwareDownloadResult(data: data, source: "本地缓存")
        }
        try? FileManager.default.removeItem(at: cacheURL)

        var failures: [String] = []
        var attemptedURLs = Set<URL>()
        for route in [preferredRoute, preferredRoute.fallback] {
            try Task.checkCancellation()
            let data: Data
            do {
                let url = route.url(for: firmware)
                guard attemptedURLs.insert(url).inserted else { continue }
                await onStatus("正在通过 \(route.title) 下载 \(firmware.displayName)…")
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
                request.setValue("NinebotDebug-iOS", forHTTPHeaderField: "User-Agent")
                let (received, response) = try await session.data(for: request)
                guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
                    let code = (response as? HTTPURLResponse)?.statusCode.description ?? "未知"
                    throw NinebotError.firmware("下载服务器返回 HTTP \(code)")
                }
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
                return FirmwareDownloadResult(data: data, source: route.title)
            } catch {
                return FirmwareDownloadResult(data: data, source: route.title + "（本次未能保存缓存）")
            }
        }
        throw NinebotError.firmware("固件下载失败。" + failures.joined(separator: "；"))
    }

    func clearCache() throws {
        if FileManager.default.fileExists(atPath: cacheDirectory.path) {
            try FileManager.default.removeItem(at: cacheDirectory)
        }
    }
}
