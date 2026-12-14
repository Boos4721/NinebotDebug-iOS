import Foundation
import Combine

struct RemoteUpdateInfo: Equatable {
    let versionCode: Int
    let versionName: String
    let minimumVersionCode: Int
    let releaseNotes: String
    let downloadURL: URL?

    var updateAvailable: Bool { versionCode > Self.currentVersionCode }
    var forceUpdate: Bool { minimumVersionCode > Self.currentVersionCode }

    static let currentVersionName = FirmwareAssetCatalog.appBundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
    static let currentVersionCode = Int(FirmwareAssetCatalog.appBundle.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    static var currentVersion: String { "\(currentVersionName) (\(currentVersionCode))" }
    var displayVersion: String { "\(versionName) (\(versionCode))" }

    // The mirror may serve metadata. Only link to the matching IPA in this repository.
    var releaseIPA: URL? {
        guard versionName.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        let releases = FirmwareAssetCatalog.releasePageURL.deletingLastPathComponent()
        let expected = releases.appendingPathComponent("download/ios-v\(versionName)/\(FirmwareAssetCatalog.ipaURL.lastPathComponent)")
        return downloadURL == expected ? expected : nil
    }
}

struct RemoteConfiguration: Equatable {
    let iosUpdate: RemoteUpdateInfo?
}

@MainActor
final class RemoteConfigurationService: ObservableObject {
    enum State: Equatable {
        case idle, checking, checked(RemoteUpdateInfo), cached(RemoteUpdateInfo), failed

        var update: RemoteUpdateInfo? {
            switch self {
            case .checked(let info), .cached(let info): return info
            default: return nil
            }
        }

        var ipaURL: URL {
            guard case .checked(let info) = self, info.updateAvailable, let url = info.releaseIPA else {
                return FirmwareAssetCatalog.ipaURL
            }
            return url
        }

        var releaseInfo: RemoteUpdateInfo? {
            let installed = FirmwareAssetCatalog.bundled.configuration.iosUpdate
            guard let update, update.versionCode >= RemoteUpdateInfo.currentVersionCode else { return installed }
            if update.versionCode == installed?.versionCode, update.releaseNotes.isEmpty { return installed }
            return update
        }

        var message: String {
            switch self {
            case .idle: return "尚未检查更新"
            case .checking: return "正在检查更新…"
            case .checked(let info):
                if info.updateAvailable { return "发现新版本 \(info.displayVersion)" }
                if info.versionCode < RemoteUpdateInfo.currentVersionCode { return "当前版本高于公开版本 \(info.displayVersion)" }
                return "当前版本已是最新"
            case .cached(let info): return "检查失败，上次查询到的版本为 \(info.displayVersion)（缓存）"
            case .failed: return "无法获取更新信息，请检查网络后重试。"
            }
        }
    }

    @Published private(set) var state = State.idle
    private let session: URLSession
    private let defaults: UserDefaults
    private let cacheKey = "ninebot.remote-config.v1"
    private let cacheTimeKey = "ninebot.remote-config.saved-at.v1"
    private let cacheDuration: TimeInterval = 7 * 24 * 60 * 60

    init(session: URLSession = .shared, defaults: UserDefaults = .standard) {
        self.session = session
        self.defaults = defaults
    }

    func refresh() async {
        guard state != .checking, !Task.isCancelled else { return }
        let previous = state
        state = .checking
        // A release can be published before its commit reaches main.
        let manifest = FirmwareAssetCatalog.releaseBaseURL.appendingPathComponent("ios-update.json")
        let cached = cachedInfo()
        for url in [manifest, FirmwareDownloadRoute.ghProxyCom.url(for: manifest)] {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("NinebotDebug-iOS", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                guard (response as? HTTPURLResponse)?.statusCode == 200, let info = releaseInfo(data) else { continue }
                // A proxy may still have the previous release after GitHub has updated.
                if url != manifest, let cached, cached.versionCode > info.versionCode { continue }
                defaults.set(data, forKey: cacheKey)
                defaults.set(Date().timeIntervalSince1970, forKey: cacheTimeKey)
                state = .checked(info)
                return
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    state = previous
                    return
                }
            }
        }
        state = cached.map(State.cached) ?? .failed
    }

    private func cachedInfo() -> RemoteUpdateInfo? {
        let age = Date().timeIntervalSince1970 - defaults.double(forKey: cacheTimeKey)
        guard (0...cacheDuration).contains(age), let data = defaults.data(forKey: cacheKey) else { return nil }
        return releaseInfo(data)
    }

    nonisolated static func parse(_ json: [String: Any]) -> RemoteConfiguration {
        func string(_ key: String, limit: Int, from source: [String: Any]) -> String {
            guard let value = source[key] as? String else { return "" }
            return String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        }
        let updateJSON = json["appUpdate"] as? [String: Any] ?? json
        let buildCode = max(0, updateJSON["iosVersionCode"] as? Int ?? 0)
        let minimumCode = max(0, updateJSON["iosMinSupportedVersionCode"] as? Int ?? 0)
        let name = string("iosVersionName", limit: 80, from: updateJSON)
        let notes = string("iosReleaseNotes", limit: 2000, from: updateJSON)
        let download = validatedHTTPSURL(string("iosDownloadURL", limit: 2048, from: updateJSON))
        let update: RemoteUpdateInfo? = buildCode > 0 && minimumCode <= buildCode && !name.isEmpty
            ? RemoteUpdateInfo(versionCode: buildCode, versionName: name, minimumVersionCode: minimumCode,
                               releaseNotes: notes, downloadURL: download)
            : nil
        return RemoteConfiguration(iosUpdate: update)
    }

    private func releaseInfo(_ data: Data) -> RemoteUpdateInfo? {
        guard data.count <= 1024 * 1024,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = Self.parse(json).iosUpdate, info.releaseIPA != nil else { return nil }
        return info
    }

    nonisolated private static func validatedHTTPSURL(_ value: String) -> URL? {
        guard let components = URLComponents(string: value), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else { return nil }
        return components.url
    }
}
