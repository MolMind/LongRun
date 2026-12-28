import Foundation

@main struct CheckSkins {
    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LONGRUN_DEMO_SKIN_DIR"], env["LONGRUN_DEMO_SKIN_PUBLIC_KEY"] != nil,
            env["LONGRUN_SKIN_URL"]?.hasPrefix("http://127.0.0.1:") == true
        else { exit(1) }
        let root = URL(fileURLWithPath: path)
        let library = SkinLibrary(demo: true)
        await library.refresh()
        precondition(library.catalog.count == 8 && library.installed.isEmpty)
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
        precondition(offline.installed.count == 8 && offline.installed[first.id]?.version == 2)
        for item in offline.catalog { try offline.remove(item.id) }
        precondition(SkinLibrary(demo: true).installed.isEmpty)
        print(
            "PASS signature, cancellation, damaged download, eight installs, failed and successful updates, offline reload and uninstall"
        )
    }
}
