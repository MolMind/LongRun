import AppKit
import CryptoKit
import Darwin
import Foundation

struct ClientRelease: Decodable, Equatable, Sendable {
    let revision: Int64
    let version: String
    let build: Int
    let minimumBuild: Int
    let bytes: Int64
    let sha256: String

    static let endpoint: URL? = {
        guard let base = Bundle.main.object(forInfoDictionaryKey: "LongRunServiceBaseURL") as? String,
            let url = URL(string: base), url.scheme == "https", url.host != nil,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { return nil }
        return url.appending(path: "updates", directoryHint: .isDirectory)
    }()
    static let publicKey = (Bundle.main.object(forInfoDictionaryKey: "LongRunUpdatePublicKey") as? String)
        .flatMap { Data(base64Encoded: $0) } ?? Data()
    var archive: URL? { Self.endpoint?.appending(path: "LongRun-\(version).dmg") }

    static func verified(_ data: Data, key: Data = publicKey) throws -> Self {
        struct Envelope: Decodable {
            let payload: Data
            let signature: Data
        }
        guard data.count <= 8192 else { throw UpdateFailure.invalid }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        let signingKey = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        guard signingKey.isValidSignature(envelope.signature, for: envelope.payload) else { throw UpdateFailure.invalid }
        let release = try JSONDecoder().decode(Self.self, from: envelope.payload)
        guard release.version.wholeMatch(of: /[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,5}/) != nil,
            release.revision > 0, release.build > 0, (1...release.build).contains(release.minimumBuild),
            (1...250_000_000).contains(release.bytes),
            release.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil
        else { throw UpdateFailure.invalid }
        return release
    }
}

enum UpdateFailure: LocalizedError {
    case invalid, install

    var errorDescription: String? {
        switch self {
        case .invalid: "更新文件验证失败，请重试。"
        case .install: "无法替换当前应用。请将 LongRun 安装到可写的位置，或下载安装包手动更新。"
        }
    }
}

private final class UpdateDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    let limit: Int64
    let report: @Sendable (Double) -> Void

    init(limit: Int64, report: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.limit = limit
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > limit {
            downloadTask.cancel()
        } else {
            report(Double(totalBytesWritten) / Double(limit))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    static func fetch(_ url: URL, limit: Int64, report: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let delegate = UpdateDownload(limit: limit, report: report)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (file, response) = try await session.download(for: request, delegate: delegate)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
            let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) <= limit
        else {
            try? FileManager.default.removeItem(at: file)
            throw UpdateFailure.invalid
        }
        return file
    }
}

@MainActor final class ClientUpdate: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, downloading(Double), verifying, ready, installing, failed(String)

        func showsCard(required: Bool) -> Bool {
            switch self {
            case .idle, .checking: required
            case .downloading, .verifying, .ready, .installing, .failed: true
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var required = false
    @Published private(set) var release: ClientRelease?
    private(set) var replaced = false
    let enabled: Bool
    private let build: Int
    private var task: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var manualCheck = false
    private var archive: URL?
    private var policy: ClientRelease?
    private static let policyKey = "LongRun.signedUpdatePolicy.v1"
    private static let installedKey = "LongRun.installedByUpdater.v1"
    var showRequired: (() -> Void)?
    var checkFeedback: ((String) -> Void)?

    func consumeUpdateMarker() -> Bool {
        let saved = UserDefaults.standard.integer(forKey: Self.installedKey)
        UserDefaults.standard.removeObject(forKey: Self.installedKey)
        return enabled && build == saved
    }

    init(enabled: Bool) {
        build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        self.enabled = enabled && build > 0 && ClientRelease.endpoint != nil && ClientRelease.publicKey.count == 32
            && Bundle.main.bundleIdentifier == "com.molmind.LongRun"
        if self.enabled, let data = UserDefaults.standard.data(forKey: Self.policyKey),
            let saved = try? ClientRelease.verified(data)
        {
            policy = saved
            required = build < saved.minimumBuild
            release = saved.build > build ? saved : nil
            if required { phase = .checking }
        }
    }

    func start() {
        guard enabled, timer == nil else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            while !Task.isCancelled {
                self?.check(manual: false)
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    func check(manual: Bool = true) {
        guard enabled else {
            if manual { checkFeedback?("当前版本未启用在线更新。") }
            return
        }
        guard phase != .installing else { return }
        if task != nil {
            // A manual request can join an in-flight background check.
            if manual && phase == .checking { manualCheck = true }
            return
        }
        manualCheck = manual
        hideTask?.cancel()
        phase = .checking
        task = Task { [weak self] in await self?.fetchRelease() }
    }

    private func fetchRelease() async {
        defer {
            task = nil
            manualCheck = false
        }
        do {
            guard let endpoint = ClientRelease.endpoint else { return }
            let manifest = try await UpdateDownload.fetch(endpoint.appending(path: "latest.json"), limit: 8192)
            defer { try? FileManager.default.removeItem(at: manifest) }
            let data = try Data(contentsOf: manifest)
            let latest = try ClientRelease.verified(data)
            if let policy, latest != policy, latest.revision <= policy.revision { throw UpdateFailure.invalid }
            policy = latest
            UserDefaults.standard.set(data, forKey: Self.policyKey)
            required = build < latest.minimumBuild
            if required { showRequired?() }
            guard latest.build > build else {
                discardArchive()
                release = nil
                phase = .idle
                if manualCheck { checkFeedback?("LongRun 已是最新版本。") }
                return
            }
            if latest == release, archive != nil {
                phase = .ready
                return
            }
            discardArchive()
            release = latest
            phase = .downloading(0)
            guard let archiveURL = latest.archive else { throw UpdateFailure.invalid }
            let result = try await UpdateDownload.fetch(archiveURL, limit: latest.bytes) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, case .downloading(let previous) = self.phase, fraction >= previous else { return }
                    self.phase = .downloading(fraction)
                }
            }
            defer { if archive != result { try? FileManager.default.removeItem(at: result) } }
            phase = .verifying
            try await Task.detached { try UpdateInstaller.verify(result, release: latest) }.value
            archive = result
            phase = .ready
        } catch {
            if archive != nil {
                phase = .ready
                return
            }
            let reason = (error as? UpdateFailure)?.errorDescription ?? "暂时无法连接更新服务。请稍后重试。"
            if phase == .checking && !required {
                phase = .idle
                if manualCheck { checkFeedback?(reason) }
                return
            }
            phase = .failed(reason)
            if !required { hideStatus() }
        }
    }

    private func hideStatus() {
        hideTask = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(6))) != nil else { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        guard !required else { return }
        if case .failed = phase { phase = .idle }
    }

    func install(restart: Bool = true) {
        guard let archive, let release, phase == .ready else { return }
        phase = .installing
        let app = Bundle.main.bundleURL
        Task {
            do {
                try await Task.detached { try UpdateInstaller.install(archive, release: release, replacing: app, restart: restart) }.value
                UserDefaults.standard.set(release.build, forKey: Self.installedKey)
                discardArchive()
                replaced = true
                if restart { NSApp.terminate(nil) } else { NSApp.reply(toApplicationShouldTerminate: true) }
            } catch {
                discardArchive()
                phase = .failed((error as? UpdateFailure)?.errorDescription ?? "安装失败，请重试或手动更新。")
                if !restart { NSApp.reply(toApplicationShouldTerminate: false) }
            }
        }
    }

    private func discardArchive() {
        if let archive { try? FileManager.default.removeItem(at: archive) }
        archive = nil
    }
}

