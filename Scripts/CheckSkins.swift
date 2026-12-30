import Foundation

@main struct CheckSkins {
    private static func checkInstallHistory(root: URL) throws {
        let version = "0.2.62"
        let official = URL(string: "https://molmind.cn/LongRun/LongRun-0.2.62.dmg?ignored=1")!
        let page = URL(string: "https://molmind.cn/LongRun/zh.html")!
        let other = URL(string: "https://github.com/MolMind/LongRun/releases/")!
        precondition(InstalledCopy.classify(data: official, origin: other, version: version) == .website)
        precondition(InstalledCopy.classify(data: other, origin: page, version: version) == .other)
        precondition(InstalledCopy.classify(data: nil, origin: page, version: version) == .website)
        precondition(InstalledCopy.classify(data: nil, origin: nil, version: version) == .unknown)
        precondition(InstalledCopy.classify(data: official, origin: nil, version: "0.2.99") == .other)
        let app = root.appending(path: "Applications/LongRun.app")
        let exe = app.appending(path: "test")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: exe)
        let metadata = try PropertyListEncoder().encode([official.absoluteString, page.absoluteString])
        let status = metadata.withUnsafeBytes {
            setxattr(app.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, $0.count, 0, 0)
        }
        precondition(status == 0)
        let original = InstalledCopy.inspect(app: app, executable: exe, version: version)!
        precondition(original.source == .website)
        precondition(InstalledCopy.inspect(app: app, executable: exe, version: version)?.marker == original.marker)
        precondition(InstalledCopy.inspect(app: root.appending(path: "Test.app"), executable: exe, version: version) == nil)
        try Data("copy".utf8).write(to: exe, options: .atomic)
        let replaced = InstalledCopy.inspect(app: app, executable: exe, version: version)!
        precondition(original.marker != replaced.marker)
        let now = Date()
        var state = InstallationHistory()
        let report = state.observe(original, sharing: true, automatic: false, now: now)!
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as! [String: Any]
        precondition(Set(wire.keys) == ["event", "app", "source", "client", "receipt"])
        precondition(state.observe(original, sharing: true, automatic: false)?.receipt == report.receipt)
        state.confirm(report.receipt)
        precondition(state.observe(original, sharing: true, automatic: false) == nil)
        let new = state.observe(replaced, sharing: true, automatic: false)!
        precondition(report.client == new.client && report.receipt != new.receipt)
        state.confirm(report.receipt)
        precondition(state.observe(replaced, sharing: true, automatic: false)?.receipt == new.receipt)
        state.stopSharing()
        precondition(state.observe(replaced, sharing: true, automatic: false) == nil)
        let fresh = InstalledCopy(marker: "new", version: version, source: .website)
        let freshReport = state.observe(fresh, sharing: true, automatic: false)!
        precondition(freshReport.client != new.client)
        let later = now.addingTimeInterval(91 * 86400)
        precondition(state.observe(fresh, sharing: true, automatic: false, now: later) == nil)
        let updated = InstalledCopy(marker: "update", version: "0.2.63", source: .unknown)
        precondition(state.observe(updated, sharing: true, automatic: true) == nil)
        precondition(state.observe(updated, sharing: true, automatic: false) == nil)
        print("PASS source attribution, installed copy, retries, reinstallation, sharing reset and automatic updates")
    }

    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LONGRUN_DEMO_SKIN_DIR"], env["LONGRUN_DEMO_SKIN_PUBLIC_KEY"] != nil,
            env["LONGRUN_SKIN_URL"]?.hasPrefix("http://127.0.0.1:") == true
        else { exit(1) }
        let root = URL(fileURLWithPath: path)
        guard env["CFFIXED_USER_HOME"] == path else { exit(1) }
        try checkInstallHistory(root: root)
        func metrics() async throws -> [[String: Any]] {
            var request = URLRequest(url: URL(string: env["LONGRUN_SKIN_URL"]!)!.appending(path: "metrics"))
            request.setValue("Bearer " + env["LONGRUN_TEST_SKIN_ADMIN"]!, forHTTPHeaderField: "Authorization")
            let (data, _) = try await URLSession.shared.data(for: request)
            return (try JSONSerialization.jsonObject(with: data) as! [String: Any])["rows"] as! [[String: Any]]
        }
        func count() async throws -> Int {
            try await metrics().reduce(0) { $0 + ($1["total"] as! Int) }
        }
        let reporter = SkinLibrary(demo: false)
        precondition(reporter.sharesUsage)
        reporter.record(.launch)
        for _ in 0..<50 {
            if try await count() > 0 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let firstApp = InstalledCopy(marker: "first", version: "0.2.62", source: .website)
        let replacement = InstalledCopy(marker: "second", version: "0.2.62", source: .website)
        reporter.recordInstallation(firstApp, automatic: false)
        reporter.recordInstallation(firstApp, automatic: false)
        reporter.recordInstallation(replacement, automatic: false)
        for _ in 0..<60 {
            if try await count() >= 3 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let stats = try await metrics()
        let installs = stats.first { $0["event"] as? String == "site_install" }
        precondition(installs?["total"] as? Int == 2 && installs?["unique"] as? Int == 1)
        let restarted = SkinLibrary(demo: false)
        restarted.recordInstallation(replacement, automatic: false)
        reporter.setSharing(false)
        let disabled = InstalledCopy(marker: "disabled", version: "0.2.62", source: .website)
        reporter.recordInstallation(disabled, automatic: false)
        reporter.setSharing(true)
        reporter.recordInstallation(disabled, automatic: false)
        reporter.setSharing(false)
        reporter.record(.launch)
        precondition(!SkinLibrary(demo: false).sharesUsage)
        let library = SkinLibrary(demo: true)
        precondition(!library.sharesUsage)
        library.setSharing(true)
        library.record(.launch)
        library.recordInstallation(firstApp, automatic: false)
        await library.refresh()
        precondition(Set(library.catalog.map(\.template)) == Set(SkinTheme.allCases) && library.installed.isEmpty)
        let movies = library.catalog.filter { $0.template == .video }
        precondition(movies.map(\.id) == ["Kon", "Makima", "Blossom"] && movies.map(\.duration) == [7, 6, 6.5])
        let catalogURL = root.appending(path: "DemoSkins/catalog.json")
        let data = try Data(contentsOf: catalogURL)
        var forged = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        forged["signature"] = Data(repeating: 0, count: 64).base64EncodedString()
        try JSONSerialization.data(withJSONObject: forged).write(to: catalogURL)
        precondition(SkinLibrary(demo: true).catalog.isEmpty)
        try data.write(to: catalogURL)
        let first = library.catalog[0]
        library.install(first)
        library.cancel(first.id)
        while library.progress[first.id] != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(library.installed.isEmpty)
        let blob = root.appending(path: "market/" + first.files[first.template.rawValue]!.sha256)
        var png = try Data(contentsOf: blob)
        png[40] ^= 1
        try png.write(to: blob)
        library.install(first)
        while library.progress[first.id] != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(library.installed.isEmpty && library.notice != nil)
        png[40] ^= 1
        try png.write(to: blob)
        for item in movies {
            let cover = await library.cover(item)
            precondition(cover != nil && !FileManager.default.fileExists(atPath: root.appending(path: "DemoSkins/" + item.id).path))
        }
        let movieBlob = root.appending(path: "market/" + movies[0].files["Video"]!.sha256)
        let original = try Data(contentsOf: movieBlob)
        try Data(original.dropLast()).write(to: movieBlob)
        library.install(movies[0])
        while library.progress[movies[0].id] != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(library.installed.isEmpty && library.notice != nil)
        try original.write(to: movieBlob)
        for item in library.catalog {
            let cover = await library.cover(item)
            precondition(cover != nil)
            library.install(item)
            while library.progress[item.id] != nil { try await Task.sleep(for: .milliseconds(10)) }
            precondition(library.installed[item.id] != nil)
        }
        // Publish a second revision through the same authenticated API as the dashboard.
        let manage = URL(string: env["LONGRUN_SKIN_URL"]!)!.appending(path: "manage")
        func post(_ body: [String: Any]) async throws {
            var request = URLRequest(url: manage)
            request.httpMethod = "POST"
            request.setValue("Bearer " + env["LONGRUN_TEST_SKIN_ADMIN"]!, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (_, response) = try await URLSession.shared.data(for: request)
            precondition((response as? HTTPURLResponse)?.statusCode == 200)
        }
        let files = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first.files))
        try await post([
            "id": first.id, "action": "draft", "base": 1, "live": 1, "template": first.template.rawValue,
            "name": "更新测试", "edition": first.edition, "files": files,
        ])
        try await post(["id": first.id, "action": "publish", "base": 2, "live": 1, "version": 2])
        await library.refresh()
        let updated = library.catalog[0]
        precondition(updated.version == 2)
        try Data().write(to: blob)
        library.install(updated)
        while library.progress[first.id] != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(SkinLibrary(demo: true).installed[first.id]?.version == 1)
        try png.write(to: blob)
        library.install(updated)
        while library.progress[first.id] != nil { try await Task.sleep(for: .milliseconds(10)) }
        let offline = SkinLibrary(demo: true)
        precondition(offline.installed.count == library.catalog.count && offline.installed[first.id]?.version == 2)
        for item in movies {
            let url = offline.files(item.id)["Video"]!
            let bytes = try Data(contentsOf: url)
            precondition(url.pathExtension == "mp4" && bytes.count == item.files["Video"]?.size)
        }
        for item in offline.catalog { try offline.remove(item.id) }
        precondition(SkinLibrary(demo: true).installed.isEmpty)
        let sent = try await count()
        precondition(sent == 3)
        print("PASS default usage reporting, persisted opt-out and demo isolation")
        print(
            "PASS signature, cancellation, damaged download, \(offline.catalog.count) installs, failed and successful updates, offline reload and uninstall"
        )
    }
}
