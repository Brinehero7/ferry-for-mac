import Foundation

/// Ferry's DirectX 12 pipeline cache (pso/ferry_d3d12.c), for games on Mullion.
///
/// A D3D12 game builds each pipeline (shaders + render state) the first time it needs it; on a Metal layer that took
/// ~1.5 s for a long shader (measured 2026-12-08 on Apple's D3DMetal, which this cache was first built for), which is
/// the stutter on entering a new area. Ferry puts its own
/// d3d12.dll beside the game's exe: it passes everything to the real one, records every pipeline the game makes
/// (ferry-pso.bin, beside it), and rebuilds the recorded ones when the game creates its device.
/// Before a launch, `warm` rebuilds them with no game running (ferrywarm.exe), so the game finds them compiled:
/// 1,508 ms → 3.4 ms for a pipeline the layer had never seen in that program (measured on D3DMetal, probe shader).
/// Mullion keeps its own shader and pipeline caches on disk as well; whether its cache carries from the warm-up
/// helper to the game the way D3DMetal's did has not been measured yet, so the in-game rebuild at device creation is
/// the part relied on.
///
/// Only the Metal DX12 layer: on vkd3d every create cost ~45 ms whether or not it was rebuilt first (measured), so there the
/// cache would only add start-up time; vkd3d's real cost is at first draw, which Ferry's Vulkan cache
/// (`Layers.vulkanCache`) keeps instead. D3DMetal kept compiled pipelines per program name, which is why the warm-up
/// runs a copy of ferrywarm.exe named like the game's exe.
public enum PsoCache {
    static let marker = Data("FerryPSOCache v1".utf8)
    static let dll = "d3d12.dll", db = "ferry-pso.bin", stampName = "ferry-pso.warm"

