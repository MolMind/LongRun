import CoreServices
import CryptoKit
import Darwin
import Foundation

/// Local file identity distinguishes a new copy from a normal restart. It never goes over the wire.
struct InstalledCopy {
    enum Source: String, Codable { case website, other, unknown }
    let marker: String
    let version: String
    let source: Source

    static func current() -> Self? {
        let bundle = Bundle.main
        guard bundle.bundleIdentifier == "com.molmind.LongRun",
            let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            let executable = bundle.executableURL else { return nil }
        return inspect(app: bundle.bundleURL, executable: executable, version: version)
    }

    static func inspect(app: URL, executable: URL, version: String) -> Self? {
        let url = app.resolvingSymlinksInPath()
        let roots = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        guard url.pathExtension == "app",
            roots.contains(where: { url.path.hasPrefix($0.resolvingSymlinksInPath().path + "/") }),
            !url.path.contains("/AppTranslocation/"),
            version.wholeMatch(of: /[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,5}/) != nil,
            let properties = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey, .quarantinePropertiesKey]),
            properties.volumeIsReadOnly == false,
            let fields = try? FileManager.default.attributesOfItem(atPath: executable.path),
            let inode = fields[.systemFileNumber] as? NSNumber, let created = fields[.creationDate] as? Date
        else { return nil }
        let local = "\(version):\(inode):\(created.timeIntervalSince1970)"
        let marker = Data(SHA256.hash(data: Data(local.utf8))).base64EncodedString()
        let quarantine = properties.quarantineProperties
        let download = quarantine?[kLSQuarantineDataURLKey as String] as? URL
        let origin = quarantine?[kLSQuarantineOriginURLKey as String] as? URL
        let data = download?.isFileURL == false ? download : whereFrom(url)
        let source = classify(data: data, origin: origin, version: version)
        return Self(marker: marker, version: version, source: source)
    }

    // Some browser/Finder combinations preserve only this attribute on the copied app.
    // The first entry is the download URL. Never inspect the user's Downloads directory.
    private static func whereFrom(_ app: URL) -> URL? {
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        let count = bytes.withUnsafeMutableBytes {
            getxattr(app.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, $0.count, 0, 0)
        }
        guard count > 0,
            let urls = try? PropertyListDecoder().decode([String].self, from: Data(bytes.prefix(count))),
            let first = urls.first, let url = URL(string: first),
            ["https", "http"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }

    /// Prefer the actual download over the referring page. A link to GitHub on the website
    /// must not turn a GitHub download into a website install.
    static func classify(data: URL?, origin: URL?, version: String) -> Source {
        func official(_ url: URL) -> Bool {
            url.scheme?.lowercased() == "https" && url.host?.lowercased() == "molmind.cn"
                && (url.port == nil || url.port == 443)
        }
        if let data, !data.isFileURL {
            return official(data) && data.path == "/LongRun/LongRun-\(version).dmg" ? .website : .other
        }
        guard let origin, !origin.isFileURL else { return .unknown }
        if official(origin) && ["/LongRun", "/LongRun/index.html", "/LongRun/en.html", "/LongRun/zh.html",
                                 "/LongRun/LongRun-\(version).dmg"].contains(origin.path) {
            return .website
        }
        return .other
    }
}

struct InstallationHistory: Codable {
    struct Report: Codable, Sendable {
        let event: String
        let app: String
        let source: InstalledCopy.Source
        let client: String
        let receipt: String
    }

    private var observed: [String] = []
    private var client: String?
    private var expires: Date?
    private var pending: Report?
    private var retryUntil: Date?

    mutating func stopSharing() {
        client = nil
        expires = nil
        pending = nil
        retryUntil = nil
    }

    mutating func observe(_ copy: InstalledCopy, sharing: Bool, automatic: Bool, now: Date = Date()) -> Report? {
        if !sharing || (expires ?? .distantFuture) <= now { stopSharing() }
        if observed.contains(copy.marker) {
            guard observed.last == copy.marker, let retryUntil, retryUntil > now else { return nil }
            return pending
        }
        observed = Array((observed + [copy.marker]).suffix(16))
        pending = nil
        retryUntil = nil
        guard sharing, !automatic else { return nil }
        func random() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
        if client == nil {
            client = random()
            expires = now.addingTimeInterval(90 * 86400)
        }
        guard let client else { return nil }
        pending = Report(event: "app_install", app: copy.version, source: copy.source, client: client, receipt: random())
        retryUntil = now.addingTimeInterval(86400)
        return pending
    }

    mutating func confirm(_ receipt: String) {
        if pending?.receipt == receipt { pending = nil; retryUntil = nil }
    }
}
