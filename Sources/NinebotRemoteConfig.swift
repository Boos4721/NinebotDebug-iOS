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

    static var currentVersionCode: Int {
        Int(FirmwareAssetCatalog.appBundle.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }
}

struct RemoteConfiguration: Equatable {
    let iosUpdate: RemoteUpdateInfo?
}

@MainActor
final class RemoteConfigurationService: ObservableObject {
    @Published private(set) var configuration = RemoteConfiguration(iosUpdate: nil)

    private let urls = [
        URL(string: "https://raw.githubusercontent.com/Boos4721/NinebotDebug-iOS/main/package_firmware.json")!,
        URL(string: "https://gitee.com/EVWD1337/NinebotDebug/raw/master/version.json")!
    ]
    private let cacheKey = "ninebot.remote-config.v1"
    private let cacheTimeKey = "ninebot.remote-config.saved-at.v1"
    private let cacheDuration: TimeInterval = 7 * 24 * 60 * 60

    func refresh() async {
        for url in urls {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("NinebotDebug-iOS", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 1024 * 1024,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                configuration = Self.parse(json)
                UserDefaults.standard.set(data, forKey: cacheKey)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: cacheTimeKey)
                return
            } catch { continue }
        }
        useCacheIfFresh()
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
        let update: RemoteUpdateInfo? = buildCode > 0 || minimumCode > 0
            ? RemoteUpdateInfo(versionCode: buildCode, versionName: name, minimumVersionCode: minimumCode,
                               releaseNotes: notes, downloadURL: download)
            : nil
        return RemoteConfiguration(iosUpdate: update)
    }

    private func useCacheIfFresh() {
        let age = Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: cacheTimeKey)
        guard age >= 0, age <= cacheDuration,
              let data = UserDefaults.standard.data(forKey: cacheKey),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        configuration = Self.parse(json)
    }

    nonisolated private static func validatedHTTPSURL(_ value: String) -> URL? {
        guard let components = URLComponents(string: value), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else { return nil }
        return components.url
    }
}
