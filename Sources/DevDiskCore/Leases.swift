import Foundation

/// A claim by one owner (an agent session, a task) on a resource devdisk manages.
/// The owner string is opaque to devdisk; a coordinator can use it
/// to reach whoever holds a resource instead of guessing whether it is still in use.
public struct Lease: Codable, Equatable, Sendable {
    public var owner: String
    /// `simulator` today; paths and worktrees can use the same store later.
    public var kind: String
    /// The simulator UDID.
    public var id: String
    public var createdAt: Date
    public var expiresAt: Date

    public init(owner: String, kind: String, id: String, createdAt: Date, expiresAt: Date) {
        self.owner = owner
        self.kind = kind
        self.id = id
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

/// Leases live in one JSON file, guarded by `flock` so parallel agents cannot double-book.
public struct LeaseStore: Sendable {
    public var url: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        if let dir = ProcessInfo.processInfo.environment["DEVDISK_STATE_DIR"], !dir.isEmpty {
            url = URL(fileURLWithPath: dir).appendingPathComponent("leases.json")
        } else {
            url = home.appendingPathComponent(".local/state/devdisk/leases.json")
        }
    }

    public init(url: URL) { self.url = url }

    public func read() throws -> [Lease] {
        var metadata = stat()
        if lstat(url.path, &metadata) != 0 {
            let code = errno
            if code == ENOENT { return [] }
            throw StoreError("inspect lease state", at: url.path, reason: String(cString: strerror(code)))
        }
        guard (metadata.st_mode & S_IFMT) == S_IFREG else {
            throw StoreError("read lease state", at: url.path, reason: "expected a regular file")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let data = try Data(contentsOf: url)
            return try decoder.decode([Lease].self, from: data)
        } catch let error as DecodingError {
            throw StoreError("decode lease state", at: url.path, reason: String(describing: error))
        } catch {
            throw StoreError("read lease state", at: url.path, reason: error.localizedDescription)
        }
    }

    /// Runs `body` under an exclusive lock and returns its result only after any changes are saved.
    @discardableResult
    public func mutate<T>(_ body: (inout [Lease]) -> T) throws -> T {
        let parent = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            throw StoreError("prepare lease state", at: url.path,
                             reason: "could not create directory \(parent.path): \(error.localizedDescription)")
        }
        let lockPath = url.path + ".lock"
        let lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard lock >= 0 else {
            throw StoreError("open lease lock", at: lockPath, reason: String(cString: strerror(errno)))
        }
        defer { close(lock) }
        var metadata = stat()
        guard fstat(lock, &metadata) == 0 else {
            throw StoreError("inspect lease lock", at: lockPath, reason: String(cString: strerror(errno)))
        }
        guard (metadata.st_mode & S_IFMT) == S_IFREG else {
            throw StoreError("open lease lock", at: lockPath, reason: "expected a regular file")
        }
        while flock(lock, LOCK_EX) != 0 {
            let code = errno
            guard code == EINTR else {
                throw StoreError("acquire lease lock", at: lockPath, reason: String(cString: strerror(code)))
            }
        }
        var leases = try read()
        let before = leases
        let result = body(&leases)
        if leases != before {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                try encoder.encode(leases).write(to: url, options: .atomic)
            } catch {
                throw StoreError("write lease state", at: url.path, reason: error.localizedDescription)
            }
        }
        return result
    }

    private struct StoreError: LocalizedError {
        let operation: String
        let path: String
        let reason: String

        init(_ operation: String, at path: String, reason: String) {
            self.operation = operation
            self.path = path
            self.reason = reason
        }

        var errorDescription: String? { "cannot \(operation) at \(path): \(reason)" }
    }
}

/// Parses `90s`, `30m`, `2h`, `1d` or plain seconds.
public func parseDuration(_ text: String) -> TimeInterval? {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600, "d": 86400]
    if let last = text.last, let unit = units[last] {
        return Double(text.dropLast()).flatMap { $0 >= 0 ? $0 * unit : nil }
    }
    return Double(text).flatMap { $0 >= 0 ? $0 : nil }
}

public func formatDuration(_ seconds: TimeInterval) -> String {
    let s = Int(max(0, seconds))
    if s >= 172_800 { return "\(s / 86400)d" }
    if s >= 3600 { return "\(s / 3600)h\(String(format: "%02d", s % 3600 / 60))m" }
    return "\(s / 60)m"
}
