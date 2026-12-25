import Foundation
import LongRunCore
import Darwin

/// Recovers only usage metadata from isolated desktop rollouts.
package enum SavedUsage {
    private struct Line: Decodable {
        let type: String
        let timestamp: String?
        let payload: Payload?
    }

    private struct Payload: Decodable {
        let id: String?
        let cwd: String?
        let originator: String?
        let source: String?
        let creator_user_id: String?
        let creator_account_id: String?
        let type: String?
        let turn_id: String?
        let info: Usage?
    }

    private struct Usage: Decodable {
        struct Total: Decodable { let total_tokens: Int }
        let total_token_usage: Total
    }

    package static func read(_ profiles: [Profile], at now: Date) -> [SavedWindowUsage] {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey,
        ]
        var budget = 96 * 1024 * 1024
        let earliest = ReviewDay.index(now) - 13
        let start = Date(timeIntervalSince1970: Double(earliest) * 86400)
        var samples = [SavedWindowUsage]()
        for profile in profiles {
            guard profile.source == nil, !profile.needsLogin,
                  let home = try? ProfileHome(id: profile.id, createIfMissing: false) else { continue }
            let sessions = home.home.appending(path: "sessions")
            guard ownedDirectory(sessions),
                  let files = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: Array(keys),
                                                              options: [.skipsHiddenFiles])
            else { continue }
            for case let file as URL in files {
                guard !Task.isCancelled, budget > 0 else { return samples }
                guard let values = try? file.resourceValues(forKeys: keys) else { continue }
                if values.isSymbolicLink == true || (values.isDirectory == true && !ownedDirectory(file)) {
                    files.skipDescendants()
                    continue
                }
                guard values.isRegularFile == true, file.lastPathComponent.hasPrefix("rollout-"),
                    file.pathExtension == "jsonl", let size = values.fileSize, size > 0,
                    size <= min(budget, 32 * 1024 * 1024), (values.contentModificationDate ?? .distantPast) >= start
                else { continue }
                budget -= size
                guard let data = readRollout(file, size: size),
                    let sample = parse(data, for: profile, at: now, from: earliest) else { continue }
                samples.append(sample)
            }
        }
        return samples
    }

    private static func ownedDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            && info.st_uid == getuid() && (info.st_mode & 0o022) == 0
    }

    private static func readRollout(_ url: URL, size: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o022) == 0 else { return nil }
        return try? handle.read(upToCount: size)
    }

    static func parse(_ data: Data, for profile: Profile, at now: Date, from earliest: Int) -> SavedWindowUsage? {
        let lines = data.split(separator: 10)
        let decoder = JSONDecoder()
        guard let first = lines.first, let header = try? decoder.decode(Line.self, from: Data(first)),
            header.type == "session_meta", let meta = header.payload, meta.originator == "longrun",
            ["vscode", "appServer"].contains(meta.source), let id = meta.id, UUID(uuidString: id) != nil,
            let cwd = meta.cwd, !cwd.isEmpty, let user = meta.creator_user_id, let account = meta.creator_account_id,
            PrivateFiles.fingerprint(user) == profile.owner, PrivateFiles.fingerprint(account) == profile.account
        else { return nil }
        let target = Target(environment: .isolated(profile.id), host: "saved", account: profile.account,
                            workspace: PrivateFiles.fingerprint(cwd), thread: id)
        let dateFormat = ISO8601DateFormatter()
        dateFormat.formatOptions.insert(.withFractionalSeconds)
        let wholeSeconds = ISO8601DateFormatter()
        var totalsByDay = [Int: GuardUsage]()
        var tokens: Int?
        var turns = Set<String>()
        var turn = ""
        var checkpoint = Date.distantPast
        for line in lines.dropFirst() {
            guard let row = try? decoder.decode(Line.self, from: Data(line)), row.type == "event_msg",
                let event = row.payload, event.type == "task_started" || event.type == "token_count",
                let timestamp = row.timestamp,
                let date = dateFormat.date(from: timestamp) ?? wholeSeconds.date(from: timestamp),
                date >= checkpoint, date <= now
            else { continue }
            let day = ReviewDay.index(date)
            if event.type == "task_started", let id = event.turn_id, !id.isEmpty, turns.insert(id).inserted {
                turn = id
                if day >= earliest { totalsByDay[day, default: GuardUsage()].requests += 1 }
            } else if let total = event.info?.total_token_usage.total_tokens,
                      total >= (tokens ?? 0), total <= 1_000_000_000_000 {
                let delta = total - (tokens ?? 0)
                tokens = total
                if day >= earliest {
                    totalsByDay[day, default: GuardUsage()].tokens = (totalsByDay[day]?.tokens ?? 0) + delta
                }
            }
            checkpoint = date
        }
        guard !totalsByDay.isEmpty else { return nil }
        return SavedWindowUsage(target: target, days: totalsByDay, checkpoint: checkpoint, turn: turn, tokens: tokens)
    }
}
