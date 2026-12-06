import Foundation

/// `devdisk sweep`: the timed part of keeping the disk usable without a person. It prunes
/// pressroom's build lanes (pressroom decides what may go and holds each slot while it goes,
/// its rules 32 to 35), and when free space is near the floor it removes the safe tier, the
/// same findings `devdisk clean --all-safe --apply` removes: regenerable, idle, not claimed.
enum SweepCommand {
    static let label = "works.luff.devdisk-sweep"
    static let usage = """
    devdisk sweep [--apply] [--margin 15G] [--json]
        Run `pressroom prune`: remove from pressroom's build lanes the builds of worktrees that
        are gone and, over the lane budget (lane_budget_gb in pressroom's machine.conf), older
        builds and those of the least recently used worktrees. Only slots no build holds.
        Then, if free space is below the floor plus --margin ($DEVDISK_SWEEP_MARGIN, default 15G;
        the floor is pressroom's disk_floor_gb, else 20G), remove the safe tier, exactly what
        `devdisk clean --all-safe --apply` removes: regenerable, idle, never claimed or excluded.
        A dry run unless --apply.
    devdisk sweep --install [--every 15m]
        Run `devdisk sweep --apply` on a timer, from a LaunchAgent (\(label)).
        Its output goes to ~/Library/Logs/devdisk-sweep.log.
    devdisk sweep --uninstall
        Remove that LaunchAgent.
    """

    static func run(_ arguments: [String]) -> Int32 {
        var apply = false, json = false, install = false, uninstall = false
        var every: TimeInterval = 900
        var margin = ProcessInfo.processInfo.environment["DEVDISK_SWEEP_MARGIN"].flatMap(parseBytes) ?? 15 << 30
        var args = arguments
        func fail(_ message: String) -> Int32 {
            FileHandle.standardError.write(Data("devdisk: \(message)\n".utf8))
            return 2
        }
        while !args.isEmpty {
            let arg = args.removeFirst()
            switch arg {
            case "--apply": apply = true
            case "--json": json = true
            case "--install": install = true
            case "--uninstall": uninstall = true
            case "--every":
                guard let value = args.first.flatMap(parseDuration), value >= 300 else { return fail("--every needs a duration of at least 5m") }
                args.removeFirst()
                every = value
            case "--margin":
                guard let value = args.first.flatMap(parseBytes) else { return fail("--margin needs a size such as 15G") }
                args.removeFirst()
                margin = value
            case "help", "--help": print(usage); return 0
            default: return fail("unknown option \(arg)")
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let plist = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        let domain = "gui/\(getuid())"
        if uninstall {
            _ = Shell.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"], timeout: 30)
            try? FileManager.default.removeItem(at: plist)
            print("removed \(plist.path)")
            return 0
        }
        if install {
            let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
            let program = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/devdisk") ? "/opt/homebrew/bin/devdisk" : me
            let text = agentPlist(program: program, every: Int(every), log: home.appendingPathComponent("Library/Logs/devdisk-sweep.log").path)
            do {
                try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: plist, atomically: true, encoding: .utf8)
            } catch {
                return fail("cannot write \(plist.path): \(error.localizedDescription)")
            }
            _ = Shell.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"], timeout: 30)
            let loaded = Shell.run("/bin/launchctl", ["bootstrap", domain, plist.path], timeout: 30)
            print(loaded.status == 0 ? "installed \(plist.path): devdisk sweep --apply every \(formatDuration(every))"
                                     : "wrote \(plist.path), but launchctl bootstrap exited \(loaded.status)")
            return loaded.status == 0 ? 0 : 1
        }
        var status: Int32 = 0
        if let tool = Rules.pressroomTool() {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = ["prune", "--holder", "devdisk"] + (apply ? ["--apply"] : []) + (json ? ["--json"] : [])
            do {
                try process.run()
                process.waitUntilExit()
                status = process.terminationStatus
            } catch {
                FileHandle.standardError.write(Data("devdisk: cannot run \(tool): \(error.localizedDescription)\n".utf8))
                status = 1
            }
        } else if !json {
            print("pressroom is not installed; no lanes to prune")
        }
        let volume = VolumeStatus.read()
        let floor = RoomPlan.floor(home: home)
        if lowOnSpace(free: volume.freeBytes, floor: floor, margin: margin) {
            if !json {
                print("\(formatBytes(volume.freeBytes)) free is below the floor (\(formatBytes(floor))) plus \(formatBytes(margin)): removing the safe tier")
            }
            let cleaned = DevDiskCommandLine.run(["clean", "--all-safe"] + (apply ? ["--apply"] : []) + (json ? ["--json"] : []))
            if cleaned != 0 { status = cleaned }
        } else if !json {
            print("\(formatBytes(volume.freeBytes)) free, above the floor (\(formatBytes(floor))) plus \(formatBytes(margin)): safe tier left alone")
        }
        if !json { print("(\(ISO8601DateFormatter().string(from: Date())))") }
        return status
    }

    /// The safe tier is removed only when free space has come within `margin` of the floor, so
    /// caches stay warm while there is room and go before a build would be refused.
    static func lowOnSpace(free: Int64, floor: Int64, margin: Int64) -> Bool {
        free < floor + margin
    }

    static func agentPlist(program: String, every: Int, log: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key>
            <array><string>\(program)</string><string>sweep</string><string>--apply</string></array>
            <key>StartInterval</key><integer>\(every)</integer>
            <key>RunAtLoad</key><false/>
            <key>ProcessType</key><string>Background</string>
            <key>LowPriorityIO</key><true/>
            <key>Nice</key><integer>10</integer>
            <key>StandardOutPath</key><string>\(log)</string>
            <key>StandardErrorPath</key><string>\(log)</string>
        </dict>
        </plist>

        """
    }
}
