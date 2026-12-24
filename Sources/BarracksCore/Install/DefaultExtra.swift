import Foundation

public struct DefaultExtraRecord: Sendable, Equatable {
    public var sourceSHA256: String
    public var extraSignature: String
    public var builderVersion: Int
}

public struct DefaultExtraStatus: Sendable, Equatable {
    public var applied: Bool
    public var staleness: Staleness

    public init(applied: Bool, staleness: Staleness = .current) {
        self.applied = applied
        self.staleness = staleness
    }
}

public enum DefaultExtra {
    static let hookID = "default"

    public static func record(of main: AppInstallation) -> DefaultExtraRecord? {
        guard main.provider == .claude,
              let values = try? PlistDocument.read(main.appURL.appending(path: "Contents/Info.plist")).values,
              let source = values[InfoPlistKeys.defaultSource] as? String, LegacyClaudeWork.isSHA256(source),
              let signature = values[InfoPlistKeys.defaultExtra] as? String
        else { return nil }
        return DefaultExtraRecord(sourceSHA256: source, extraSignature: signature, builderVersion: values[InfoPlistKeys.builderVersion] as? Int ?? 0)
    }

    static func originalURL(sourceSHA256: String, paths: BarracksPaths) -> URL {
        paths.originalsRoot.appending(path: "Claude-\(sourceSHA256).app", directoryHint: .isDirectory)
    }

    public static func original(for record: DefaultExtraRecord, paths: BarracksPaths) -> AppInstallation? {
        let url = originalURL(sourceSHA256: record.sourceSHA256, paths: paths)
        guard FileManager.default.fileExists(atPath: url.path) else {
            Log.warning("default_extra.original_missing", ["source_sha256": record.sourceSHA256])
            return nil
        }
        do {
            let installation = try AppLocator.inspect(url, provider: .claude)
            guard try FingerprintCache.shared.sha256(for: installation) == record.sourceSHA256, installation.isOfficiallySigned else {
                Log.error("default_extra.original_rejected", ["path": url.path, "signature": installation.signature.kind.rawValue])
                return nil
            }
            return installation
        } catch {
            Log.error("default_extra.original_unreadable", ["path": url.path, "error": error.localizedDescription])
            return nil
        }
    }

    static func keepOriginal(_ source: AppInstallation, sourceSHA256: String, paths: BarracksPaths) throws -> AppInstallation {
        let target = originalURL(sourceSHA256: sourceSHA256, paths: paths)
        if source.appURL.standardizedPath == target.standardizedPath { return source }
        let staged = paths.originalsRoot.appending(path: ".incoming-\(UUID().uuidString.prefix(8)).app", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: staged) }
        let method = try FileOps.cloneOrCopyTree(from: source.appURL, to: staged)
        guard try Hashing.sha256Hex(fileAt: staged.appending(path: "Contents/Resources/app.asar")) == sourceSHA256 else {
            throw BarracksError.sourceChangedDuringCopy
        }
        try CodeSigner.verifyOfficial(appURL: staged, provider: .claude)
        try FileOps.swapOrMove(staged: staged, target: target)
        Log.notice("default_extra.original_kept", ["path": target.path, "method": method, "version": source.version])
        return try AppLocator.inspect(target, provider: .claude)
    }

    static func pruneOriginals(candidates: [URL], paths: BarracksPaths) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: paths.originalsRoot, includingPropertiesForKeys: nil) else { return }
        let referenced = Set(candidates.compactMap { url -> String? in
            guard let installation = try? AppLocator.inspect(url, provider: .claude), let record = record(of: installation) else { return nil }
            return originalURL(sourceSHA256: record.sourceSHA256, paths: paths).lastPathComponent
        })
        for item in items where !referenced.contains(item.lastPathComponent) {
            do {
                try fm.removeItem(at: item)
                Log.info("default_extra.original_pruned", ["file": item.lastPathComponent])
            } catch {
                Log.warning("default_extra.original_prune_failed", ["file": item.lastPathComponent, "error": error.localizedDescription])
            }
        }
    }

    static func updaterProcesses(for main: AppInstallation) -> [ProcessSnapshot] {
        ProcessInspector.allPIDs().compactMap { pid in
            guard let path = ProcessInspector.executablePath(of: pid), path.hasSuffix("/ShipIt") else { return nil }
            let url = URL(filePath: path)
            guard url.isSameOrDescendant(of: main.appURL) || path.contains("\(main.bundleIdentifier).ShipIt") else { return nil }
            return ProcessSnapshot(pid: pid, executablePath: path)
        }
    }

    static func waitForUpdater(of main: AppInstallation, timeout: TimeInterval = 60) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var waited = false
        while !updaterProcesses(for: main).isEmpty {
            waited = true
            guard Date() < deadline else {
                Log.error("default_extra.updater_busy", ["app": main.appURL.path])
                throw BarracksError.sourceChangedDuringCopy
            }
            usleep(200_000)
        }
        if waited { Log.info("default_extra.updater_finished", ["app": main.appURL.path]) }
    }

    static func replace(_ main: AppInstallation, with staged: URL, paths: BarracksPaths) throws {
        let current = try AppLocator.inspect(main.appURL, provider: .claude)
        guard current.version == main.version, current.asarFingerprintKey == main.asarFingerprintKey else {
            Log.warning("default_extra.main_changed", ["from": main.version, "to": current.version])
            throw BarracksError.sourceChangedDuringCopy
        }
        do {
            try FileOps.swapOrMove(staged: staged, target: main.appURL)
        } catch {
            Log.error("default_extra.install_failed", ["target": main.appURL.path, "error": String(describing: error)])
            throw isPermissionError(error) ? BarracksError.appManagementDenied : error
        }
        LaunchServices.register(main.appURL, enabled: paths.registersWithLaunchServices)
        Log.notice("default_extra.installed", ["target": main.appURL.path])
    }

    static func isPermissionError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let item = current {
            if item.domain == NSCocoaErrorDomain, item.code == CocoaError.fileWriteNoPermission.rawValue { return true }
            if item.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES)].contains(item.code) { return true }
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

