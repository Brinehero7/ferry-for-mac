import Foundation
import Metal

/// What this Mac's GPU offers, asked of Metal rather than assumed. Apple9 (M3, M4) and newer have ray-tracing units;
/// older GPUs run Metal's ray tracing in compute.
public struct GPUCaps: Equatable, Sendable {
    public var hardwareRayTracing: Bool
    public var workingSetMB: Int
    public static let current: GPUCaps = {
        guard let d = MTLCreateSystemDefaultDevice() else { return GPUCaps(hardwareRayTracing: false, workingSetMB: 16384) }
        return GPUCaps(hardwareRayTracing: d.supportsFamily(.apple9), workingSetMB: Int(d.recommendedMaxWorkingSetSize >> 20))
    }()
}

/// The translation layers that turn a game's Direct3D calls into something a Mac GPU runs.
public enum GraphicsLayer: String, Codable, CaseIterable, Identifiable, Sendable {
    case mullion, dxmt, dxvk, vkd3d, wined3d, wined3dVulkan
    public var id: String { rawValue }
    /// Settings written by Ferry (D3DMetal era) may name "d3dmetal"; Ferry for Mac has no D3DMetal, and Mullion is
    /// its DirectX 12 route, so that choice carries over instead of making the whole settings file unreadable.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let l = GraphicsLayer(rawValue: raw == "d3dmetal" ? "mullion" : raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown layer \(raw)"))
        }
        self = l
    }
    public var title: String {
        switch self {
        case .mullion: "Mullion"
        case .dxmt: "DXMT"
        case .dxvk: "DXVK"
        case .vkd3d: "vkd3d"
        case .wined3d: "WineD3D"
        case .wined3dVulkan: "WineD3D Vulkan"
        }
    }
    public var detail: String {
        switch self {
        case .mullion: "DirectX 10/11/12 → Metal. Open source (DXMT fork, github.com/dttdrv/mullion); the main route for DX12."
        case .dxmt: "DirectX 10/11 → Metal. Fastest open-source path for DX11."
        case .dxvk: "DirectX 10/11 → Vulkan → MoltenVK → Metal."
        case .vkd3d: "DirectX 12 → Vulkan → MoltenVK, Wine's own (as in CrossOver). Many DX12 games hit Metal limits here."
        case .wined3d: "DirectX 1–9 (and 10/11 at a stretch) → OpenGL. Most compatible with old games."
        case .wined3dVulkan: "DirectX 1–9 → Vulkan → MoltenVK. A second route for older games when OpenGL fails (DX10/11 stop at feature level 9_3 here)."
        }
    }
}

public struct Attempt: Equatable, Codable, Sendable {
    public var layer: GraphicsLayer
    public var args: [String]       // e.g. ["-dx11"] to steer a DX12-capable game onto DXMT
    public init(layer: GraphicsLayer, args: [String]) { self.layer = layer; self.args = args }
    public var label: String { args.isEmpty ? layer.title : "\(layer.title) \(args.joined(separator: " "))" }
}

public enum Layers {
    /// The order to try layers in. The first entry is the best guess; the rest are automatic fallbacks.
    public static func chain(for g: Game) -> [Attempt] {
        let p = g.profile
        // Flags that make an engine pick DirectX 11 when it would default to 12.
        let dx11Flag: [String] = switch g.engine {
            case .unreal: ["-dx11"]
            case .unity: ["-force-d3d11"]
            default: []
        }
        var c: [Attempt] = []
        func add(_ l: GraphicsLayer, _ a: [String] = []) { if !c.contains(Attempt(layer: l, args: a)) { c.append(Attempt(layer: l, args: a)) } }

        if p.dx12 {
            add(.mullion)
            if p.dx11 || !dx11Flag.isEmpty { add(.dxmt, dx11Flag); add(.dxvk, dx11Flag) }
            add(.vkd3d)
            if p.dx11 || !dx11Flag.isEmpty { add(.wined3d, dx11Flag) }
        } else if p.dx11 {
            // DXMT 0.80 first: the released, proven DX11 path. Mullion (a pre-release fork of it) is the next stop.
            add(.dxmt); add(.mullion); add(.dxvk)
            add(.wined3d)
        } else if p.dx9 || p.dx8 {
            add(.wined3d); add(.wined3dVulkan)   // DXVK-macOS has no d3d9
        } else {
            add(.wined3d)   // OpenGL, Vulkan or unknown: Wine's own path; Vulkan goes to MoltenVK by itself
            if !p.gl && !p.vulkan { add(.dxmt); add(.dxvk) }
        }
        return c
    }

