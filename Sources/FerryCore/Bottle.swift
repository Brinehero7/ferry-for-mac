import Foundation

public struct GameSettings: Codable, Equatable, Sendable {
    public var layer: GraphicsLayer?          // nil = automatic
    public var arguments: String = ""
    public var environment: [String: String] = [:]
    public var learnedLayer: GraphicsLayer?   // the layer that last got past the first 30 s
    public var learnedArgs: [String] = []
    /// Ferry's DirectX 12 pipeline cache on Mullion (PsoCache). nil = on; optional so older ferry.json files decode.
    public var pipelineCache: Bool?
    /// Rosetta advertising AVX/AVX2 to this game. nil = automatic (CPUFeatures.advertiseAVX).
    public var avx: Bool?
    /// Command + click holds both mouse buttons (two-handed grabs on a trackpad). Off unless set.
    public var bothHands: Bool?
    public init() {}
}

public struct BottleSettings: Codable, Equatable, Sendable {
    public var gpuSpoof = true      // report a common AMD card so games don't refuse "unsupported" Apple GPUs
    public var msync = true         // CodeWeavers' Mach-semaphore sync: faster, fewer stalls
    public var retina = false
    /// With Retina on: the desktop size games start with, "WxH" in pixels (e.g. "2336x1460", one of the Mac's own
    /// modes between the point and full-pixel sizes). nil = the screen's full pixels. Wine patch: desktop-size.patch.
    public var desktopSize: String?
    /// The in-between size offered in the Resolution picker: about two thirds of the screen's pixels across (2336 on a
    /// 3456-pixel screen, asked for 2026-12-08), with the screen's own shape. A 16:10 2336x1460 on the 3456x2234 MacBook
    /// screen made Wine letterbox the game (picture from y=37 to 2197, measured with a probe): black bars, not full screen.
    public static func middleSize(screenWidth w: Int, screenHeight h: Int) -> String? {
        guard w > 0, h > 0 else { return nil }
        let mw = Int((Double(w) * 2336 / 3456 / 2).rounded()) * 2
        let mh = Int((Double(mw) * Double(h) / Double(w) / 2).rounded()) * 2
        return mw >= 640 && mh >= 480 && mw < w ? "\(mw)x\(mh)" : nil
    }
    public var muted = false
    public var metalHUD = false
    /// The Command key works as left + right mouse buttons together in games (tap = both click, hold = both held).
    /// Optional so older ferry.json files still decode. Wine patch: command-both-click.patch (FERRY_COMMAND_BOTH).
    public var commandBothClick: Bool?
    /// true = let games tear (V-Sync not forced). nil = Ferry keeps every frame synced to the display, which
    /// stops screen tearing. Wine patch: force-vsync.patch (on by default; FERRY_ALLOW_TEARING=1 turns it off).
    public var allowTearing: Bool?
    public var games: [String: GameSettings] = [:]
    public init() {}
}