extension ProfileAppBuilder {
    func withStaging<T>(_ label: String, _ body: (URL) throws -> T) throws -> T {
        try paths.ensureBaseDirectories()
        let workDir = paths.stagingRoot.appending(path: "\(label)-\(Int(Date().timeIntervalSince1970))-\(getpid())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer {
            try? FileManager.default.removeItem(at: workDir)
            Log.debug("build.cleanup", ["work_dir": workDir.lastPathComponent])
        }
        return try body(workDir)
    }

    func buildDefaultExtra(from source: AppInstallation, sourceSHA256: String, workDir: URL, progress: @Sendable (BuildStep) -> Void) throws -> URL {
        let started = Date()
        Log.info("default_extra.build_start", ["source": source.appURL.path, "version": source.version])
        let staged = workDir.appending(path: "patched/\(AppProvider.claude.appBundleName)", directoryHint: .isDirectory)

        progress(.copying)
        let copyMethod = try FileOps.cloneOrCopyTree(from: source.appURL, to: staged)
        let stagedAsar = staged.appending(path: "Contents/Resources/app.asar")
        guard try Hashing.sha256Hex(fileAt: stagedAsar) == sourceSHA256 else { throw BarracksError.sourceChangedDuringCopy }

        progress(.extra)
        let base = try ExtraBuilder.base(for: source, sourceSHA256: sourceSHA256, paths: paths)
        try FileManager.default.removeItem(at: stagedAsar)
        try FileManager.default.copyItem(at: base, to: stagedAsar)
        let record = DefaultExtraRecord(
            sourceSHA256: sourceSHA256,
            extraSignature: try ExtraBuilder.signature(sourceSHA256: sourceSHA256, claudeVersion: source.version),
            builderVersion: Self.builderVersion
        )

        progress(.hooking)
        let hooked = try hookArchive(at: stagedAsar, config: ProfileBootstrapConfig(profileID: DefaultExtra.hookID, environment: [:]), workDir: workDir)

        progress(.identity)
        try InfoPlistEditor.applyDefaultExtra(record, asarHeaderSHA256: hooked.headerSHA256, appURL: staged)
        let integrity = try ElectronIntegrityDigest.update(appURL: staged, sourceAppURL: source.appURL)

        progress(.signing)
        let entitlements = try CodeSigner.sanitizedEntitlements(of: source.appURL)
        try CodeSigner.adhocSign(appURL: staged, entitlements: entitlements, scratch: workDir)
        CodeSigner.removeQuarantine(appURL: staged)

        progress(.verifying)
        try CodeSigner.verify(appURL: staged)
        try CodeSigner.verifyNestedBundles(appURL: staged)
        let report = ProfileVerifier.verifyDefaultExtra(appURL: staged, record: record)
        guard report.passed else { throw BarracksError.verificationFailed(report.failures.joined(separator: "; ")) }
        Log.notice("default_extra.built", [
            "version": source.version,
            "signature": record.extraSignature,
            "copy_method": copyMethod,
            "electron_integrity": integrity.rawValue,
            "seconds": String(format: "%.1f", Date().timeIntervalSince(started)),
        ])
        return staged
    }
}