    /// Environment for a launch on a layer (pair it with `engine(for:base:)`, which supplies the layer's DLLs).
    /// dxgi is Wine's everywhere but DXMT and Mullion: DXVK's d3d11 finds its Vulkan GPU through Wine's dxgi
    /// (as in CrossOver), and Wine's d3d12 (vkd3d) needs it. d3d12 isn't here: the bottle's registry makes it built-in
    /// (`defaultsText`, which ignores any native d3d12.dll left in a bottle), and a game with Ferry's pipeline cache gets a
    /// per-exe native-first entry (`psoCacheText`). Wine reads the environment before the registry, so d3d12=b here would
    /// keep the cache from ever loading.
    public static func environment(_ l: GraphicsLayer, engine: Engine, bottle: Bottle, settings s: BottleSettings) throws -> [String: String] {
        var env: [String: String] = [:]
        let wineD3D = "dxgi,d3d11,d3d10core,d3d9,d3d12core=b"
        switch l {
        case .wined3d:
            env["WINEDLLOVERRIDES"] = wineD3D
            // CodeWeavers' wined3d picks Vulkan on macOS unless told (directx.c, CW HACK 18311). On Khronos MoltenVK
            // that caps D3D11 at feature level 9_3, which DX10/11 games refuse; OpenGL reaches 10_1 (measured).
            env["WINE_D3D_CONFIG"] = "renderer=gl"
        case .vkd3d:
            env["WINEDLLOVERRIDES"] = wineD3D
            env.merge(vulkanCache(engine: engine, bottle: bottle)) { $1 }
        case .wined3dVulkan:
            env["WINEDLLOVERRIDES"] = wineD3D
            env["WINE_D3D_CONFIG"] = "renderer=vulkan"
            env.merge(vulkanCache(engine: engine, bottle: bottle)) { $1 }
        case .dxmt:
            env["WINEDLLOVERRIDES"] = "dxgi,d3d11,d3d10core,winemetal,d3d12core=b"
            env["DXMT_CONFIG_FILE"] = try dxmtConfig(bottle, spoof: s.gpuSpoof).path
        case .dxvk:
            env["WINEDLLOVERRIDES"] = wineD3D
            env["DXVK_ASYNC"] = "1"   // compile shaders in the background: less stutter on first sight
            env["DXVK_STATE_CACHE_PATH"] = bottle.ferryDir.path
            env.merge(vulkanCache(engine: engine, bottle: bottle)) { $1 }
        case .mullion:
            // d3d12 stays out of the list for the same reason as above: the registry makes it built-in, which on
            // this engine copy is Mullion's, and the pipeline cache's per-exe entry must be able to outrank it.
            env["WINEDLLOVERRIDES"] = "dxgi,d3d11,d3d10core,winemetal,d3d12core=b"
            env["MULLION_CONFIG_FILE"] = try mullionConfig(bottle, spoof: s.gpuSpoof).path
        }
        return env
    }