public struct Bottle: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let url: URL
    public init(name: String, url: URL) { self.name = name; self.url = url }
    public var settingsURL: URL { url.appendingPathComponent("ferry.json") }
    public var ferryDir: URL { url.appendingPathComponent("ferry") }
    public var cDrive: URL { url.appendingPathComponent("drive_c") }

    public func loadSettings() -> BottleSettings {
        (try? Data(contentsOf: settingsURL)).flatMap { try? JSONDecoder().decode(BottleSettings.self, from: $0) } ?? BottleSettings()
    }
    public func save(_ s: BottleSettings) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(s).write(to: settingsURL, options: .atomic)
    }

    /// C:\Program Files\x → <bottle>/dosdevices/c:/Program Files/x
    public func unixPath(forWindows p: String) -> URL? {
        let s = p.replacingOccurrences(of: "\\\\", with: "\\").replacingOccurrences(of: "\\", with: "/")
        guard s.count >= 2, s.dropFirst().first == ":" else { return nil }
        let drive = url.appendingPathComponent("dosdevices/\(s.prefix(1).lowercased()):").resolvingSymlinksInPath()
        let rest = s.dropFirst(2).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return rest.isEmpty ? drive : drive.appendingPathComponent(rest)
    }

    /// The Windows user this bottle's profile belongs to. Wine names it after $USER, so a bottle made by CrossOver
    /// (C:\\users\\crossover) must keep running as "crossover" or its saves and settings vanish from view.
    public var windowsUser: String? {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: cDrive.appendingPathComponent("users").path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0.lowercased() != "public" }
        return names.count == 1 ? names[0] : nil
    }

    /// Wine arguments that run a Mac file: an .exe directly; an .msi through msiexec, which needs a Windows path
    /// because it reads "/Users/…" as a command-line switch.
    public func programArgs(_ u: URL) -> [String] {
        u.pathExtension.lowercased() == "msi" ? ["msiexec", "/i", windowsPath(for: u) ?? u.path] : [u.path]
    }

    public func windowsPath(for u: URL) -> String? {
        let c = cDrive.resolvingSymlinksInPath().path, p = u.resolvingSymlinksInPath().path
        if p.hasPrefix(c) { return "C:" + p.dropFirst(c.count).replacingOccurrences(of: "/", with: "\\") }
        return "Z:" + p.replacingOccurrences(of: "/", with: "\\")
    }
}

public enum BottleError: LocalizedError {
    case exists(String), invalidName(String), notFound(String), failed(String)
    public var errorDescription: String? {
        switch self {
        case .exists(let n): "A bottle named “\(n)” already exists."
        case .invalidName(let n): "“\(n)” can't be used as a bottle name."
        case .notFound(let n): "No bottle named “\(n)”."
        case .failed(let m): m
        }
    }
}

public struct BottleStore: Sendable {
    public let root: URL
    public static let crossOverRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CrossOver/Bottles")

    public init(root: URL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/\(Brand.name)/Bottles")) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func list() -> [Bottle] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && FileManager.default.fileExists(atPath: root.appendingPathComponent("\($0)/system.reg").path) }
            .sorted().map { Bottle(name: $0, url: root.appendingPathComponent($0)) }
    }

    public func bottle(_ name: String) throws -> Bottle {
        guard let b = list().first(where: { $0.name == name }) else { throw BottleError.notFound(name) }
        return b
    }

    static func validate(_ name: String) throws {
        let bad = name.isEmpty || name.hasPrefix(".") || name.contains("/") || name.contains(":") || name.count > 64
        if bad { throw BottleError.invalidName(name) }
    }

