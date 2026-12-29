import AVFoundation
import AppKit
import CryptoKit
import ImageIO

struct SkinItem: Codable, Identifiable, Sendable {
    struct Asset: Codable, Sendable {
        let sha256: String
        let size: Int
        let duration: Double?
        private func verify(_ data: Data) throws {
            guard data.count == size, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
            else { throw URLError(.cannotDecodeContentData) }
        }
        func check(_ data: Data) throws {
            try verify(data)
            guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), data.count > 26, data[24] == 8,
                [2, 6].contains(data[25]),
                let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) == 1,
                let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                let w = properties[kCGImagePropertyPixelWidth] as? Int,
                let h = properties[kCGImagePropertyPixelHeight] as? Int,
                (1...4096).contains(w), (1...4096).contains(h), w * h <= 8388608,
                CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
                    != nil
            else { throw URLError(.cannotDecodeContentData) }
        }
        func stage(_ data: Data, at url: URL) async throws {
            guard let duration else {
                try check(data)
                return try data.write(to: url)
            }
            try verify(data)
            guard data.count >= 16, data[4..<8].elementsEqual("ftyp".utf8) else {
                throw URLError(.cannotDecodeContentData)
            }
            try data.write(to: url)
            let movie = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
            let tracks = try await movie.load(.tracks)
            guard tracks.count == 1, let track = tracks.first, track.mediaType == .video,
                try await movie.load(.isPlayable),
                abs(try await movie.load(.duration).seconds - duration) < 0.05,
                let format = try await track.load(.formatDescriptions).first, format.mediaSubType == .h264
            else { throw URLError(.cannotDecodeContentData) }
            let size = try await track.load(.naturalSize)
            guard (1...4096).contains(size.width), (1...4096).contains(size.height), size.width * size.height <= 8388608
            else { throw URLError(.cannotDecodeContentData) }
            _ = try await AVAssetImageGenerator(asset: movie).image(at: .zero)
        }
    }
    let id, name, edition: String
    let template: SkinTheme
    let version: Int
    let files: [String: Asset]
    var size: Int { files.values.reduce(0) { $0 + $1.size } }
    var duration: Double { files["Video"]?.duration ?? (template == .iMiss ? 6.4 : 4.15) }
    static func filename(_ slot: String) -> String { slot + (slot == "Video" ? ".mp4" : ".png") }

    static let publicKey = Data(base64Encoded: "F9KLiHOLKEt0Wr80tpA06p7/hdPyxb5pPR1eI+Ix3xk=")!

    static func catalog(_ data: Data, keyData: Data) throws -> [SkinItem] {
        struct Envelope: Decodable { let payload, signature: Data }
        let decoder = JSONDecoder()
        let signed = try decoder.decode(Envelope.self, from: data)
        let key = try Curve25519.Signing.PublicKey(
            rawRepresentation: keyData)
        guard key.isValidSignature(signed.signature, for: signed.payload) else {
            throw URLError(.noPermissionsToReadFile)
        }
        // Older clients ignore new renderer templates.
        struct Row: Decodable {
            let item: SkinItem?
            init(from decoder: Decoder) throws { item = try? SkinItem(from: decoder) }
        }
        let rows = try decoder.decode([Row].self, from: signed.payload).compactMap(\.item)
        var ids = Set<String>()
        for row in rows {
            let slots =
                ["cover", row.template.rawValue] + row.template.extraArt + (row.template == .crows ? ["Plumage"] : [])
            guard row.id.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]{0,47}/) != nil, ids.insert(row.id.lowercased()).inserted,
                row.version > 0, Set(slots) == Set(row.files.keys),
                row.files.allSatisfy({ slot, file in
                    file.sha256.wholeMatch(of: /[a-f0-9]{64}/) != nil
                        && (1...(slot == "cover" ? 2097152 : 12582912)).contains(file.size)
                        && (slot == "Video" ? (1...12).contains(file.duration ?? 0) : file.duration == nil)
                })
            else { throw URLError(.badServerResponse) }
        }
        return rows
    }
}