    /// Ferry's Vulkan pipeline cache (vkcache/ferry_vkcache.c) for the layers that draw through MoltenVK. vkd3d keeps no
    /// pipelines between runs, and builds each GPU pipeline at its first draw: a long shader took 1,945 ms there cold,
    /// 99 ms on the next run (macOS's Metal cache alone) and 4.5 ms with this cache (measured 2026-12-08).
    /// Wine opens MoltenVK directly, with no Vulkan loader to add a layer to; CodeWeavers' win32u opens CX_LIBVULKAN
    /// instead, but only while CX_ACTIVE_GRAPHICS_BACKEND is "wined3d" (vulkan_init_once). The only other reader of
    /// that variable checks for "d3dmetal" (NtGdiDdDDIQueryAdapterInfo), so these layers lose nothing by it.
    /// The library forwards every call to MoltenVK and saves to <bottle>/ferry/vkcache/<exe>.ferryvk.
    static func vulkanCache(engine: Engine, bottle: Bottle) -> [String: String] {
        guard let lib = vulkanCacheLibrary(engine: engine) else { return [:] }
        let dir = bottle.ferryDir.appendingPathComponent("vkcache")
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return [:] }
        return ["CX_ACTIVE_GRAPHICS_BACKEND": "wined3d", "CX_LIBVULKAN": lib.path,
                "FERRY_VK_REAL": engine.lib64.appendingPathComponent("libMoltenVK.dylib").path,
                "FERRY_VK_CACHE_DIR": dir.path]
    }

    /// Ferry.app/Contents/SharedSupport/vkcache, or build/vkcache in a dev checkout (engine/ beside build/).
    static func vulkanCacheLibrary(engine: Engine) -> URL? {
        let up = engine.root.deletingLastPathComponent()
        return [up.appendingPathComponent("vkcache"), up.appendingPathComponent("build/vkcache")]
            .map { $0.appendingPathComponent("libferryvk.dylib") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Switches for Steam's own client when a game goes through it on this layer. Steam's window is a Chromium view
    /// drawn by ANGLE on D3D11. On Wine's own d3d11 (wined3d: the WineD3D layers and vkd3d run on the plain engine)
    /// ANGLE fails a buffer allocation (cef_log.txt: "ResourceManager11::allocate ... HRESULT: 0x8876086A") and then
    /// reads a null pointer in libglesv2 on Chrome_InProcGpuThread: "steamwebhelper.exe has encountered a serious
    /// problem", again on every restart Steam gives it (seen 2026-11-20 and 2026-11-26, Garry's Mod on WineD3D).
    /// Without the GPU, Chromium composites in software and never touches d3d11. The game itself is unaffected.
    public static func steamClientArgs(_ l: GraphicsLayer) -> [String] {
        switch l {
        case .wined3d, .wined3dVulkan, .vkd3d: ["-cef-disable-gpu"]
        case .dxmt, .dxvk, .mullion: []
        }
    }


    /// The Wine tree a layer runs on. Wine searches its own DLL folder before WINEDLLPATH (CodeWeavers' loader.c
    /// set_dll_path), so a layer can't be slotted in by path: each layer gets an APFS-cloned copy of the engine's
    /// bin + lib/wine with its DLLs written over Wine's built-in ones. Clones share disk blocks, so this costs ~nothing.
    public static func engine(for l: GraphicsLayer, base: Engine) throws -> Engine {
        switch l {
        case .wined3d, .wined3dVulkan, .vkd3d: return base
        case .dxmt: return try base.variant("dxmt")
        case .dxvk: return try base.variant("dxvk")
        case .mullion: return try base.variant("mullion")
        }
    }

    /// Wine loads a built-in DLL only if a same-named placeholder sits in the bottle's system folder (ntdll loader.c
    /// find_builtin_without_file gives up on any other name). wineboot writes those for Wine's own DLLs; a layer's extra
    /// ones (DXMT's winemetal.dll, which its dxgi/d3d11 import) get theirs here, or every game on it fails with
    /// "winemetal.dll not found". Only DLLs the layer overrides to built-in are placed; existing files are never replaced.
    public static func installPlaceholders(overrides: String, from eng: Engine, into b: Bottle) throws {
        let names = overrides.split(separator: ";").flatMap { ($0.split(separator: "=").first ?? "").split(separator: ",") }
        let win = b.cDrive.appendingPathComponent("windows"), fm = FileManager.default
        // WoW64 bottle: 64-bit DLLs in system32, 32-bit in syswow64. A 32-bit-only bottle has no syswow64.
        let pairs = fm.fileExists(atPath: win.appendingPathComponent("syswow64").path)
            ? [("x86_64-windows", "system32"), ("i386-windows", "syswow64")] : [("i386-windows", "system32")]
        for (arch, sys) in pairs {
            let src = eng.root.appendingPathComponent("lib/wine/\(arch)"), dst = win.appendingPathComponent(sys)
            guard fm.fileExists(atPath: dst.path) else { continue }
            for n in names {
                let s = src.appendingPathComponent("\(n).dll"), d = dst.appendingPathComponent("\(n).dll")
                if fm.fileExists(atPath: s.path) && !fm.fileExists(atPath: d.path) { try fm.copyItem(at: s, to: d) }
            }
        }
    }

    // Spoofed card: AMD Radeon RX 6800 XT (Navi 21). AMD rather than NVIDIA so games don't go looking for NVAPI/DLSS.
    public static let spoofVendor: UInt32 = 0x1002, spoofDevice: UInt32 = 0x73BF, spoofName = "AMD Radeon RX 6800 XT"
    /// MB games are told they have: what Metal recommends on this Mac, so an 8 GB Mac doesn't claim 16. Capped at 32 GB,
    /// the most any consumer card reports (the RTX 5090), so no game meets a figure it has never seen.
    static func spoofVRAM(_ c: GPUCaps) -> Int { min(c.workingSetMB, 32768) }

    /// DXMT brings its own dxgi, which reads DXVK-style dxgi.custom* keys (strings in DXMT 0.80's dxgi.dll).
    static func dxmtConfig(_ b: Bottle, spoof: Bool) throws -> URL { try layerConfig(b, file: "dxmt.conf", spoof: spoof) }

    /// Mullion keeps DXMT's dxgi.custom* keys (its mullion.conf documents them) and reads the file MULLION_CONFIG_FILE names.
    static func mullionConfig(_ b: Bottle, spoof: Bool) throws -> URL { try layerConfig(b, file: "mullion.conf", spoof: spoof) }

    static func layerConfig(_ b: Bottle, file: String, spoof: Bool) throws -> URL {
        try FileManager.default.createDirectory(at: b.ferryDir, withIntermediateDirectories: true)
        let u = b.ferryDir.appendingPathComponent(file)
        var lines = ["# written by Ferry"]
        if spoof {
            lines += [String(format: "dxgi.customVendorId = %04x", spoofVendor), String(format: "dxgi.customDeviceId = %04x", spoofDevice),
                      "dxgi.customDeviceDesc = \"\(spoofName)\""]
        }
        try (lines.joined(separator: "\n") + "\n").write(to: u, atomically: true, encoding: .utf8)
        return u
    }

    /// The .reg text applyBottleDefaults imports. `"name"=-` deletes a value (spoof turned off).
    static func defaultsText(_ s: BottleSettings, caps: GPUCaps = .current) -> String {
        let gpu = s.gpuSpoof
            ? [String(format: "\"VideoPciVendorID\"=dword:%08x", spoofVendor), String(format: "\"VideoPciDeviceID\"=dword:%08x", spoofDevice),
               "\"VideoMemorySize\"=\"\(spoofVRAM(caps))\""]
            : ["\"VideoPciVendorID\"=-", "\"VideoPciDeviceID\"=-", "\"VideoMemorySize\"=-"]
        let dpi = String(format: "\"LogPixels\"=dword:%08x", s.retina ? 192 : 96)
        return (["REGEDIT4", "", "[HKEY_CURRENT_USER\\Software\\Wine\\Direct3D]"] + gpu +
                ["", "[HKEY_CURRENT_USER\\Software\\Wine\\Mac Driver]", "\"RetinaMode\"=\"\(s.retina ? "y" : "n")\""] +
                // DPI must match Retina mode. 192 DPI without Retina makes Wine halve the desktop for programs that
                // aren't DPI-aware (a 1728-point screen showed games 864x559, and DPI-aware Steam drew at 200%: giant);
                // 96 DPI with Retina makes text tiny. win32u reads Control Panel\Desktop first (sysparams.c entry_LOGPIXELS);
                // Wine's font code reads its own key.
                ["", "[HKEY_CURRENT_USER\\Control Panel\\Desktop]", dpi, "", "[HKEY_CURRENT_USER\\Software\\Wine\\Fonts]", dpi] +
                // Wine's d3d12 everywhere, so a stray d3d12.dll in a game or system folder is never loaded. A per-exe
                // AppDefaults entry outranks this one (`psoCacheText`).
                ["", "[HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides]", "\"d3d12\"=\"builtin\"", ""])
            .joined(separator: "\r\n")
    }

    /// A game that isn't DPI-aware gets a scaled-down desktop (1728x1117 on a 3456x2234 Retina screen). With Retina on,
    /// Wine's per-program flag (win32u/sysparams.c: AppCompatFlags\Layers, keyed by the lower-case exe name) makes it
    /// system-aware, so it renders at the full pixel count. Only the game's own exe is marked, never Steam or a launcher,
    /// whose windows would turn tiny. nil when the name can't go in a REGEDIT4 file.
    static func gameDPIText(exe: String, aware: Bool) -> String? {
        let n = exe.lowercased()
        guard !n.isEmpty, n.allSatisfy({ $0.isASCII && $0 != "\"" && $0 != "\\" && !$0.isNewline }) else { return nil }
        return ["REGEDIT4", "", "[HKEY_CURRENT_USER\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AppCompatFlags\\Layers]",
                aware ? "\"\(n)\"=\"~ HIGHDPIAWARE\"" : "\"\(n)\"=-", ""].joined(separator: "\r\n")
    }

    /// Where the last successfully imported copy of each Ferry-made .reg file is kept.
    static func appliedURL(_ b: Bottle, _ name: String) -> URL { b.ferryDir.appendingPathComponent(name + ".reg") }
    static func appliedDefaults(_ b: Bottle) -> URL { appliedURL(b, "defaults") }

    /// Imports `text` with one regedit (each Wine start costs seconds under Rosetta, so never a `wine reg` per value), then
    /// records it as applied. Each import gets its own file, so the settings sheet and a launch can't trip over each other.
    static func importReg(_ text: String, as name: String, into b: Bottle, engine: Engine, settings s: BottleSettings) throws {
        try FileManager.default.createDirectory(at: b.ferryDir, withIntermediateDirectories: true)
        let wasRunning = engine.isRunning(b)
        let pending = b.ferryDir.appendingPathComponent(".\(name).\(UUID().uuidString).reg")
        defer { try? FileManager.default.removeItem(at: pending) }
        guard let data = text.data(using: .ascii) else { throw BottleError.failed("Settings text isn't plain ASCII.") }
        try data.write(to: pending, options: .atomic)
        let r = try engine.run(["regedit", "/S", b.windowsPath(for: pending) ?? pending.path], bottle: b, settings: s, timeout: 120)
        if r.status != 0 { throw BottleError.failed("Couldn't write the bottle's settings (regedit \(r.status)): \(r.output.suffix(300))") }
        try data.write(to: appliedURL(b, name), options: .atomic)
        // Flush the registry to disk when we started the server; if Steam or a game is open, `wineserver -w` would
        // just sit until they quit (the running server already has the new values).
        if !wasRunning { try engine.wait(for: b) }
    }

    /// Imports `text` only when it differs from what was last applied: a bottle made by an older Ferry (Retina off
    /// but 192 DPI), or one whose last import failed. Costs nothing when already current.
    static func ensureReg(_ text: String, as name: String, into b: Bottle, engine: Engine, settings s: BottleSettings) throws {
        if (try? Data(contentsOf: appliedURL(b, name))) == text.data(using: .ascii) { return }
        try importReg(text, as: name, into: b, engine: engine, settings: s)
    }

    /// With Retina on, every program in the bottle is treated as DPI-aware. Wine gives a program that never declared
    /// DPI awareness a half-size desktop (1728x1117 on a 3456x2234 screen) and doubles its window, but a Direct3D,
    /// OpenGL or Vulkan picture isn't doubled with it: Garry's Mod drew in the top-left quarter of a full-screen
    /// window, the rest black (2026-11-26). The default value of this key is Wine's own switch for "all programs"
    /// (win32u/sysparams.c get_app_compat_flags); marking one exe by name missed games whose real exe differs from
    /// the one found on disk, and games started from inside Steam. Old installers draw small with it: the price.
    ///
    /// The same file turns on Wine's faked display modes (EmulateModeset, win32u/sysparams.c; Wine reads it from the
    /// "X11 Driver" key whatever the driver). A game that switches to a size below the Retina one (Garry's Mod at
    /// 1728x1117, dgVoodoo2 asking for its game's size) used to make winemac drop the whole Mac display into a 1x mode,
    /// and Wine then laid the game out in an 864x559-point window in one corner (traced 2026-11-26). With this the
    /// change is only reported: the Mac stays in Retina, Wine maps the game's window onto the real screen and
    /// stretches its Vulkan picture (VK_EXT_swapchain_maintenance1, in MoltenVK). explorer.exe puts the mode back
    /// when the game exits, crashes included, so other windows (Steam) are doubled only while the game runs.
    static func awarenessText(_ s: BottleSettings) -> String {
        ["REGEDIT4", "", "[HKEY_CURRENT_USER\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AppCompatFlags\\Layers]",
         s.retina ? "@=\"~ HIGHDPIAWARE\"" : "@=-",
         "", "[HKEY_CURRENT_USER\\Software\\Wine\\X11 Driver]",
         s.retina ? "\"EmulateModeset\"=\"y\"" : "\"EmulateModeset\"=-",
         // The desktop size Wine starts with (desktop-size.patch). Wine only reads it when it sets the desktop up, so
         // a change takes a restart of the bottle (Launcher's session key has it).
         s.retina && s.desktopSize != nil ? "\"EmulateModesetSize\"=\"\(s.desktopSize!)\"" : "\"EmulateModesetSize\"=-",
         ""].joined(separator: "\r\n")
    }

    /// Read by each program as it starts, so unlike Retina mode and DPI this is applied to a running bottle too:
    /// the next game Steam starts picks it up.
    public static func ensureAwareness(_ b: Bottle, engine: Engine, settings s: BottleSettings) throws {
        // Nothing to undo in a bottle that never had the flag.
        if !s.retina && !FileManager.default.fileExists(atPath: appliedURL(b, "awareness").path) { return }
        try ensureReg(awarenessText(s), as: "awareness", into: b, engine: engine, settings: s)
    }

    /// Call before starting anything in a bottle (a game, Steam, an installer). Retina mode and DPI are read when Wine
    /// starts, so a running bottle keeps what it started with; only the per-program DPI flag is refreshed there.
    public static func prepareFreshSession(_ b: Bottle, engine: Engine, settings s: BottleSettings) {
        if !engine.isRunning(b) { try? ensureBottleDefaults(b, engine: engine, settings: s) }
        try? ensureAwareness(b, engine: engine, settings: s)
    }

    /// The layer for everything started outside Play: an installer (Steam's setup opens Steam when it finishes), Open
    /// Steam, Run Program…, `ferry run`. These used to start on the bare engine, i.e. CodeWeavers' wined3d on Vulkan,
    /// whose D3D11 stops at feature level 9_3 on MoltenVK: Chromium's ANGLE then gets no GLES 3 ("Requested GLES
    /// version (3.0) is greater than max supported (2, 0)" in Steam's cef_log.txt) and a freshly installed Steam
    /// opened as a black window (2026-11-26). DXMT gives 11_0 and is what Steam was seen drawing on.
    public static let programLayer = GraphicsLayer.dxmt

    /// The engine copy and environment for `programLayer`, with its placeholder DLLs in the bottle. Falls back to the
    /// bare engine when the layer can't be set up (an engine built without it): a program that starts beats none.
    static func programSetup(_ b: Bottle, engine base: Engine, settings s: BottleSettings,
                             layer: GraphicsLayer = programLayer) -> (engine: Engine, extra: [String: String]) {
        do {
            let env = try environment(layer, engine: base, bottle: b, settings: s)
            let eng = try engine(for: layer, base: base)
            try installPlaceholders(overrides: env["WINEDLLOVERRIDES"] ?? "", from: eng, into: b)
            return (eng, env)
        } catch { return (base, [:]) }
    }

    /// Starts a Windows program (not a game: Play has its own route through the layers) and waits for it to end.
    @discardableResult
    public static func runProgram(_ args: [String], bottle b: Bottle, engine base: Engine, settings s: BottleSettings,
                                  layer: GraphicsLayer = programLayer, timeout: TimeInterval = 3600) throws -> RunResult {
        prepareFreshSession(b, engine: base, settings: s)
        // A program started here isn't what the Launcher recorded for this bottle: forget the session, so the next
        // Play restarts cleanly instead of joining a Steam it didn't set up.
        try? FileManager.default.removeItem(at: Launcher.sessionURL(b))
        let (eng, extra) = programSetup(b, engine: base, settings: s, layer: layer)
        eng.prepareMedia()   // one registry per engine copy; without it Steam's web helpers block on the first scan
        return try eng.run(args, bottle: b, settings: s, extra: extra, timeout: timeout)
    }

    public static func ensureBottleDefaults(_ b: Bottle, engine: Engine, settings s: BottleSettings) throws {
        try ensureReg(defaultsText(s), as: "defaults", into: b, engine: engine, settings: s)
    }

    /// Microsoft's Visual C++ 2015-2022 runtime, once its installer has put the real DLLs in system32, is used instead
    /// of Wine's own copies. Wine prefers its built-in msvcp140 family even when Microsoft's file sits in system32, and a
    /// program reading that file's version gets Wine's instead. Unreal Engine 5's launcher (BootstrapPackagedGame)
    /// does exactly that: x64 key fine, then the version of system32\msvcp140_2.dll, answered by Wine's built-in
    /// copy, so "Microsoft Visual C++ 2015-2022 Redistributable (x64) is required" came up on every start and the
    /// installer quit with 0x666, already installed (Poppy Playtime Chapter 5, traced with +reg,+module 2026-12-08).
    /// Only for the launcher itself (Wine's per-program AppDefaults key): made bottle-wide, Steam's steamwebhelper
    /// crashed on start over and over, each crash opening Wine's debugger in a console window (2026-12-09).
    /// Only DLLs that are really Microsoft's are listed, so a bottle without the runtime keeps Wine's and still gets
    /// the game's offer to install it.
    static let vcRuntimeDLLs = ["concrt140", "msvcp140", "msvcp140_1", "msvcp140_2", "msvcp140_atomic_wait",
                                "msvcp140_codecvt_ids", "vccorlib140", "vcomp140", "vcruntime140", "vcruntime140_1",
                                "vcruntime140_threads"]

    /// A PE file Wine made for its own built-in DLL carries "Wine builtin DLL" after the DOS header.
    static func isWineBuiltin(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 0x80)) ?? Data()
        return head.range(of: Data("Wine builtin DLL".utf8)) != nil || head.range(of: Data("Wine placeholder DLL".utf8)) != nil
    }

    static func vcRuntimeOverridesText(system32: URL, exes: [String]) -> String? {
        let native = vcRuntimeDLLs.filter { n in
            let f = system32.appendingPathComponent(n + ".dll")
            return FileManager.default.fileExists(atPath: f.path) && !isWineBuiltin(f)
        }
        guard native.contains("msvcp140"), native.contains("vcruntime140"), !exes.isEmpty else { return nil }
        var lines = ["REGEDIT4", ""]
        for exe in exes.sorted() where exe.allSatisfy({ $0.isASCII && $0 != "\\" && $0 != "]" }) {
            lines.append("[HKEY_CURRENT_USER\\Software\\Wine\\AppDefaults\\\(exe)\\DllOverrides]")
            lines += native.map { "\"\($0)\"=\"native,builtin\"" }
            lines.append("")
        }
        return lines.count > 2 ? lines.joined(separator: "\r\n") : nil
    }

    /// Unreal launchers in a game folder: an exe beside a folder of the same name holding Binaries/Win64
    /// (Chapter5/ch5_pro.exe next to Chapter5/ch5_pro/Binaries/Win64). Looks two levels down.
    static func unrealLaunchers(in folder: URL) -> [String] {
        let fm = FileManager.default
        var dirs = [folder]
        dirs += ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.hasDirectoryPath }
        return dirs.flatMap { d -> [String] in
            ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).filter { n in
                n.lowercased().hasSuffix(".exe") &&
                fm.fileExists(atPath: d.appendingPathComponent(String(n.dropLast(4))).appendingPathComponent("Binaries/Win64").path)
            }
        }
    }

    /// Read by each program as it loads the DLLs, so this works with Steam already open.
    public static func ensureVCRuntime(_ g: Game, bottle b: Bottle, engine: Engine, settings s: BottleSettings) throws {
        guard g.engine == .unreal,
              let text = vcRuntimeOverridesText(system32: b.cDrive.appendingPathComponent("windows/system32"),
                                                exes: unrealLaunchers(in: g.folder)) else { return }
        try ensureReg(text, as: "vcruntime-native-" + String(g.id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }), into: b, engine: engine, settings: s)
    }

    /// Per-bottle registry defaults: GPU identity for WineD3D, Retina mode and the matching DPI.
    public static func applyBottleDefaults(_ b: Bottle, engine: Engine, settings s: BottleSettings) throws {
        try importReg(defaultsText(s), as: "defaults", into: b, engine: engine, settings: s)
        try ensureAwareness(b, engine: engine, settings: s)
    }

    /// Marks (Retina on) or unmarks (off) the game's exe as DPI-aware. Read when the game's process starts, so this
    /// works with Steam already open. A game never marked needs nothing undone.
    public static func ensureGameDPI(exe: String, aware: Bool, bottle b: Bottle, engine: Engine, settings s: BottleSettings) throws {
        guard let text = gameDPIText(exe: exe, aware: aware) else { return }
        let name = "dpi-" + exe.lowercased()
        if !aware && !FileManager.default.fileExists(atPath: appliedURL(b, name).path) { return }
        try ensureReg(text, as: name, into: b, engine: engine, settings: s)
    }
}
