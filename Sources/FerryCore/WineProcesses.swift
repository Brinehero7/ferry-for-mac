import Foundation

/// A running Wine client, as the kernel describes it. `ps` can't supply this: it shows no environment for a process
/// whose argv Wine rewrote, and a space-separated environment couldn't tell bottle "Steam" from "Steam 5" anyway.
struct WineProcess: Equatable {
    var pid: pid_t
    var prefix: String      // its WINEPREFIX, in full
    var strings: [String]   // everything after the executable: the Windows command line, then the environment
    var cpu: TimeInterval

    /// The wine.inf step wineboot runs when a bottle is set up, or first used after the engine changes.
    var isSetupStep: Bool {
        strings.count >= 3 && strings[0].lowercased().hasSuffix("\\rundll32.exe")
            && strings[1] == "setupapi,InstallHinfSection" && strings[2] == "PreInstall"
    }

    /// `area` is laid out as KERN_PROCARGS2 returns it: Int32 argc, executable path, NUL padding, argv, environment.
    /// Nil unless the executable is Wine's client loader. wineserver is left out on purpose: it flushes the registry
    /// and removes its socket when its last client goes, and `wineserver -k` already escalates on it.
    init?(pid: pid_t, argumentArea area: ArraySlice<UInt8>, cpu: TimeInterval) {
        let body = area.dropFirst(4)
        guard let end = body.firstIndex(of: 0), !body.isEmpty,
              String(decoding: body[..<end], as: UTF8.self).split(separator: "/").last == "wine" else { return nil }
        strings = body[end...].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        // The last match: the environment comes after the arguments, and a program's arguments can say anything.
        guard let v = strings.last(where: { $0.hasPrefix("WINEPREFIX=") }) else { return nil }
        self.pid = pid; prefix = String(v.dropFirst("WINEPREFIX=".count)); self.cpu = cpu
    }
}

public enum WineProcesses {
    /// A whole bottle setup takes about 21 s (measured), so this much CPU in one setup step means it's spinning.
    /// Above the 600 s setup deadline on purpose: a setup Ferry is still timing must fail by that deadline, not lose
    /// this step and carry on to report a half-made bottle as finished.
    static let setupCPULimit: TimeInterval = 900

    /// This user's Wine clients. Read-only.
    static func list() -> [WineProcess] {
        var pids = [pid_t](repeating: 0, count: 16_384)
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        var area = [UInt8](repeating: 0, count: 1 << 20)   // kern.argmax
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size).compactMap { pid in
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = area.count
            guard pid > 0, sysctl(&mib, 3, &area, &size, nil, 0) == 0 else { return nil }   // fails for a zombie: it's gone
            var info = proc_taskinfo()
            let got = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size))
            // pti_total_* are Mach ticks, not nanoseconds: on Apple Silicon 1 tick is 125/3 ns.
            let ticks = got > 0 ? Double(info.pti_total_user + info.pti_total_system) : 0
            return WineProcess(pid: pid, argumentArea: area[..<size], cpu: ticks * Double(timebase.numer) / Double(timebase.denom) / 1e9)
        }
    }

    static func sigkill(_ pid: pid_t) { kill(pid, SIGKILL) }

    /// Called after `wineserver -k`: gives the bottle's clients `grace` to die, then ends the ones still there.
    static func endLeftovers(inBottle path: String, grace: TimeInterval = 5, list: () -> [WineProcess] = WineProcesses.list,
                             send: (pid_t) -> Void = WineProcesses.sigkill) {
        let giveUp = Date() + grace
        while true {
            let left = list().filter { $0.prefix == path }
            if left.isEmpty { return }
            if Date() >= giveUp { left.forEach { send($0.pid) }; return }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Only ever a spinning setup step in a bottle of ours: never a game, Steam, or another app's Wine.
    static func stuckSetups(_ all: [WineProcess], under root: String) -> [WineProcess] {
        all.filter { $0.isSetupStep && $0.cpu > setupCPULimit && $0.prefix.hasPrefix(root + "/") }
    }

    /// Ends setup steps nothing is timing any more: their parent was stopped, or a program with no deadline woke them.
    /// wineboot and the server then finish by themselves. Returns the bottles this happened to, for telling the user.
    public static func endStuckSetups(under root: URL) -> [String] {
        let stuck = stuckSetups(list(), under: root.path)
        stuck.forEach { sigkill($0.pid) }
        let names = Set(stuck.map { URL(fileURLWithPath: $0.prefix).lastPathComponent })
        return names.filter { !$0.hasPrefix(".") }.sorted()   // dot names are staging folders, never shown to the user
    }
}
