import Foundation

public struct RunResult: Sendable {
    public var status: Int32; public var output: String; public var timedOut = false
}

/// Runs `p` to completion with a deadline. Output goes to a temp file, not a pipe: Wine's children (wineserver,
/// services, a Steam an installer started) inherit stdout and keep a pipe open long after `p` exits, so reading a
/// pipe to EOF would hang until they all quit. `onTimeout` must make `p` exit (SIGTERM alone doesn't stop Wine).
func runToCompletion(_ p: Process, timeout: TimeInterval, onTimeout: () -> Void) throws -> RunResult {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-run-\(UUID().uuidString).log")
    FileManager.default.createFile(atPath: out.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: out) }
    let h = try FileHandle(forWritingTo: out)
    p.standardOutput = h; p.standardError = h; p.standardInput = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch { try? h.close(); throw error }
    try? h.close()   // the child has its own copy
    var timedOut = false
    if done.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        onTimeout()
        if done.wait(timeout: .now() + 15) == .timedOut { kill(p.processIdentifier, SIGKILL); done.wait() }
    }
    let text = String(decoding: (try? Data(contentsOf: out)) ?? Data(), as: UTF8.self)
    return RunResult(status: timedOut ? -1 : p.terminationStatus, output: text, timedOut: timedOut)
}

/// The Wine engine folder (Wine + every translation layer) and how to run things in it.
public struct Engine: Sendable {
    public let root: URL
    public var wine: URL { root.appendingPathComponent("bin/wine") }
    public var wineserver: URL { root.appendingPathComponent("bin/wineserver") }
    public var lib64: URL { root.appendingPathComponent("lib64") }

    public init(root: URL) { self.root = root }