    /// New 64-bit bottle (WoW64, so 32-bit programs run too).
    public func create(_ name: String, engine: Engine) throws -> Bottle {
        try Self.validate(name)
        let dir = root.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw BottleError.exists(name) }
        let stage = try staging("creating", name)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        return try finish(Bottle(name: name, url: stage), engine: engine, as: dir) { b in
            let r = try engine.run(["wineboot", "--init"], bottle: b, settings: BottleSettings(), timeout: 600)
            guard r.status == 0 else {   // system.reg only reaches disk once the server flushes: checked in finish()
                throw BottleError.failed(r.timedOut ? "Setting up the bottle took over 10 minutes and was stopped."
                                                    : "wineboot failed (\(r.status)): \(r.output.suffix(800))")
            }
        }
    }

    /// A hidden folder (list() skips dot names) where a bottle is built, so it never shows half-made in the sidebar
    /// and a failure can only ever delete the staging copy. Leftovers from an earlier crash are ours to clear.
    func staging(_ verb: String, _ name: String) throws -> URL {
        let u = root.appendingPathComponent(".\(verb)-\(name)")
        if FileManager.default.fileExists(atPath: u.path) { try FileManager.default.removeItem(at: u) }
        return u
    }

    /// Runs `setup` in the staging bottle, applies Ferry's defaults, waits for Wine to flush the registry, then
    /// renames the folder into place (the wineserver is keyed by inode, so it must be stopped first).
    func finish(_ staged: Bottle, engine: Engine, as dir: URL, settings: BottleSettings = BottleSettings(),
                _ setup: (Bottle) throws -> Void) throws -> Bottle {
        do {
            try setup(staged)
            try Layers.applyBottleDefaults(staged, engine: engine, settings: settings)   // reuses the still-warm server
            try staged.save(settings)
            try engine.wait(for: staged)
            if engine.isRunning(staged) { try engine.kill(staged) }   // `-w` timed out: something still runs in it
            guard FileManager.default.fileExists(atPath: staged.url.appendingPathComponent("system.reg").path) else {
                throw BottleError.failed("Wine finished but wrote no registry; the bottle is unusable.")
            }
            guard !FileManager.default.fileExists(atPath: dir.path) else { throw BottleError.exists(dir.lastPathComponent) }
            try FileManager.default.moveItem(at: staged.url, to: dir)
            return Bottle(name: dir.lastPathComponent, url: dir)
        } catch {
            engine.killBottle(staged)
            try? FileManager.default.removeItem(at: staged.url)   // only the staging folder: nothing the user has used
            throw error
        }
    }

    public func crossOverBottles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: Self.crossOverRoot.path)) ?? [])
            .filter { FileManager.default.fileExists(atPath: Self.crossOverRoot.appendingPathComponent("\($0)/system.reg").path) }.sorted()
    }

    /// Copies a CrossOver bottle. APFS clones the files, so even a 42 GB bottle takes seconds and no extra space;
    /// the CrossOver original is never modified.
    public func importCrossOver(_ name: String, as newName: String? = nil, engine: Engine) throws -> Bottle {
        let target = newName ?? name
        try Self.validate(target)
        let src = Self.crossOverRoot.appendingPathComponent(name), dst = root.appendingPathComponent(target)
        guard FileManager.default.fileExists(atPath: src.appendingPathComponent("system.reg").path) else { throw BottleError.notFound(name) }
        guard !FileManager.default.fileExists(atPath: dst.path) else { throw BottleError.exists(target) }
        let stage = try staging("importing", target)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/cp")
        p.arguments = ["-c", "-R", "-p", src.path, stage.path]   // -c = clonefile
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: stage)
            throw BottleError.failed("Copy failed (cp exit \(p.terminationStatus)).")
        }
        // CrossOver's original is never touched; on failure only the staging clone is removed.
        // Keep CrossOver's High Resolution choice: resetting it to off while its 192 DPI stayed halved every game's screen.
        var settings = BottleSettings()
        settings.retina = Self.retinaMode(inUserReg: stage.appendingPathComponent("user.reg"))
        return try finish(Bottle(name: target, url: stage), engine: engine, as: dst, settings: settings) { b in
            let r = try engine.run(["wineboot", "--update"], bottle: b, settings: BottleSettings(), timeout: 600)
            guard r.status == 0 else {
                throw BottleError.failed(r.timedOut ? "Updating the bottle took over 10 minutes and was stopped."
                                                    : "wineboot --update failed: \(r.output.suffix(800))")
            }
        }
    }

    /// Whether a bottle's user.reg has `"RetinaMode"="y"` under `[Software\Wine\Mac Driver]` (CrossOver's High Resolution).
    static func retinaMode(inUserReg u: URL) -> Bool {
        guard let text = (try? String(contentsOf: u, encoding: .utf8)) ?? (try? String(contentsOf: u, encoding: .isoLatin1)) else { return false }
        var inMac = false
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") { inMac = line.hasPrefix("[Software\\\\Wine\\\\Mac Driver]"); continue }
            if inMac && line.lowercased().hasPrefix("\"retinamode\"=") { return line.lowercased().contains("=\"y") }
        }
        return false
    }

    /// Moves the bottle to the Trash (recoverable), never a hard delete.
    public func trash(_ b: Bottle, engine: Engine) throws {
        try? engine.kill(b)
        try FileManager.default.trashItem(at: b.url, resultingItemURL: nil)
    }
}