private final class SkinProgress: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    let report: @Sendable (Double) -> Void
    init(_ size: Int, _ report: @escaping @Sendable (Double) -> Void) { limit = Int64(size); self.report = report }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    }
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            downloadTask.cancel()
        } else {
            report(Double(totalBytesWritten))
        }
    }
}

@MainActor final class SkinLibrary: ObservableObject {
    @Published private(set) var catalog = [SkinItem]()
    @Published private(set) var installed = [String: SkinItem]()
    @Published private(set) var progress = [String: Double]()
    @Published private(set) var refreshing = false
    @Published var notice: String?
    private var jobs = [String: Task<Void, Never>]()
    private let root: URL
    private let endpoint: URL?
    private let fixtures: URL?
    private let keyData: Data
    private var signed = Data()
    private static let session = URLSession(configuration: .ephemeral)
    var items: [SkinItem] {
        let listed = Set(catalog.map(\.id))
        let current = catalog.map { item in
            if let local = installed[item.id], local.version > item.version { return local }
            return item
        }
        return current + installed.values.filter { !listed.contains($0.id) }.sorted { $0.id < $1.id }
    }
    enum Event: String { case launch, install, update, preview, apply, play, remove }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
    private static let reporting = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private let consentStore: UserDefaults?
    private let consentKey: String
    private var installationHistory: InstallationHistory {
        get {
            guard let bytes = consentStore?.data(forKey: consentKey + ".installations"),
                let state = try? JSONDecoder().decode(InstallationHistory.self, from: bytes) else {
                return InstallationHistory()
            }
            return state
        }
        set { consentStore?.set(try? JSONEncoder().encode(newValue), forKey: consentKey + ".installations") }
    }
    private var uploads = [UUID: URLSessionDataTask]()
    @Published private(set) var sharesUsage: Bool
    func setSharing(_ enabled: Bool) {
        sharesUsage = enabled
        consentStore?.set(enabled, forKey: consentKey)
        if !enabled {
            for task in uploads.values { task.cancel() }
            uploads.removeAll()
            installationHistory.stopSharing()
        }
    }
    func recordInstallation(_ copy: InstalledCopy, automatic: Bool) {
        guard consentStore != nil,
            let report = installationHistory.observe(copy, sharing: sharesUsage, automatic: automatic)
        else { return }
        send(report, receipt: report.receipt)
    }
    func record(_ event: Event, item: SkinItem? = nil) {
        struct Report: Encodable {
            let event, app: String
            let skin: String?
            let version: Int?
        }
        let payload = Report(
            event: event.rawValue,
            app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            skin: item?.id, version: item?.version)
        send(payload)
    }
    private func send(_ payload: some Encodable, receipt: String? = nil) {
        guard let endpoint, sharesUsage, consentStore != nil,
            endpoint.scheme == "https" || (endpoint.scheme == "http" && endpoint.host == "127.0.0.1"), uploads.count < 8
        else { return }
        var request = URLRequest(url: endpoint.appending(path: "events"), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("LongRun", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONEncoder().encode(payload)
        let id = UUID()
        let task = Self.reporting.dataTask(with: request) { [weak self] _, response, error in
            let accepted = error == nil && (response as? HTTPURLResponse)?.statusCode == 200
            Task { @MainActor in
                guard let self, self.uploads.removeValue(forKey: id) != nil else { return }
                if accepted, let receipt { self.installationHistory.confirm(receipt) }
            }
        }
        uploads[id] = task
        task.resume()
    }

    init(demo: Bool) {
        let env = ProcessInfo.processInfo.environment
        fixtures = demo ? env["LONGRUN_SKIN_FIXTURES"].map { URL(fileURLWithPath: $0) } : nil

        let base = Bundle.main.object(forInfoDictionaryKey: "LongRunServiceBaseURL") as? String
        let source = env["LONGRUN_SKIN_URL"] ?? base.map { $0 + "/v1/skins" }
        endpoint = source.flatMap { value -> URL? in
            guard let url = URL(string: value), let host = url.host, !host.isEmpty,
                url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                url.scheme == "https" || (url.scheme == "http" && host == "127.0.0.1")
            else { return nil }
            return url
        }
        let consentKey = "metrics.optIn.v1." + (endpoint?.absoluteString ?? "offline")
        self.consentKey = consentKey
        consentStore = demo || endpoint == nil ? nil : .standard
        sharesUsage = consentStore != nil && (consentStore?.object(forKey: consentKey) as? Bool ?? true)
        // A local demo uses a temporary key and a separate, disposable library.
        let localDemo = demo && endpoint?.host == "127.0.0.1" && fixtures == nil
        if localDemo, let path = env["LONGRUN_DEMO_SKIN_DIR"], let key = env["LONGRUN_DEMO_SKIN_PUBLIC_KEY"],
            let raw = Data(base64Encoded: key)
        {
            root = URL(fileURLWithPath: path).appending(path: "DemoSkins")
            keyData = raw
        } else {
            root = URL.applicationSupportDirectory.appending(path: demo ? "LongRunDemo/Skins" : "LongRun/Skins")
            keyData = SkinItem.publicKey
        }
        if let fixtures {
            // Only the offline demo fixtures use this key. Network catalogs keep their own trust root.
            let fixtureKey = Data(base64Encoded: "U2RfpAVJKBHBJcW4IsAUKjz+KbYNS/9liDYLaRehL28=")!
            catalog =
                (try? SkinItem.catalog(Data(contentsOf: fixtures.appending(path: "fixtures.json")), keyData: fixtureKey))
                ?? []
            for item in catalog { installed[item.id] = item }
            return
        }
        let fm = FileManager.default
        if let data = try? Data(contentsOf: root.appending(path: "catalog.json")),
            let rows = try? SkinItem.catalog(data, keyData: keyData)
        {
            signed = data; catalog = rows
        }
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where dir.hasDirectoryPath && dir.lastPathComponent != "_covers" {
            if let data = try? Data(contentsOf: dir.appending(path: "current.json")),
                let row = try? SkinItem.catalog(data, keyData: keyData).first(where: { $0.id == dir.lastPathComponent }
                ),
                row.files.keys.allSatisfy({ fm.fileExists(atPath: location(row, $0).path) })
            {
                installed[row.id] = row
            }
        }
    }

    private func location(_ item: SkinItem, _ slot: String) -> URL {
        if let fixtures {
            let covers = ["Dragon": "Starfall", "Whale": "Smash", "Eclipse": "Nightfall", "Eyes": "Awakening"]
            if slot == "Video" { return fixtures.appending(path: item.id + ".mp4") }
            let stem = slot == "cover" ? covers[item.id] ?? item.id + "Cover" : slot
            return fixtures.appending(path: stem + ".png")
        }
        return root.appending(path: "\(item.id)/\(item.version)/" + SkinItem.filename(slot))
    }
    func files(_ id: String) -> [String: URL] {
        guard let item = installed[id] else { return [:] }
        return Dictionary(uniqueKeysWithValues: item.files.keys.map { ($0, location(item, $0)) })
    }
    nonisolated private static func fetch(
        _ url: URL, limit: Int, report: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Data {
        let (tmp, response) = try await session.download(
            for: URLRequest(url: url, timeoutInterval: 25), delegate: SkinProgress(limit, report))
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
            try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max <= limit
        else { throw URLError(.badServerResponse) }
        return try Data(contentsOf: tmp)
    }
    func refresh() async {
        guard fixtures == nil, !refreshing else { return }
        guard let endpoint else {
            notice = "未配置皮肤服务，已安装的皮肤仍可使用。"
            return
        }
        refreshing = true; defer { refreshing = false }
        do {
            let data = try await Self.fetch(endpoint.appending(path: "catalog"), limit: 2097152)
            let rows = try SkinItem.catalog(data, keyData: keyData)
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: root.appending(path: "catalog.json"), options: .atomic)
            signed = data; catalog = rows; notice = nil
            let cache = root.appending(path: "_covers")
            let keep = Set(rows.compactMap { $0.files["cover"]?.sha256 })
            for url in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
            where url.pathExtension == "png" && !keep.contains(url.deletingPathExtension().lastPathComponent) {
                try? FileManager.default.removeItem(at: url)
            }
        } catch { if !Task.isCancelled { notice = "无法更新皮肤列表，已安装的皮肤仍可使用。" } }
    }
    // A local cover can be shown on the very first layout, before SwiftUI starts its task.
    private let posters = NSCache<NSString, NSImage>()
    func installedCover(_ item: SkinItem) -> NSImage? {
        guard installed[item.id]?.version == item.version, let asset = item.files["cover"] else { return nil }
        let key = asset.sha256 as NSString
        if let poster = posters.object(forKey: key) { return poster }
        guard let poster = NSImage(contentsOf: location(item, "cover")) else { return nil }
        posters.setObject(poster, forKey: key)
        return poster
    }
    func cover(_ item: SkinItem) async -> NSImage? {
        guard let asset = item.files["cover"] else { return nil }
        if installed[item.id]?.version == item.version { return installedCover(item) }
        let cache = root.appending(path: "_covers")
        let url = cache.appending(path: asset.sha256 + ".png")
        if let data = try? Data(contentsOf: url), (try? asset.check(data)) != nil { return NSImage(data: data) }
        guard let endpoint else { return nil }
        do {
            let data = try await Self.fetch(endpoint.appending(path: "files/" + asset.sha256), limit: asset.size)
            try asset.check(data)
            try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            return NSImage(data: data)
        } catch { return nil }
    }

    func cancel(_ id: String) { jobs[id]?.cancel() }
    func install(_ item: SkinItem) {
        let id = item.id
        guard let endpoint, fixtures == nil, jobs[id] == nil, catalog.contains(where: { $0.id == id && $0.version == item.version })
        else { return }
        progress[id] = 0; notice = nil
        jobs[id] = Task { [self, signed] in
            defer { jobs[id] = nil; progress[id] = nil }
            let fm = FileManager.default
            let folder = root.appending(path: id)
            let stage = folder.appending(path: UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            do {
                try fm.createDirectory(at: stage, withIntermediateDirectories: true)
                var received = 0
                for (slot, asset) in item.files {
                    let offset = received
                    let bytes = try await Self.fetch(
                        endpoint.appending(path: "files/" + asset.sha256), limit: asset.size
                    ) { [weak self] count in
                        Task { @MainActor in
                            if self?.progress[id] != nil {
                                self?.progress[id] = (Double(offset) + count) / Double(item.size)
                            }
                        }
                    }
                    try Task.checkCancellation()
                    try await Task.detached {
                        try await asset.stage(bytes, at: stage.appending(path: SkinItem.filename(slot)))
                    }.value
                    received += bytes.count
                    progress[id] = Double(received) / Double(item.size)
                }
                try Task.checkCancellation()
                let dest = folder.appending(path: String(item.version))
                let previous = installed[id]
                guard item.version > (previous?.version ?? 0) else { throw URLError(.badServerResponse) }
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: stage, to: dest)
                do { try signed.write(to: folder.appending(path: "current.json"), options: .atomic) } catch {
                    try? fm.removeItem(at: dest); throw error
                }
                installed[id] = item
                record(previous == nil ? .install : .update, item: item)
                if let previous { try? fm.removeItem(at: folder.appending(path: String(previous.version))) }
            } catch { if !Task.isCancelled { notice = "安装失败，请检查网络或磁盘空间后重试。" } }
        }
    }
    func remove(_ id: String) throws {
        guard fixtures == nil, jobs[id] == nil, installed[id] != nil else { return }
        try FileManager.default.removeItem(at: root.appending(path: id))
        record(.remove, item: installed[id])
        installed[id] = nil
    }
}