enum UpdateInstaller {
    static func verify(_ archive: URL, release: ClientRelease) throws {
        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        var hash = SHA256()
        var bytes: Int64 = 0
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            bytes += Int64(data.count)
            guard bytes <= release.bytes else { throw UpdateFailure.invalid }
            hash.update(data: data)
        }
        guard bytes == release.bytes,
            hash.finalize().map({ String(format: "%02x", $0) }).joined() == release.sha256
        else { throw UpdateFailure.invalid }
    }

    static func install(_ archive: URL, release: ClientRelease, replacing app: URL, restart: Bool) throws {
        try verify(archive, release: release)
        let files = FileManager.default
        guard !app.path.hasPrefix("/Volumes/"), !app.path.contains("/AppTranslocation/"),
            app == app.resolvingSymlinksInPath(), app.pathExtension == "app"
        else { throw UpdateFailure.install }
        let parent = app.deletingLastPathComponent()
        let staging = parent.appending(path: ".LongRun-update-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var handedOff = false
        defer { if !handedOff { try? files.removeItem(at: staging) } }
        let mount = staging.appending(path: "image", directoryHint: .isDirectory)
        try files.createDirectory(at: mount, withIntermediateDirectories: false)
        let candidate = staging.appending(path: "LongRun.app", directoryHint: .isDirectory)
        try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, archive.path])
        do {
            try files.copyItem(at: mount.appending(path: "LongRun.app"), to: candidate)
        } catch {
            try? run("/usr/bin/hdiutil", ["detach", mount.path])
            throw error
        }
        try run("/usr/bin/hdiutil", ["detach", mount.path])
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", candidate.path])
        guard let bundle = Bundle(url: candidate), bundle.bundleIdentifier == "com.molmind.LongRun",
            bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String == String(release.build),
            bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == release.version,
            let executable = bundle.executableURL, files.isExecutableFile(atPath: executable.path)
        else { throw UpdateFailure.invalid }
        guard swap(app, candidate) else { throw UpdateFailure.install }
        let cleanup = Process()
        cleanup.executableURL = URL(fileURLWithPath: "/bin/sh")
        cleanup.arguments = ["-c", """
            while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 1; done
            if [ "$4" = yes ] && ! /usr/bin/open -n "$2"; then
                if /bin/mv "$2" "$3/failed.app" && /bin/mv "$3/LongRun.app" "$2"; then
                    /usr/bin/open -n "$2"
                fi
                exit 1
            fi
            /bin/rm -rf -- "$3"
            """, "longrun-update", String(ProcessInfo.processInfo.processIdentifier), app.path, staging.path, restart ? "yes" : "no"]
        do {
            try cleanup.run()
            handedOff = true
        } catch {
            handedOff = !swap(app, candidate)
            throw error
        }
    }

    private static func swap(_ app: URL, _ candidate: URL) -> Bool {
        renameatx_np(AT_FDCWD, app.path, AT_FDCWD, candidate.path, UInt32(RENAME_SWAP)) == 0
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure.install }
    }
}
