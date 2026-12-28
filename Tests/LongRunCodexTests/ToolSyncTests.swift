import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

struct ToolSyncTests {
    @Test func copiesOnlyMissingToolsAcrossExistingDirectories() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let source = try ProfileHome(id: UUID(), testingIn: root)
        let destination = try ProfileHome(id: UUID(), testingIn: root)
        func write(_ profile: ProfileHome, _ path: String, _ text: String) throws {
            let file = profile.home.appending(path: path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o755])
            try Data(text.utf8).write(to: file)
        }
        let plugin = "plugins/cache/market/new/1/.codex-plugin/plugin.json"
        let skill = "skills/test/SKILL.md"
        try write(source, plugin, "plugin")
        try write(source, skill, "new")
        try write(source, "skills/existing/SKILL.md", "source")
        try write(destination, "skills/existing/SKILL.md", "destination")
        try write(destination, "plugins/cache/market/existing/1/README", "destination")
        let excluded = ["config.toml", "auth.json", "plugins/auth.json", "skills/test/.env", "skills/test/auth.json"]
        for path in excluded { try write(source, path, "local") }
        try destination.copyMissingTools(from: source)
        try write(source, skill, "changed")
        try destination.copyMissingTools(from: source)
        for (path, text) in [(skill, "new"), (plugin, "plugin"), ("skills/existing/SKILL.md", "destination")] {
            #expect(try Data(contentsOf: destination.home.appending(path: path)) == Data(text.utf8))
        }
        for path in excluded { #expect(!manager.fileExists(atPath: destination.home.appending(path: path).path)) }
    }

    @Test func refusesLinkedRootsAndNeverPublishesPartialTools() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let source = try ProfileHome(id: UUID(), testingIn: root)
        let destination = try ProfileHome(id: UUID(), testingIn: root)
        let skills = try PrivateFiles.directory(source.home.appending(path: "skills"))
        let tool = try PrivateFiles.directory(skills.appending(path: "sample"))
        try PrivateFiles.write(Data("example".utf8), to: tool.appending(path: "SKILL.md"))
        let target = destination.home.appending(path: "skills")
        try manager.createSymbolicLink(at: target, withDestinationURL: destination.work)
        #expect(throws: StorageError.unsafePath) { try destination.copyMissingTools(from: source) }
        #expect(try manager.contentsOfDirectory(atPath: destination.work.path).isEmpty)
        try manager.removeItem(at: target)
        try manager.createSymbolicLink(at: tool.appending(path: "link"), withDestinationURL: source.home)
        #expect(throws: StorageError.unsafePath) { try destination.copyMissingTools(from: source) }
        #expect(!manager.fileExists(atPath: target.appending(path: "sample").path))
        #expect(try manager.contentsOfDirectory(atPath: destination.temp.path).isEmpty)
    }
}
