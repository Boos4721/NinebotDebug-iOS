import Foundation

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
        guard let proxyBaseURL else { return firmware.downloadURL }
        return URL(string: proxyBaseURL + "/" + firmware.downloadURL.absoluteString)!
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
        for route in [preferredRoute, preferredRoute.fallback] {
            try Task.checkCancellation()
            let data: Data
            do {
                let url = route.url(for: firmware)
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
