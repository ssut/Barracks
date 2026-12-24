import Foundation

public struct ClaudeRelease: Sendable, Equatable {
    public var version: String
    public var url: URL

    public init(version: String, url: URL) {
        self.version = version
        self.url = url
    }

    public func isNewer(than version: String) -> Bool {
        guard let mine = ClaudeVersion(self.version), let other = ClaudeVersion(version) else { return false }
        return mine > other
    }
}

public enum ClaudeReleaseFeed {
    public static let host = "downloads.claude.ai"
    static let downloadAllowance: Int64 = 1536 * 1024 * 1024
    #if arch(arm64)
    static let architecture = "arm64"
    #else
    static let architecture = "universal"
    #endif
    static let feedURL = URL(string: "https://\(host)/releases/darwin/\(architecture)/RELEASES.json")!

    struct Feed: Decodable {
        struct Entry: Decodable {
            struct Update: Decodable {
                var url: String
            }

            var version: String
            var updateTo: Update
        }

        var currentRelease: String
        var releases: [Entry]
    }

    static func parse(_ data: Data) throws -> ClaudeRelease {
        let feed: Feed
        do {
            feed = try JSONDecoder().decode(Feed.self, from: data)
        } catch {
            Log.error("claude_release.feed_malformed", ["error": String(describing: error), "bytes": String(data.count)])
            throw BarracksError.downloadFailed("the release list changed format")
        }
        guard ClaudeVersion(feed.currentRelease) != nil,
              let entry = feed.releases.first(where: { $0.version == feed.currentRelease }),
              let url = URL(string: entry.updateTo.url), url.scheme == "https", url.host() == host, url.pathExtension == "zip"
        else {
            Log.error("claude_release.feed_rejected", ["current": feed.currentRelease, "count": String(feed.releases.count)])
            throw BarracksError.downloadFailed("the release list has no usable version")
        }
        return ClaudeRelease(version: feed.currentRelease, url: url)
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    static func check(_ response: URLResponse?) throws {
        guard let http = response as? HTTPURLResponse else { throw BarracksError.downloadFailed("the server did not answer") }
        guard http.statusCode == 200 else { throw BarracksError.downloadFailed("the server answered \(http.statusCode)") }
    }

    public static func latest() throws -> ClaudeRelease {
        let file = FileManager.default.temporaryDirectory.appending(path: "barracks-claude-release-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try fetch(feedURL, to: file)
        let release = try parse(try Data(contentsOf: file))
        Log.info("claude_release.latest", ["version": release.version])
        return release
    }

    static func fetch(_ url: URL, to destination: URL) throws {
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Result<Void, Error> = .failure(BarracksError.downloadFailed("the download was cancelled"))
        let started = Date()
        Log.info("claude_release.fetch_start", ["url": url.absoluteString])
        session.downloadTask(with: url) { file, response, error in
            outcome = Result {
                if let error { throw BarracksError.downloadFailed(error.localizedDescription) }
                try check(response)
                guard let file else { throw BarracksError.downloadFailed("the download is empty") }
                try FileManager.default.moveItem(at: file, to: destination)
            }
            semaphore.signal()
        }.resume()
        semaphore.wait()
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        switch outcome {
        case .success:
            Log.info("claude_release.fetch_done", ["url": url.absoluteString, "seconds": seconds])
        case .failure(let error):
            Log.error("claude_release.fetch_failed", ["url": url.absoluteString, "seconds": seconds, "error": error.localizedDescription])
            throw error
        }
    }

    static func download(_ release: ClaudeRelease, into directory: URL) throws -> AppInstallation {
        let fm = FileManager.default
        let archive = directory.appending(path: "claude.zip")
        let extracted = directory.appending(path: "extracted", directoryHint: .isDirectory)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fetch(release.url, to: archive)
        try ProcessRunner.run("/usr/bin/ditto", ["-x", "-k", archive.path, extracted.path])
        try? fm.removeItem(at: archive)
        let app = extracted.appending(path: AppProvider.claude.appBundleName, directoryHint: .isDirectory)
        let installation = try AppLocator.inspect(app, provider: .claude)
        guard installation.version == release.version else {
            Log.error("claude_release.version_mismatch", ["expected": release.version, "actual": installation.version])
            throw BarracksError.downloadFailed("the download contains \(installation.version) instead of \(release.version)")
        }
        try CodeSigner.verifyOfficial(appURL: app, provider: .claude)
        Log.notice("claude_release.downloaded", ["version": release.version])
        return installation
    }
}