    /// Ferry.app/Contents/SharedSupport/engine, else $FERRY_ENGINE, else an engine/ folder above the executable (dev builds).
    public static func locate() -> Engine? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let s = Bundle.main.sharedSupportURL { candidates.append(s.appendingPathComponent("engine")) }
        if let env = ProcessInfo.processInfo.environment["FERRY_ENGINE"] { candidates.append(URL(fileURLWithPath: env)) }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<6 { candidates.append(dir.appendingPathComponent("engine")); dir.deleteLastPathComponent() }
        return candidates.map(Engine.init).first { fm.isExecutableFile(atPath: $0.wine.path) }
    }

    /// A layer's engine tree, made at build time by build-wine.sh (engine/variants/<name>).
    public func variant(_ name: String) throws -> Engine {
        let v = Engine(root: root.appendingPathComponent("variants/\(name)"))
        guard FileManager.default.isExecutableFile(atPath: v.wine.path) else { throw BottleError.failed("The \(name) engine is missing; rebuild the engine.") }
        return v
    }

    // MARK: GStreamer (video, cutscenes, and the media in Steam's and other launchers' web views)

    /// Spelled with symlinks resolved: each layer reaches lib64 through a link, and GStreamer's registry is keyed on
    /// each plugin's path, so a spelling per layer would make every layer switch rebuild it.
    var gstreamer: URL { lib64.resolvingSymlinksInPath().appendingPathComponent("gstreamer") }

    /// One registry per engine copy, shared by every bottle and layer. Building it loads every plugin once, which under
    /// Rosetta took 243 s cold (2026-11-07): Steam's web helpers blocked on it, so Steam's window stayed frozen and was
    /// killed and restarted three times before its first paint.
    public var gstRegistry: URL {
        var h: UInt64 = 0xcbf29ce484222325   // FNV-1a: stable across launches, unlike hashValue
        for c in gstreamer.path.utf8 { h = (h ^ UInt64(c)) &* 0x100000001b3 }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/\(Brand.name)/gstreamer-registry-\(String(h, radix: 16)).bin")
    }

    func gstEnvironment() -> [String: String] {
        let gst = gstreamer
        return ["DYLD_FALLBACK_LIBRARY_PATH": [gst.deletingLastPathComponent().path, gst.appendingPathComponent("lib").path, "/usr/lib"].joined(separator: ":"),
                "GST_PLUGIN_SYSTEM_PATH": gst.appendingPathComponent("lib/gstreamer-1.0").path,
                "GST_PLUGIN_SCANNER": gst.appendingPathComponent("libexec/gstreamer-1.0/gst-plugin-scanner").path,
                "GST_REGISTRY": gstRegistry.path]
    }

    private static let mediaLock = NSLock()

    /// Brings the GStreamer registry up to date before any Wine process needs it. Under a second when nothing changed;
    /// minutes the first time a set of plugins is seen. Calls overlap safely: a second caller waits for the first.
    /// `onSlow` runs first when this will take long (no registry yet, or another caller is building it).
    public func prepareMedia(timeout: TimeInterval = 900, onSlow: () -> Void = {}) {
        let fm = FileManager.default, tool = gstreamer.appendingPathComponent("bin/gst-inspect-1.0")
        guard fm.isExecutableFile(atPath: tool.path) else { return }
        if !fm.fileExists(atPath: gstRegistry.path) { onSlow(); Self.mediaLock.lock() }
        else if !Self.mediaLock.try() { onSlow(); Self.mediaLock.lock() }
        defer { Self.mediaLock.unlock() }
        try? fm.createDirectory(at: gstRegistry.deletingLastPathComponent(), withIntermediateDirectories: true)
        let p = Process()
        // As x86_64, like Wine: the plugins are universal, and it is Rosetta translating each one that takes the time.
        p.executableURL = URL(fileURLWithPath: "/usr/bin/arch")
        p.arguments = ["-x86_64", tool.path, "decodebin"]
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("GST_") || k.hasPrefix("DYLD_") { env[k] = nil }
        p.environment = env.merging(gstEnvironment()) { $1 }
        _ = try? runToCompletion(p, timeout: timeout) { p.terminate() }
    }

    public func environment(for b: Bottle, settings s: BottleSettings, extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("WINE") || k.hasPrefix("DYLD_") || k.hasPrefix("DXVK_") || k.hasPrefix("GST_") { env[k] = nil }
        env["WINEPREFIX"] = b.url.path
        if s.commandBothClick == true { env["FERRY_COMMAND_BOTH"] = "1" }
        if s.allowTearing == true { env["FERRY_ALLOW_TEARING"] = "1" }   // winemac forces V-Sync unless this is set   // winemac reads it in every process
        if let u = b.windowsUser { env["USER"] = u }
        env["WINEDEBUG"] = env["FERRY_WINEDEBUG"] ?? "fixme-all"
        env["PATH"] = root.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        env.merge(gstEnvironment()) { $1 }
        env["WINEMSYNC"] = s.msync ? "1" : nil
        // Rosetta hides AVX/AVX2 from x86 code unless asked (measured in Wine, children too: CPUID avx2=0 without, 1 with,
        // and AVX2 code runs). A game built for AVX crashes or refuses without it.
        env["ROSETTA_ADVERTISE_AVX"] = "1"
        // macOS has only forward-compatible OpenGL 3.2+ core contexts. A game asking for core 3.3 without the
        // forward-compatible bit (Teardown: "Failed to create OpenGL context with version 3.3") is refused unless this
        // CodeWeavers switch adds the bit (dlls/winemac.drv/opengl.c, CW Hack 24834). It only changes requests that would fail.
        env["CX_FWD_COMPAT_GL_CTX"] = "1"
        if s.metalHUD { env["MTL_HUD_ENABLED"] = "1" }
        env["VK_ICD_FILENAMES"] = lib64.appendingPathComponent("MoltenVK_icd.json").path
        // Compile Metal shaders on as many threads as the GPU driver allows (MoltenVK default is off): shorter
        // shader-compile hitches under DXVK, vkd3d and WineD3D-Vulkan. Documented in MoltenVK 1.4 configuration docs.
        env["MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION"] = "1"
        // Default 3 (info) prints a device and extension dump from every process that touches Vulkan; errors only.
        env["MVK_CONFIG_LOG_LEVEL"] = env["FERRY_MVK_LOG_LEVEL"] ?? "1"
        var overrides = ["winemenubuilder.exe=d"]   // don't litter the Mac with Windows Start-menu shortcuts
        if s.muted { overrides.append("winecoreaudio.drv=d") }
        env["WINEDLLOVERRIDES"] = overrides.joined(separator: ";")
        for (k, v) in extra {
            if k == "WINEDLLOVERRIDES" { env[k] = [env[k], v].compactMap { $0 }.joined(separator: ";") }
            else if k == "WINEDLLPATH" || k == "DYLD_FALLBACK_LIBRARY_PATH" { env[k] = [v, env[k]].compactMap { $0 }.joined(separator: ":") }
            else { env[k] = v }
        }
        // A launch (CPUFeatures.advertiseAVX) or the person running ferry can take AVX away again.
        if env["FERRY_ADVERTISE_AVX"] == "0" { env["ROSETTA_ADVERTISE_AVX"] = nil }
        return env
    }

    /// Runs `wine <args>` (or a tool from engine/bin when args[0] is "wineserver") and waits.
    @discardableResult
    public func run(_ args: [String], bottle: Bottle, settings: BottleSettings, extra: [String: String] = [:],
                    timeout: TimeInterval = 300) throws -> RunResult {
        let p = Process()
        if args.first == "wineserver" { p.executableURL = wineserver; p.arguments = Array(args.dropFirst()) }
        else {
            // Wine's own tools come through here too (regedit for a settings import, wineboot): they must not drop
            // the Launcher's session record, or the next Play restarts a Steam that was fine. Layers.runProgram does that.
            p.executableURL = wine; p.arguments = args
        }
        p.environment = environment(for: bottle, settings: settings, extra: extra)
        let isServer = args.first == "wineserver"
        // A stuck Windows program lives on in its own processes after `wine` dies: end the whole bottle.
        // For a wineserver client (e.g. `-w` waiting on a running game) only the client is stopped.
        return try runToCompletion(p, timeout: timeout) {
            if isServer { p.terminate() } else { killBottle(bottle) }
        }
    }

    /// `wineserver -k` without going through run(), so a timeout can't recurse, then ends whatever it left behind.
    func killBottle(_ b: Bottle, send: (pid_t) -> Void = WineProcesses.sigkill) {
        let k = Process()
        k.executableURL = wineserver; k.arguments = ["-k"]
        k.environment = environment(for: b, settings: BottleSettings())
        k.standardOutput = FileHandle.nullDevice; k.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        k.terminationHandler = { _ in done.signal() }
        if (try? k.run()) != nil, done.wait(timeout: .now() + 15) == .timedOut { k.terminate() }
        WineProcesses.endLeftovers(inBottle: b.url.path, send: send)
    }

    /// Waits until every Wine process in the bottle has exited (so the registry is flushed to disk).
    public func wait(for b: Bottle) throws { try run(["wineserver", "-w"], bottle: b, settings: BottleSettings(), timeout: 120) }

    /// Stops everything running in the bottle.
    public func kill(_ b: Bottle) throws { killBottle(b) }

    /// Wine keeps one server per prefix at /tmp/.wine-<uid>/server-<dev>-<inode>/socket.
    public func isRunning(_ b: Bottle) -> Bool {
        var st = stat()
        guard stat(b.url.path, &st) == 0 else { return false }
        let dir = String(format: "/tmp/.wine-%d/server-%llx-%llx", getuid(), UInt64(st.st_dev), UInt64(st.st_ino))
        return FileManager.default.fileExists(atPath: dir + "/socket")
    }

    /// Sets a registry value, e.g. setReg(b, "HKCU\\Software\\Wine\\Direct3D", "VideoPciVendorID", dword: 0x1002).
    public func setReg(_ b: Bottle, _ key: String, _ name: String, dword: UInt32? = nil, string: String? = nil) throws {
        var args = ["reg", "add", key, "/v", name, "/f"]
        if let d = dword { args += ["/t", "REG_DWORD", "/d", String(d)] } else { args += ["/t", "REG_SZ", "/d", string ?? ""] }
        let r = try run(args, bottle: b, settings: b.loadSettings(), timeout: 60)
        if r.status != 0 { throw BottleError.failed("reg add \(key)\\\(name) failed: \(r.output.suffix(300))") }
    }
}
