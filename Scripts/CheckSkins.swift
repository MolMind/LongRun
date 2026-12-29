import Foundation

@main struct CheckSkins {
    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LONGRUN_DEMO_SKIN_DIR"], env["LONGRUN_DEMO_SKIN_PUBLIC_KEY"] != nil,
            env["LONGRUN_SKIN_URL"]?.hasPrefix("http://127.0.0.1:") == true
        else { exit(1) }
        let root = URL(fileURLWithPath: path)
        guard env["CFFIXED_USER_HOME"] == path else { exit(1) }
        func count() async throws -> Int {
            var request = URLRequest(url: URL(string: env["LONGRUN_SKIN_URL"]!)!.appending(path: "metrics"))
            request.setValue("Bearer " + env["LONGRUN_TEST_SKIN_ADMIN"]!, forHTTPHeaderField: "Authorization")
            let (data, _) = try await URLSession.shared.data(for: request)
            let rows = (try JSONSerialization.jsonObject(with: data) as! [String: Any])["rows"] as! [[String: Any]]
            return rows.reduce(0) { $0 + ($1["total"] as! Int) }
        }
        let reporter = SkinLibrary(demo: false)
        precondition(reporter.sharesUsage)
        reporter.record(.launch)
        for _ in 0..<50 {
            if try await count() > 0 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        reporter.setSharing(false)
        reporter.record(.launch)
        precondition(!SkinLibrary(demo: false).sharesUsage)
        let library = SkinLibrary(demo: true)
        precondition(!library.sharesUsage)
        library.setSharing(true)
        library.record(.launch)
        await library.refresh()
        precondition(Set(library.catalog.map(\.template)) == Set(SkinTheme.allCases) && library.installed.isEmpty)
        let movies = library.catalog.filter { $0.template == .video }
        precondition(movies.map(\.id) == ["Kon", "Makima"] && movies.map(\.duration) == [7, 6])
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
        precondition(sent == 1)
        print("PASS default usage reporting, persisted opt-out and demo isolation")
        print(
            "PASS signature, cancellation, damaged download, \(offline.catalog.count) installs, failed and successful updates, offline reload and uninstall"
        )
    }
}
