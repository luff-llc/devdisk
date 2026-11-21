import Foundation

public struct CleanResult: Codable, Sendable {
    public var path: String
    public var bytes: Int64
    public var tier: Tier
    /// `would-remove`, `removed`, `failed` or `skipped`.
    public var outcome: String
    public var detail: String
}

public struct CleanRequest: Sendable {
    public var categories: Set<Category> = []
    public var paths: [String] = []
    public var allowReview = false
    public var apply = false

    public init() {}
}

public enum Cleaner {
    /// Chooses findings to remove. Only scan findings are ever eligible; arbitrary paths are not.
    public static func select(_ findings: [Finding], _ request: CleanRequest) -> [Finding] {
        let paths = Set(request.paths.map(pathKey))
        let chosen = findings.filter { finding in
            let requested = request.categories.contains(finding.category) || paths.contains(pathKey(finding.path))
            return requested && ineligibility(finding, request) == nil
        }
        // Drop findings nested inside another chosen one; removing the parent covers them.
        return chosen.filter { finding in
            !chosen.contains { $0.path != finding.path && Files.contains($0.path, finding.path) }
        }
    }

    static func pathKey(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func ineligibility(_ finding: Finding, _ request: CleanRequest) -> String? {
        if finding.tier == .info || finding.action == .none { return finding.reason }
        if finding.tier == .review && !request.allowReview {
            return "review required: " + finding.reason
        }
        return nil
    }

    public static func clean(_ findings: [Finding], _ request: CleanRequest, options: Options) -> [CleanResult] {
        let selected = select(findings, request)
        let pressroomFolder = PressroomLeases.folder(home: options.home)
        let claimStore = LeaseStore(home: options.home)
        let activity = request.apply && !selected.isEmpty
            ? Protection.InUseIndex(options.activity ?? Activity.current(home: options.home)) : nil
        var results = selected.map { finding in
            var result = CleanResult(path: finding.path, bytes: finding.bytes, tier: finding.tier,
                                     outcome: "would-remove", detail: finding.reason)
            guard request.apply else { return result }
            // Claims and leases may change while other paths are being removed.
            let leases = options.pressroom ?? PressroomLeases.load(from: pressroomFolder)
            let claims: [Lease]
            do {
                claims = try Claims.live(claimStore)
            } catch {
                result.outcome = "failed"
                result.detail = error.localizedDescription
                return result
            }
            var protection = refusal(finding, options)
                ?? Protection.cleanupProtection(finding.path, options, claims: claims)
                ?? leases.refusal(finding.path)
            if protection == nil, let activity {
                protection = Protection.inUse(finding, activity)
                    ?? Protection.scheduledUse(finding, activity, options)
            }
            if let protection {
                result.outcome = "skipped"
                result.detail = protection
                return result
            }
            if finding.action == .delete && !FileManager.default.fileExists(atPath: finding.path) {
                result.outcome = "skipped"
                result.detail = "path no longer exists"
                return result
            }
            switch finding.action {
            case .delete:
                // Inside pressroom's folders, removal goes through its delete lease so no job can
                // take a lease on the path mid-removal (contract rule 17).
                var deleteLease: String?
                if Files.contains(pressroomFolder.path, finding.path), let tool = Rules.pressroomTool() {
                    let begin = Shell.run(tool, ["delete-begin", "--holder", "devdisk", finding.path], timeout: 30)
                    guard begin.status == 0 else {
                        result.outcome = "skipped"
                        result.detail = "pressroom refused: " + begin.output.trimmingCharacters(in: .whitespacesAndNewlines)
                        log(result, home: options.home)
                        return result
                    }
                    deleteLease = begin.output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                do {
                    try FileManager.default.removeItem(atPath: finding.path)
                    result.outcome = "removed"
                } catch {
                    result.outcome = "failed"
                    result.detail = error.localizedDescription
                }
                if let id = deleteLease, let tool = Rules.pressroomTool() {
                    Shell.run(tool, ["delete-end", id], timeout: 30)
                }
            case .command(let argv):
                let run = Shell.run(argv[0], Array(argv.dropFirst()))
                result.outcome = run.status == 0 ? "removed" : "failed"
                if run.status != 0 { result.detail = "`\(argv.joined(separator: " "))` exited \(run.status)" }
            case .none:
                result.outcome = "skipped"
            }
            log(result, home: options.home)
            return result
        }
        var reported = Set(results.map { pathKey($0.path) })
        for path in request.paths where reported.insert(pathKey(path)).inserted {
            let finding = findings.first { pathKey($0.path) == pathKey(path) }
            let detail: String
            if let finding {
                detail = ineligibility(finding, request)
                    ?? selected.first(where: { Files.contains($0.path, finding.path) })
                        .map { "covered by selected parent \($0.path); see its result" }
                    ?? "finding is unavailable for cleanup"
            } else {
                do {
                    detail = try Protection.cleanupProtection(path, options, claims: Claims.live(claimStore))
                        ?? (FileManager.default.fileExists(atPath: path)
                            ? "path is not a finding in the current scan; check the scan roots and filters"
                            : "path no longer exists")
                } catch {
                    detail = error.localizedDescription
                }
            }
            results.append(CleanResult(path: path, bytes: finding?.bytes ?? 0, tier: finding?.tier ?? .info,
                                       outcome: "skipped", detail: detail))
        }
        return results
    }

    /// Last line of defence: direct deletes must stay strictly inside home or a temp directory.
    static func refusal(_ finding: Finding, _ o: Options) -> String? {
        guard finding.action == .delete else { return nil }
        // Not standardized: Foundation would strip /private and break the prefix comparison.
        let path = finding.path
        if path.contains("/../") || path.hasSuffix("/..") { return "refused: path contains .." }
        let bases = [o.home.path] + o.tmpDirs.flatMap { [$0.path, $0.deletingLastPathComponent().path + "/X"] }
        let inside = bases.contains { path != $0 && Files.contains($0, path) }
        if !inside { return "refused: outside the home and temp directories" }
        if path.split(separator: "/").count < 3 { return "refused: path is too close to the filesystem root" }
        if Files.isSymlink(path) { return "refused: path is a symbolic link" }
        return nil
    }

    private static func log(_ result: CleanResult, home: URL) {
        let url = home.appendingPathComponent("Library/Logs/devdisk.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(result.outcome) \(result.bytes) \(result.path)\n"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}
