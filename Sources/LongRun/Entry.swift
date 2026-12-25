import AppKit
import Foundation
import LongRunCore

@main enum Entry {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let app = NSApplication.shared
        let headless =
            args.first.map { ["--render", "--self-check", "--check-startup", "--check-restart"].contains($0) } ?? false
        app.setActivationPolicy(headless ? .accessory : .regular)
        if args.first == "--render", args.count == 2 {
            do {
                try PanelReview.render(to: URL(fileURLWithPath: args[1], isDirectory: true))
                return
            } catch let failure as PanelReview.Failure { print("Panel rendering failed", failure.stage); exit(1) } catch
            { print("Panel rendering failed"); exit(1) }
        }
        if args.first == "--self-check" {
            Task {
                do { try await PanelReview.verify(); exit(0) } catch {
                    print("Panel check failed", String(describing: error)); exit(1)
                }
            }
            app.run()
            return
        }
        let demo = Bundle.main.object(forInfoDictionaryKey: "LongRunDemo") as? Bool == true || args.first == "--demo"
        let preset = demo ? (args.dropFirst().first.flatMap(DemoScenario.init) ?? .overview) : nil
        let audit = args.first == "--check-startup"
        let restart = args.first == "--check-restart"
        if audit || restart {
            let support = PrivateFiles.root.resolvingSymlinksInPath().path
            let temp = URL.temporaryDirectory.resolvingSymlinksInPath().path
            guard
                (audit && demo)
                    || (!demo && support.hasPrefix(temp + "/LongRunStartup.")
                        && (restart || !FileManager.default.fileExists(atPath: support)))
            else {
                print("Startup check requires an empty temporary home")
                exit(2)
            }
            if restart {
                guard args.count == 2, ["prepare", "restore", "migrate"].contains(args[1]) else { exit(2) }
                Task {
                    do {
                        if args[1] == "migrate" {
                            try PanelReview.checkMigration()
                        } else {
                            try await PanelReview.checkRestart(prepare: args[1] == "prepare")
                        }
                        exit(0)
                    } catch { print("Isolated restart check failed"); exit(1) }
                }
                app.run()
                return
            }
        }
        let delegate = MenuApplication(preset: preset, audit: audit)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
