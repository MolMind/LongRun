import CryptoKit
import Foundation

@main enum CheckUpdate {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { exit(2) }
        let key = Data(base64Encoded: args[1])!
        let envelope = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        let release = try ClientRelease.verified(envelope, key: key)
        let archive = URL(fileURLWithPath: args[3])
        try UpdateInstaller.verify(archive, release: release)
        var modified = try JSONSerialization.jsonObject(with: envelope) as! [String: String]
        var payload = try JSONSerialization.jsonObject(with: Data(base64Encoded: modified["payload"]!)!) as! [String: Any]
        payload["minimumBuild"] = release.minimumBuild == 1 ? release.build : 1
        modified["payload"] = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]).base64EncodedString()
        let changed = try JSONSerialization.data(withJSONObject: modified)
        guard (try? ClientRelease.verified(changed, key: key)) == nil,
            (try? ClientRelease.verified(envelope, key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)) == nil,
            (try? UpdateInstaller.verify(URL(fileURLWithPath: args[2]), release: release)) == nil
        else { fatalError("Invalid signature or damaged archive accepted") }
        print("PASS signed manifest, wrong key, tampered policy and damaged archive")
        let root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let app = root.appending(path: "LongRun.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: app.appending(path: "old"))
        try UpdateInstaller.install(archive, release: release, replacing: app, restart: false)
        guard Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String == String(release.build),
            !FileManager.default.fileExists(atPath: app.appending(path: "old").path)
        else { fatalError("Failed to swap the test app") }
        print("PASS read-only attach, signature, build and atomic replacement at", root.path)
    }
}
