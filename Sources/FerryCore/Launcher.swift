import Foundation

/// Launches a game on the best layer and, if it crashes early, retries on the next one by itself.
public final class Launcher: @unchecked Sendable {   // shared state below is lock-guarded
    public enum Event {
        case status(String)
        case attempt(Attempt, index: Int, of: Int)
        case running(Attempt)                       // the game process exists
        case working(Attempt)                       // still up after `okAfter` seconds: remembered for next time
        case failed(Attempt, [Diagnose.Issue])
        case blocked([AntiCheat.Finding])
        case needsRestart(running: String)          // bottle busy with another layer; caller decides
        case finished(String)
    }

    public let engine: Engine
    public var okAfter: TimeInterval = 30
    public var quickExit: TimeInterval = 8          // a game gone sooner than this, with nothing logged, failed to start
    public var appearTimeout: TimeInterval = 240    // Steam may update itself before starting the game
    private let lock = NSLock()
    private var _cancelled = false, _current: Process?
    private var cancelled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _cancelled }
        set { lock.lock(); _cancelled = newValue; lock.unlock() }
    }
    private var current: Process? {
        get { lock.lock(); defer { lock.unlock() }; return _current }
        set { lock.lock(); _current = newValue; lock.unlock() }
    }

    public init(engine: Engine) { self.engine = engine }
    public func cancel() { cancelled = true; current?.terminate() }

    public static func logURL(_ b: Bottle) -> URL {
        let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/\(Brand.name)/\(b.name)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("session.log")
    }

    /// Part of the session key. Bump when a Steam left running by an older build can't be reused: Play only forwards
    /// -applaunch to a matching one. 2: Steam's window draws now (patches/chromium-in-process-gpu.patch).
    static let sessionRevision = 5   // 3: Retina, DPI and GPU identity joined the key. 4: Steam on wined3d layers starts without GPU compositing. 5: d3d12 no longer forced built-in by the environment (the pipeline cache needs the registry to decide)

    /// What a running bottle was started with. A launch needing anything else restarts it: these are read when Wine
    /// starts (Retina mode and DPI by the Mac driver, the GPU identity by each process), so changing them mid-session did nothing.
    /// AVX is in it too: Rosetta reads it when each process starts, and a game Steam starts inherits Steam's.
    /// So is NV12 (CPUFeatures.offerNV12), read by each process's media decoder the same way.
    static func sessionKey(_ a: Attempt, _ s: BottleSettings, avx: Bool = true, nv12: Bool = false, hands: Bool = false) -> String {
        a.label + "|" + String(s.msync) + String(s.muted) + String(s.metalHUD) + "|" + String(s.retina) + (s.desktopSize ?? "") + String(s.gpuSpoof) + (avx ? "" : "noavx") + (nv12 ? "nv12" : "") + (hands ? "hands" : "") + (s.commandBothClick == true ? "cmdboth" : "") + (s.allowTearing == true ? "tear" : "") + "|" + String(sessionRevision)
    }

    /// The last word after every layer failed. For DirectX 12 games Mullion is the main route and still a pre-release:
    /// vkd3d on MoltenVK can't offer what modern DX12 renderers ask for (Teardown 2.2: "Failed to found any suitable GPU
    /// adapter"), so a DX12 game that fails on Mullion usually has nowhere else to go yet.
    static func allLayersFailed(_ g: Game) -> String {
        if g.profile.dx12 {
            return "Every layer was tried and \(g.name) didn't stay open. It uses DirectX 12, whose main route on a Mac here is "
                 + "Mullion, still a pre-release: the log has the details, and a report at github.com/dttdrv/mullion/issues helps it improve."
        }
        return "Every layer was tried and \(g.name) didn't stay open. The log has the details."
    }

    struct Session: Codable { var key: String }
    static func sessionURL(_ b: Bottle) -> URL { b.ferryDir.appendingPathComponent("session.json") }

    /// Blocking. Call from a background thread.
    public func launch(_ game: Game, in bottle: Bottle, only: Attempt? = nil, autoFallback: Bool = true,
                       restartIfBusy: Bool = false, ignoreAntiCheat: Bool = false, onEvent: (Event) -> Void) {
        cancelled = false
        let blocking = game.antiCheat.filter { $0.severity == .blocks }
        if !blocking.isEmpty && !ignoreAntiCheat { onEvent(.blocked(blocking)); return }

        var settings = bottle.loadSettings()
        let gs = settings.games[game.id] ?? GameSettings()
        var chain = Layers.chain(for: game)
        if let forced = gs.layer { chain = [Attempt(layer: forced, args: [])] + chain.filter { $0.layer != forced } }
        else if let learned = gs.learnedLayer {
            let a = Attempt(layer: learned, args: gs.learnedArgs)
            chain = [a] + chain.filter { $0 != a }
        }
        if let only { chain = [only] }
        if !autoFallback { chain = Array(chain.prefix(1)) }
        let avx = CPUFeatures.advertiseAVX(game, gs)
        let nv12 = CPUFeatures.offerNV12(game)

        // Bottle-wide DPI awareness (Layers.awarenessText) is read by each program as it starts, so it is refreshed
        // here even when Steam is already open and this Play only hands the game over to it.
        try? Layers.ensureAwareness(bottle, engine: engine, settings: settings)
        try? Layers.ensureVCRuntime(game, bottle: bottle, engine: engine, settings: settings)
        if game.engine == .unreal { ElectraVideo.ensure(game, bottle: bottle) }   // video output path + PSO precaching

        for (i, attempt) in chain.enumerated() {
            if cancelled { onEvent(.finished("Cancelled.")); return }
            onEvent(.attempt(attempt, index: i + 1, of: chain.count))
            let key = Self.sessionKey(attempt, settings, avx: avx, nv12: nv12, hands: gs.bothHands == true)
            if engine.isRunning(bottle) {
                let running = (try? Data(contentsOf: Self.sessionURL(bottle))).flatMap { try? JSONDecoder().decode(Session.self, from: $0) }?.key
                if running != key {
                    if !restartIfBusy && i == 0 { onEvent(.needsRestart(running: running?.components(separatedBy: "|").first ?? "another setup")); return }
                    onEvent(.status("Restarting the bottle for \(attempt.label)…"))
                    try? engine.kill(bottle); try? engine.wait(for: bottle)
                }
            }
            if !engine.isRunning(bottle) {   // a fresh session: make sure resolution, DPI and GPU identity match the settings
                do { try Layers.ensureBottleDefaults(bottle, engine: engine, settings: settings) }
                catch { onEvent(.status("Couldn't refresh the bottle's display settings: \(error.localizedDescription)")) }
            }
            // This only removes a per-game DPI mark an earlier build set: awareness is bottle-wide now.
            try? Layers.ensureGameDPI(exe: game.exe.lastPathComponent, aware: false, bottle: bottle, engine: engine, settings: settings)
            let result = runOnce(game, bottle: bottle, settings: settings, gs: gs, attempt: attempt, avx: avx, nv12: nv12, sessionKey: key, onEvent: onEvent)
            switch result {
            case .worked:
                // The game has closed: compile what it recorded this session now, so the next Play finds it ready.
                if PsoCache.applies(game, layer: attempt.layer, settings: gs) {
                    let (b, e, s, logURL) = (bottle, engine, settings, Self.logURL(bottle))
                    DispatchQueue.global(qos: .utility).async {
                        let lines = PsoCache.warm(game, bottle: b, engine: e, settings: s)
                        if !lines.isEmpty, let h = try? FileHandle(forWritingTo: logURL) {
                            h.seekToEndOfFile(); h.write(Data((lines.joined(separator: "\n") + "\n").utf8)); try? h.close()
                        }
                    }
                }
                settings = bottle.loadSettings()
                var g = settings.games[game.id] ?? GameSettings()
                g.learnedLayer = attempt.layer; g.learnedArgs = attempt.args
                settings.games[game.id] = g
                try? bottle.save(settings)
                return
            case .gaveUp(let why): onEvent(.finished(why)); return
            case .crashed(let issues):
                onEvent(.failed(attempt, issues))
                // A missing runtime isn't a layer problem: stop and offer the fix instead of churning through layers.
                if issues.contains(where: { if case .winetricks = $0.fix { return true }; return false }) {
                    onEvent(.finished("Install the missing runtime, then press Play again.")); return
                }
                if issues.contains(where: { $0.fix == .engine }) {   // same fault on every layer: don't churn
                    onEvent(.finished("Stopped: Ferry's engine has a fault no graphics layer can avoid.")); return
                }
                if i + 1 < chain.count { try? engine.kill(bottle); try? engine.wait(for: bottle) }
            }
        }
        onEvent(.finished(Self.allLayersFailed(game)))
    }

    enum Outcome { case worked, crashed([Diagnose.Issue]), gaveUp(String) }

    /// A game that ended before `okAfter`: did someone close it (stop) or did the layer fail (try the next one)?
    static func closedByUser(lived: TimeInterval, logged: Bool, quickExit: TimeInterval) -> Bool {
        !logged && lived >= quickExit
    }

    private func runOnce(_ game: Game, bottle: Bottle, settings: BottleSettings, gs: GameSettings, attempt: Attempt,
                         avx: Bool, nv12: Bool, sessionKey: String, onEvent: (Event) -> Void) -> Outcome {
        let logURL = Self.logURL(bottle)
        // Every launch appends; a game spamming errors can add hundreds of MB. Keep one previous log, then start fresh.
        if let size = (try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > 16 << 20 {
            let old = logURL.deletingLastPathComponent().appendingPathComponent("session.old.log")
            try? FileManager.default.removeItem(at: old); try? FileManager.default.moveItem(at: logURL, to: old)
        }
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        guard let log = try? FileHandle(forWritingTo: logURL) else { return .gaveUp("Couldn't open the log file.") }
        defer { try? log.close() }
        let startOffset = log.seekToEndOfFile()
        log.write(Data("\n===== \(Date()) \(game.name) on \(attempt.label) =====\n".utf8))

        let layerEnv: [String: String], eng: Engine
        do {
            layerEnv = try Layers.environment(attempt.layer, engine: engine, bottle: bottle, settings: settings)
            eng = try Layers.engine(for: attempt.layer, base: engine)
            try Layers.installPlaceholders(overrides: layerEnv["WINEDLLOVERRIDES"] ?? "", from: eng, into: bottle)
        } catch { return .gaveUp(error.localizedDescription) }
        // DirectX 12 on Mullion: Ferry's pipeline cache beside the exe, warmed before the game opens (only when
        // something changed since the last warm-up). Any other layer: Ferry's d3d12.dll is taken away again.
        if game.profile.dx12 {
            let on = PsoCache.applies(game, layer: attempt.layer, settings: gs)
            PsoCache.prepare(game, on: on, bottle: bottle, engine: engine, settings: settings)
            if on {
                onEvent(.status("Preparing \(game.name)'s shaders (once per update, can take a few minutes)…"))
                for line in PsoCache.warm(game, bottle: bottle, engine: engine, settings: settings) { log.write(Data((line + "\n").utf8)) }
            }
        }
        var extra = layerEnv
        if !avx { extra["FERRY_ADVERTISE_AVX"] = "0" }
        if gs.bothHands == true { extra["FERRY_BOTH_HANDS"] = "1" }   // winemac: Command + click = left + right held
        if nv12 { extra["FERRY_MF_NV12"] = "1" }
        for (k, v) in gs.environment { extra[k] = k == "WINEDLLOVERRIDES" ? [extra[k], v].compactMap { $0 }.joined(separator: ";") : v }

        // shortcut: arguments split on spaces (no quoting); fine for flags like -dx11 -windowed.
        let userArgs = gs.arguments.split(separator: " ").map(String.init)
        let fixArgs = Self.gameFixArgs(game, userArgs: userArgs)
        let p = Process()
        p.executableURL = eng.wine
        let steam = bottle.cDrive.appendingPathComponent("Program Files (x86)/Steam/steam.exe")
        if let id = game.steamAppID, FileManager.default.fileExists(atPath: steam.path) {
            // Steam's own switches go before -applaunch: what follows the app id is handed to the game.
            p.arguments = [steam.path] + Layers.steamClientArgs(attempt.layer) + ["-applaunch", String(id)] + fixArgs + attempt.args + userArgs
            p.currentDirectoryURL = steam.deletingLastPathComponent()
        } else {
            p.arguments = [game.exe.path] + fixArgs + attempt.args + userArgs
            p.currentDirectoryURL = game.exe.deletingLastPathComponent()
        }
        p.environment = eng.environment(for: bottle, settings: settings, extra: extra)
        p.standardOutput = log; p.standardError = log
        // Otherwise the first process that touches media (Steam's web helpers, a game's intro video) builds the
        // registry itself and blocks for minutes.
        eng.prepareMedia { onEvent(.status("Preparing video support (first run only)…")) }
        try? FileManager.default.createDirectory(at: bottle.ferryDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Session(key: sessionKey)).write(to: Self.sessionURL(bottle))
        // Read the game's data into the macOS file cache while Wine and Steam start, so later area loads come from
        // RAM. Background, utility priority, never waited on; stops if the launch is cancelled.
        Boost.preloadInBackground(game.folder, cancel: { [weak self] in self?.cancelled ?? true }) { bytes, secs in
            try? log.write(contentsOf: Data("ferry: preloaded \(bytes >> 20) MB of game data in \(String(format: "%.1f", secs)) s\n".utf8))
        }
        do { try p.run() } catch { return .gaveUp("Couldn't start Wine: \(error.localizedDescription)") }
        current = p
        onEvent(.status("Starting \(game.name)…"))

        let exeName = game.exe.lastPathComponent.lowercased()
        // Steam may start a different exe than the one Ferry picked (hl2.exe vs gmod.exe, a bootstrap launcher), so
        // anything running from the game's folder counts too, except helpers such as crash reporters.
        let folders = [bottle.windowsPath(for: game.folder).map { $0.lowercased() + "\\" },
                       game.folder.resolvingSymlinksInPath().path.lowercased() + "/"].compactMap { $0 }
        let t0 = Date()
        var seenAt: Date?
        var reportedOK = false
        while !cancelled {
            Thread.sleep(forTimeInterval: 1.5)
            let alive = Self.gameAlive(psOutput: Self.processList(), exe: exeName, folders: folders)
            if alive, seenAt == nil { seenAt = Date(); onEvent(.running(attempt)) }
            if let s = seenAt {
                if !alive {
                    let lived = Date().timeIntervalSince(s)
                    if lived >= okAfter { onEvent(.finished("\(game.name) closed.")); return .worked }
                    // Closing a game yourself inside the first 30 s looks just like a silent crash. Only an exit with
                    // an error in the log, or one too fast for anyone to have closed a window, moves on to the next
                    // layer: otherwise a game the user had just quit came straight back on another layer.
                    let logged = issues(since: startOffset, logURL: logURL, fallbackTitle: nil)
                    if Self.closedByUser(lived: lived, logged: !logged.isEmpty, quickExit: quickExit) {
                        return .gaveUp("\(game.name) closed after \(Int(lived)) s with no error logged. If it crashed, choose another graphics layer in its settings and press Play.")
                    }
                    return .crashed(issues(since: startOffset, logURL: logURL, fallbackTitle: "\(game.name) closed after \(Int(lived)) s"))
                }
                if !reportedOK && Date().timeIntervalSince(s) >= okAfter { reportedOK = true; onEvent(.working(attempt)) }
                continue
            }
            if !p.isRunning && game.steamAppID == nil {   // direct launch ended before the game ever showed up
                return .crashed(issues(since: startOffset, logURL: logURL, fallbackTitle: "\(game.name) exited at once"))
            }
            if Date().timeIntervalSince(t0) > appearTimeout {
                let found = issues(since: startOffset, logURL: logURL, fallbackTitle: nil)
                if found.contains(where: { $0.isCrash }) { return .crashed(found) }
                // Not a layer problem (Steam waiting on a login, an update, a dialog): don't burn through layers.
                return .gaveUp("\(game.name) didn't start within \(Int(appearTimeout / 60)) minutes. Check the Steam window for a login or update prompt. If Steam shows no window, choose Stop Everything in Bottle and press Play again.")
            }
        }
        return .gaveUp("Cancelled.")
    }

    private func issues(since offset: UInt64, logURL: URL, fallbackTitle: String?) -> [Diagnose.Issue] {
        var text = ""
        if let h = try? FileHandle(forReadingFrom: logURL) {
            try? h.seek(toOffset: offset)
            text = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
            try? h.close()
        }
        var found = Diagnose.read(text)
        if found.isEmpty, let t = fallbackTitle {
            found = [Diagnose.Issue(title: t, detail: "No error was logged. Trying the next graphics layer.", fix: .nextLayer, isCrash: true)]
        }
        return found
    }

    /// Switches a game needs under Wine whatever the layer. The user's own launch arguments win.
    /// Garry's Mod (4000): since its 10 Dec 2026 update gmod.exe starts gmod_win64.exe on any 64-bit Windows
    /// (IsWow64Process). That build's 64-bit Chromium renderer crashes under Wine (null read in libcef.dll while
    /// creating the first page), so the main menu shows "Menu failed to load". gmod.exe's own -force32bit keeps
    /// the 32-bit build, whose 32-bit Chromium loads the menu.
    static func gameFixArgs(_ game: Game, userArgs: [String]) -> [String] {
        let lower = Set(userArgs.map { $0.lowercased() })
        if game.steamAppID == 4000, lower.isDisjoint(with: ["-force32bit", "-force64bit"]) { return ["-force32bit"] }
        return []
    }

    /// This user's processes. Wine on macOS rewrites each process's argv to its Windows command line
    /// (rebuild_argv in dlls/ntdll/unix/env.c), so `ps` shows "C:\\…\\game.exe -args".
    static func processList() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-xww", "-o", "command="]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return out
    }

    /// True if a line names `exe` as a whole file name, or runs a non-helper exe from one of `folders` (lowercased,
    /// with a trailing separator). Our own `steam.exe -applaunch` line doesn't count.
    static func gameAlive(psOutput: String, exe: String, folders: [String]) -> Bool {
        let seps: Set<Character> = ["\\", "/", "\"", " "]
        for line in psOutput.lowercased().split(separator: "\n") {
            if line.contains("-applaunch") || line.hasPrefix("/bin/ps") { continue }
            var from = line.startIndex
            while let r = line.range(of: exe, range: from..<line.endIndex) {
                if r.lowerBound == line.startIndex || seps.contains(line[line.index(before: r.lowerBound)]) { return true }
                from = r.upperBound
            }
            for f in folders {
                guard let r = line.range(of: f), let e = line[r.upperBound...].range(of: ".exe") else { continue }
                let name = line[r.upperBound..<e.lowerBound].split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? ""
                if !name.isEmpty && !GameScanner.skipExe.contains(where: name.contains) { return true }
            }
        }
        return false
    }
}
