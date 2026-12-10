import Foundation

/// Things done around a launch so a translated game wastes less time: its data files read into the macOS memory
/// cache before it asks for them (area loads come from RAM, not the SSD).
/// No priority change: Process.qualityOfService = .userInteractive left busy child threads at priority 31, the same as
/// without it (ps -M, measured 2026-12-08), and a game started through Steam isn't Ferry's child anyway. Default-priority
/// threads already run on the performance cores.
public enum Boost {
    /// Files worth reading ahead, largest first, until `budget` bytes. Executables and DLLs are left out: Wine maps
    /// those itself at start-up, and the point is the data the game streams in later (packs, bundles, textures).
    public static func preloadPlan(_ files: [(path: String, size: Int64)], budget: Int64) -> [String] {
        let skip: Set<String> = ["exe", "dll", "pdb", "log", "txt", "ini", "cfg", "json", "xml", "vdf", "dmp"]
        var left = budget, out: [String] = []
        for f in files.sorted(by: { $0.size > $1.size }) {
            let ext = (f.path as NSString).pathExtension.lowercased()
            guard f.size > 0, !skip.contains(ext), f.size <= left else { continue }
            out.append(f.path); left -= f.size
        }
        return out
    }

    /// Half of the Mac's memory minus 8 GB for the game itself and macOS, never below zero.
    /// 64 GB → 24 GB of game data held in the file cache.
    public static func preloadBudget(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int64 {
        max(0, Int64(physicalMemory / 2) - (8 << 30))
    }

    static func listFiles(_ folder: URL) -> [(path: String, size: Int64)] {
        guard let en = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                      options: [.skipsHiddenFiles]) else { return [] }
        var out: [(String, Int64)] = []
        for case let u as URL in en {
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
            out.append((u.path, Int64(v.fileSize ?? 0)))
        }
        return out
    }

    /// Reads the planned files once, in the background at utility priority, so the pages land in the macOS file
    /// cache. Nothing is kept in Ferry's own memory (one reusable buffer), nothing is written, and the game is never
    /// waited on. `cancel` is checked between chunks. Returns bytes read, for the log.
    @discardableResult
    public static func warmFiles(_ paths: [String], cancel: () -> Bool = { false }) -> Int64 {
        let chunk = 8 << 20
        guard let buf = malloc(chunk) else { return 0 }
        defer { free(buf) }
        var total: Int64 = 0
        for p in paths {
            if cancel() { break }
            let fd = open(p, O_RDONLY)
            if fd < 0 { continue }
            // Sequential hint: the kernel reads ahead in larger runs.
            _ = fcntl(fd, F_RDAHEAD, 1)
            while !cancel() {
                let n = read(fd, buf, chunk)
                if n <= 0 { break }
                total += Int64(n)
            }
            close(fd)
        }
        return total
    }

    /// Starts warming `folder` on a background queue and returns at once.
    public static func preloadInBackground(_ folder: URL, budget: Int64 = preloadBudget(),
                                           cancel: @escaping @Sendable () -> Bool = { false },
                                           done: @escaping @Sendable (Int64, TimeInterval) -> Void = { _, _ in }) {
        DispatchQueue.global(qos: .utility).async {
            let t0 = Date()
            let plan = preloadPlan(listFiles(folder), budget: budget)
            let n = warmFiles(plan, cancel: cancel)
            done(n, Date().timeIntervalSince(t0))
        }
    }
}