    /// Ferry's built copies: Ferry.app/Contents/SharedSupport/pso, or build/pso in a dev checkout (engine/ beside it).
    public static func files(engine: Engine) -> (dll: URL, warm: URL)? {
        let up = engine.root.deletingLastPathComponent()
        for d in [up.appendingPathComponent("pso"), up.appendingPathComponent("build/pso")] {
            let a = d.appendingPathComponent(dll), b = d.appendingPathComponent("ferrywarm.exe")
            if FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: b.path) { return (a, b) }
        }
        return nil
    }

    public static func applies(_ g: Game, layer: GraphicsLayer, settings gs: GameSettings) -> Bool {
        g.profile.dx12 && layer == .mullion && gs.pipelineCache != false
    }

    /// The exes that create the device: the game's own, and for Unreal the real one under Binaries/Win64
    /// (the top-level exe of an Unreal game only starts `<Name>-Win64-Shipping.exe`).
    public static func targets(_ g: Game) -> [URL] {
        var out = [g.exe]
        let fm = FileManager.default
        for sub in (try? fm.contentsOfDirectory(at: g.folder, includingPropertiesForKeys: nil)) ?? [] {
            let bin = sub.appendingPathComponent("Binaries/Win64")
            for f in (try? fm.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.lowercased().hasSuffix("-shipping.exe") { out.append(f) }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.path.lowercased()).inserted }
    }

    /// True for a d3d12.dll Ferry wrote. Anything else is the game's own (or a mod's) and is never touched.
    public static func isOurs(_ u: URL) -> Bool {
        guard let d = try? Data(contentsOf: u, options: .mappedIfSafe) else { return false }
        return d.range(of: marker) != nil
    }

    /// Puts Ferry's d3d12.dll beside each target exe (new or replacing an older Ferry one; never a foreign one).
    /// Returns the exe names that have it.
    @discardableResult
    public static func install(_ g: Game, from src: URL) -> [String] {
        let fm = FileManager.default
        var names: [String] = []
        for exe in targets(g) {
            let dst = exe.deletingLastPathComponent().appendingPathComponent(dll)
            if fm.fileExists(atPath: dst.path) {
                guard isOurs(dst) else { continue }
                if !fm.contentsEqual(atPath: dst.path, andPath: src.path) {
                    let tmp = dst.deletingLastPathComponent().appendingPathComponent(".ferry-d3d12.tmp")
                    try? fm.removeItem(at: tmp)
                    guard (try? fm.copyItem(at: src, to: tmp)) != nil else { continue }
                    guard (try? fm.replaceItemAt(dst, withItemAt: tmp)) != nil else { try? fm.removeItem(at: tmp); continue }
                }
            } else if (try? fm.copyItem(at: src, to: dst)) == nil { continue }
            names.append(exe.lastPathComponent)
        }
        return names
    }

    /// Removes Ferry's d3d12.dll (and only Ferry's) from beside the game's exes; the recordings stay.
    public static func uninstall(_ g: Game) {
        for exe in targets(g) {
            let d = exe.deletingLastPathComponent().appendingPathComponent(dll)
            if isOurs(d) { try? FileManager.default.removeItem(at: d) }
        }
    }

    /// Per-exe load order: the game's folder d3d12.dll (Ferry's) first, else Wine's. `on: false` sets them back to
    /// Wine's alone. The bottle-wide default is built-in (Layers.defaultsText). nil when a name can't go in REGEDIT4.
    static func registryText(exes: [String], on: Bool) -> String? {
        guard !exes.isEmpty, exes.allSatisfy({ n in !n.isEmpty && n.allSatisfy { $0.isASCII && $0 != "\"" && $0 != "\\" && $0 != "]" && !$0.isNewline } })
        else { return nil }
        var lines = ["REGEDIT4", ""]
        for n in exes.sorted() {
            lines += ["[HKEY_CURRENT_USER\\Software\\Wine\\AppDefaults\\\(n)\\DllOverrides]", "\"d3d12\"=\"\(on ? "native,builtin" : "builtin")\"", ""]
        }
        return lines.joined(separator: "\r\n")
    }

    static func regName(_ g: Game) -> String { "pso-" + g.id.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// Turns the cache on or off for this launch: the DLL beside the exes and the matching load order.
    public static func prepare(_ g: Game, on: Bool, bottle b: Bottle, engine: Engine, settings s: BottleSettings) {
        var exes = targets(g).map(\.lastPathComponent)
        if on, let f = files(engine: engine) { exes = install(g, from: f.dll) } else if !on { uninstall(g) }
        guard let text = registryText(exes: exes, on: on && !exes.isEmpty) else { return }
        try? Layers.ensureReg(text, as: regName(g), into: b, engine: engine, settings: s)
    }

    /// What a warm-up depends on: the recording, macOS (its Metal compiler) and Mullion's d3d12core. When none changed since the
    /// last warm-up, there is nothing new to compile.
    static func stamp(db: URL, engine: Engine) -> String? {
        let fm = FileManager.default
        guard let a = try? fm.attributesOfItem(atPath: db.path), let size = a[.size] as? Int, size > 8,
              let m = a[.modificationDate] as? Date else { return nil }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let core = (try? engine.variant("mullion")).map { $0.root.appendingPathComponent("lib/wine/x86_64-windows/d3d12core.dll") }
        let d3dm = core.flatMap { try? fm.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        return "\(size) \(Int(m.timeIntervalSince1970)) \(os) \(d3dm.map { Int($0.timeIntervalSince1970) } ?? 0)"
    }

    /// Rebuilds every recorded pipeline on Mullion with no game running, once per change (see `stamp`). Returns
    /// a line per exe for the log. Runs ferrywarm.exe under the exe's own name, from the bottle's ferry folder.
    static let warmLock = NSLock()   // one warm-up at a time: after a session and before the next Play can meet

    @discardableResult
    public static func warm(_ g: Game, bottle b: Bottle, engine base: Engine, settings s: BottleSettings,
                            timeout: TimeInterval = 1800) -> [String] {
        guard let f = files(engine: base) else { return [] }
        warmLock.lock(); defer { warmLock.unlock() }
        var out: [String] = []
        let fm = FileManager.default
        for exe in targets(g) {
            let dir = exe.deletingLastPathComponent()
            let dbURL = dir.appendingPathComponent(db), stampURL = dir.appendingPathComponent(stampName)
            guard isOurs(dir.appendingPathComponent(dll)), let st = stamp(db: dbURL, engine: base) else { continue }
            if (try? String(contentsOf: stampURL, encoding: .utf8)) == st { continue }
            let wd = b.ferryDir.appendingPathComponent("pso-warm/" + regName(g))
            let helper = wd.appendingPathComponent(exe.lastPathComponent)
            try? fm.createDirectory(at: wd, withIntermediateDirectories: true)
            try? fm.removeItem(at: helper)
            guard (try? fm.copyItem(at: f.warm, to: helper)) != nil,
                  let winHelper = b.windowsPath(for: helper), let winDir = b.windowsPath(for: dir) else { continue }
            var (eng, extra) = Layers.programSetup(b, engine: base, settings: s, layer: .mullion)
            // The helper loads the game folder's d3d12.dll by path; Wine swaps in its own unless told native first.
            extra["WINEDLLOVERRIDES"] = [extra["WINEDLLOVERRIDES"], "d3d12=n,b"].compactMap { $0 }.joined(separator: ";")
            let t0 = Date()
            let r = try? eng.run([winHelper, winDir], bottle: b, settings: s, extra: extra, timeout: timeout)
            let secs = String(format: "%.1f", Date().timeIntervalSince(t0))
            if r?.status == 0 {
                try? st.write(to: stampURL, atomically: true, encoding: .utf8)
                out.append("ferry: shader cache for \(exe.lastPathComponent) warmed in \(secs) s")
            } else {
                out.append("ferry: shader cache warm-up for \(exe.lastPathComponent) failed (\(r.map { "status \($0.status)" } ?? "didn't start")): \(r?.output.suffix(200) ?? "")")
            }
        }
        return out
    }
}
