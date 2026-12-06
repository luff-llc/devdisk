import Foundation

/// The checkouts apps build against, as their `pins.toml` names them: each `checkout = "…"`,
/// the target of each `link = "…"` (packages/ColophonSDK and the like), and any `*_CHECKOUT`
/// override in the environment. Removing one breaks an app's build, so a pinned path, a path
/// under one and a folder holding one are kept, whoever claimed them.
public struct Pins: Sendable {
    public struct Pin: Sendable {
        public let path: String
        public let by: String
        let key: String
    }

    public var pins: [Pin] = []

    /// Read `pins.toml` at the top of every project root's repositories and of their worktrees.
    public static func load(_ o: Options, environment: [String: String] = ProcessInfo.processInfo.environment) -> Pins {
        var result = Pins()
        func add(_ raw: String, by: String) {
            var path = raw
            if path == "~" || path.hasPrefix("~/") { path = o.home.path + path.dropFirst() }
            guard path.hasPrefix("/") else { return }
            result.pins.append(Pin(path: path, by: by, key: PressroomLeases.pathKey(path)))
        }
        var repos: [String] = []
        for root in o.roots {
            for dir in [root.path] + Files.children(root.path) where FileManager.default.fileExists(atPath: dir + "/pins.toml") {
                repos.append(dir)
            }
        }
        var seen = Set<String>()
        var tops = repos
        // Worktrees of a repository with pins may pin something else.
        for repo in repos {
            let listing = Shell.run("git", ["-C", repo, "worktree", "list", "--porcelain"], timeout: 10).output
            tops += listing.split(separator: "\n").filter { $0.hasPrefix("worktree ") }.map { String($0.dropFirst(9)) }
        }
        for top in tops where seen.insert(top).inserted {
            guard let text = try? String(contentsOfFile: top + "/pins.toml", encoding: .utf8) else { continue }
            let by = (top as NSString).lastPathComponent + "/pins.toml"
            for (key, value) in assignments(text) {
                switch key {
                case "checkout":
                    add(value, by: by)
                case "link":
                    // The link is in the repository; what it points at is the pinned checkout.
                    let link = value.hasPrefix("/") ? value : top + "/" + value
                    if let real = realpath(link, nil) {
                        add(String(cString: real), by: by)
                        free(real)
                    }
                default:
                    break
                }
            }
        }
        for (name, value) in environment where name.hasSuffix("_CHECKOUT") && !value.isEmpty {
            add(value, by: "$" + name)
        }
        return result
    }

    /// `key = "value"` lines, comments and other value types left out.
    static func assignments(_ text: String) -> [(String, String)] {
        text.split(separator: "\n").compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { return nil }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let rest = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("\""), let end = rest.dropFirst().firstIndex(of: "\"") else { return nil }
            return (key, String(rest[rest.index(after: rest.startIndex)..<end]))
        }
    }

    /// Which pins.toml keeps `path`: it is pinned, inside a pinned checkout, or holds one.
    public func pinnedBy(_ path: String) -> String? {
        let key = PressroomLeases.pathKey(path)
        return pins.first { Files.contains($0.key, key) || Files.contains(key, $0.key) }?.by
    }
}
