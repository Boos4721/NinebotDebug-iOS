import Foundation
import Combine

struct StartupNotice: Equatable {
    let enabled: Bool
    let title: String
    let content: String
    let contact: String

    var identity: String { "\(title)\n\(content)\n\(contact)" }

    static let none = StartupNotice(enabled: false, title: "", content: "", contact: "")
}

struct RemoteUpdateInfo: Equatable {
    let versionCode: Int
    let versionName: String
    let minimumVersionCode: Int
    let releaseNotes: String
    let downloadURL: URL?

    var updateAvailable: Bool { versionCode > Self.currentVersionCode }
    var forceUpdate: Bool { minimumVersionCode > Self.currentVersionCode }

    static var currentVersionCode: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }
}

struct RemoteConfiguration: Equatable {
    let notice: StartupNotice
    let iosUpdate: RemoteUpdateInfo?
}

@MainActor
final class RemoteConfigurationService: ObservableObject {
    @Published private(set) var configuration = RemoteConfiguration(notice: .none, iosUpdate: nil)

    private let url = URL(string: "https://gitee.com/EVWD1337/NinebotDebug/raw/master/version.json")!
    private let cacheKey = "ninebot.remote-config.v1"
    private let cacheTimeKey = "ninebot.remote-config.saved-at.v1"
    private let cacheDuration: TimeInterval = 7 * 24 * 60 * 60

    func refresh() async {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("NinebotDebug-iOS", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 64 * 1024,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                useCacheIfFresh()
                return
            }
            configuration = Self.parse(json)
            UserDefaults.standard.set(data, forKey: cacheKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: cacheTimeKey)
        } catch {
            useCacheIfFresh()
        }
    }

    nonisolated static func parse(_ json: [String: Any]) -> RemoteConfiguration {
        func string(_ key: String, limit: Int) -> String {
            guard let value = json[key] as? String else { return "" }
            return String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        }
        let content = string("fdContent", limit: 6000)
        let notice = StartupNotice(
            enabled: (json["fd"] as? Bool) == true && !content.isEmpty,
            title: string("fdTitle", limit: 160),
            content: content,
            contact: string("fdContact", limit: 300)
        )
        let buildCode = max(0, json["iosVersionCode"] as? Int ?? 0)
        let minimumCode = max(0, json["iosMinSupportedVersionCode"] as? Int ?? 0)
        let name = string("iosVersionName", limit: 80)
        let notes = string("iosReleaseNotes", limit: 2000)
        let download = validatedHTTPSURL(string("iosDownloadURL", limit: 2048))
        let update: RemoteUpdateInfo? = buildCode > 0 || minimumCode > 0
            ? RemoteUpdateInfo(versionCode: buildCode, versionName: name, minimumVersionCode: minimumCode,
                               releaseNotes: notes, downloadURL: download)
            : nil
        return RemoteConfiguration(notice: notice, iosUpdate: update)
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
