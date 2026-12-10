import Foundation
import FerryCore

// `ferry` — the same engine as Ferry.app, from the terminal.
let usage = """
usage: ferry engine
       ferry bottles
       ferry create <bottle>
       ferry import <crossover-bottle> [new-name]
       ferry games <bottle>
       ferry launch <bottle> <appid|name> [--layer dxmt|dxvk|vkd3d|wined3d|wined3dVulkan|mullion] [--no-fallback] [--restart] [--mute] [--ignore-anticheat]
       ferry run <bottle> [--layer <layer>] <program> [args...]
       ferry refresh <bottle>
       ferry tricks <bottle> <verb>...
       ferry diagnose <logfile>
       ferry pso <bottle> <appid|name|folder> status|on|off|warm
       ferry avx <bottle> <appid|name> status|on|off|auto
       ferry hands <bottle> <appid|name> status|on|off
       ferry kill <bottle>
"""

func fail(_ m: String) -> Never { FileHandle.standardError.write(Data((m + "\n").utf8)); exit(1) }
var args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { fail(usage) }
args.removeFirst()
func flag(_ f: String) -> Bool { if let i = args.firstIndex(of: f) { args.remove(at: i); return true }; return false }
func option(_ f: String) -> String? {
    guard let i = args.firstIndex(of: f), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}

let store = BottleStore()
if cmd == "diagnose" {
    guard let f = args.first, let text = try? String(contentsOfFile: f, encoding: .utf8) else { fail(usage) }
    for i in Diagnose.read(text) { print("• \(i.title): \(i.detail)  [fix: \(i.fix)]") }
    exit(0)
}
guard let engine = Engine.locate() else { fail("No engine found. Build it with scripts/build-wine.sh or set FERRY_ENGINE.") }
func bottle(_ n: String?) -> Bottle {
    guard let n else { fail(usage) }
    do { return try store.bottle(n) } catch { fail(error.localizedDescription) }
}

switch cmd {
case "engine":
    print("engine:  \(engine.root.path)")
    let r = try engine.run(["--version"], bottle: Bottle(name: "_", url: store.root), settings: BottleSettings(), timeout: 30)
    print("wine:    \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))")
    for l in ["dxmt", "dxvk", "mullion"] { print("layer:   \(l) \((try? engine.variant(l)) != nil ? "present" : "MISSING")") }

case "bottles":
    for b in store.list() { print("ferry      \(b.name)\(engine.isRunning(b) ? "  (running)" : "")") }
    for n in store.crossOverBottles() { print("crossover  \(n)  (import with: ferry import \"\(n)\")") }

case "create":
    let b = try store.create(args.first ?? "", engine: engine)
    print("created \(b.url.path)")

case "import":
    guard let src = args.first else { fail(usage) }
    let b = try store.importCrossOver(src, as: args.count > 1 ? args[1] : nil, engine: engine)
    print("imported \(src) → \(b.url.path)")

case "games":
    let b = bottle(args.first)
    for g in GameScanner.steamGames(in: b) {
        let chain = Layers.chain(for: g).map(\.label).joined(separator: " → ")
        print("\(g.steamAppID.map(String.init) ?? "-")\t\(g.name)\t\(g.engine.rawValue)\t\(g.profile.summary)\t\(g.exe.lastPathComponent)")
        print("\t\tlayers: \(chain)")
        for a in g.antiCheat { print("\t\tanti-cheat: \(a.name) (\(a.severity.rawValue)) \(a.file)") }
    }

case "launch":
    var layer: GraphicsLayer?
    if let name = option("--layer") {
        guard let l = GraphicsLayer(rawValue: name) else { fail("unknown layer \(name)") }
        layer = l
    }
    let noFallback = flag("--no-fallback"), restart = flag("--restart"), mute = flag("--mute"), ignoreAC = flag("--ignore-anticheat")
    let b = bottle(args.first)
    guard args.count > 1 else { fail(usage) }
    let q = args[1].lowercased()
    guard let g = GameScanner.steamGames(in: b).first(where: { String($0.steamAppID ?? -1) == q || $0.name.lowercased().contains(q) }) else { fail("no game matching \(args[1])") }
    // --mute is for this launch only: put the bottle's own setting back afterwards.
    let wasMuted = b.loadSettings().muted
    if mute && !wasMuted { var s = b.loadSettings(); s.muted = true; try b.save(s) }
    let l = Launcher(engine: engine)
    if let t = ProcessInfo.processInfo.environment["FERRY_OK_AFTER"].flatMap(Double.init) { l.okAfter = t }
    var outcome = 1
    l.launch(g, in: b, only: layer.map { Attempt(layer: $0, args: []) }, autoFallback: !noFallback, restartIfBusy: restart,
             ignoreAntiCheat: ignoreAC) { e in
        switch e {
        case .status(let s): print("…  \(s)")
        case .attempt(let a, let i, let n): print("[\(i)/\(n)] \(a.label)")
        case .running(let a): print("✓  game process up on \(a.label)")
        case .working(let a): print("✓✓ still running after \(Int(l.okAfter)) s on \(a.label) — remembered"); outcome = 0
        case .failed(let a, let issues): print("✗  \(a.label): " + issues.map { "\($0.title) — \($0.detail)" }.joined(separator: "; "))
        case .blocked(let f): print("⛔ " + f.map { "\($0.name): \($0.note)" }.joined(separator: "; "))
        case .needsRestart(let r): print("bottle is running \(r); pass --restart to restart it")
        case .finished(let s): print("—  \(s)")
        }
    }
    if mute && !wasMuted { var s = b.loadSettings(); s.muted = false; try? b.save(s) }   // exit() skips defer
    print("log: \(Launcher.logURL(b).path)")
    exit(Int32(outcome))

case "run":
    let b = bottle(args.first)
    var rest = Array(args.dropFirst()), layer = Layers.programLayer
    // Only before the program, so the program's own arguments are never read as Ferry's.
    if rest.count > 2 && rest[0] == "--layer" {
        guard let l = GraphicsLayer(rawValue: rest[1]) else { fail("unknown layer \(rest[1])") }
        layer = l; rest.removeFirst(2)
    }
    let r = try Layers.runProgram(rest, bottle: b, engine: engine, settings: b.loadSettings(), layer: layer, timeout: 3600)
    print(r.output); exit(r.status)

case "refresh":   // re-applies the bottle's display settings; on a running bottle only the per-program DPI flag
    let b = bottle(args.first)
    Layers.prepareFreshSession(b, engine: engine, settings: b.loadSettings())

case "tricks":
    let b = bottle(args.first)
    let r = try Winetricks.install(Array(args.dropFirst()), in: b, engine: engine)
    print(r.output.split(separator: "\n").suffix(15).joined(separator: "\n")); exit(r.status)

case "hands":   // Command + click holds both mouse buttons in this game (patches/both-hands-click.patch)
    let b = bottle(args.first)
    guard args.count > 2 else { fail(usage) }
    let q = args[1].lowercased()
    guard let g = GameScanner.steamGames(in: b).first(where: { String($0.steamAppID ?? -1) == q || $0.name.lowercased().contains(q) })
    else { fail("no game matching \(args[1])") }
    var s = b.loadSettings(); var gs = s.games[g.id] ?? GameSettings()
    switch args[2] {
    case "status": print("\(g.name): Command + click = both mouse buttons \(gs.bothHands == true ? "on" : "off")")
    case "on", "off":
        gs.bothHands = args[2] == "on" ? true : nil; s.games[g.id] = gs; try b.save(s)
        print("Command + click = both mouse buttons \(args[2]) for \(g.name); the bottle restarts on the next Play if it is running with the other setting")
    default: fail(usage)
    }

case "avx":   // AVX/AVX2 shown to a game by Rosetta: status, on, off, auto (Bink 2 games get it hidden: CPUFeatures)
    let b = bottle(args.first)
    guard args.count > 2 else { fail(usage) }
    let q = args[1].lowercased()
    guard let g = GameScanner.steamGames(in: b).first(where: { String($0.steamAppID ?? -1) == q || $0.name.lowercased().contains(q) })
    else { fail("no game matching \(args[1])") }
    var s = b.loadSettings(); var gs = s.games[g.id] ?? GameSettings()
    switch args[2] {
    case "status":
        let auto = !CPUFeatures.shipsBink2(g.folder)
        print("\(g.name): AVX \(CPUFeatures.advertiseAVX(g, gs) ? "shown" : "hidden") (\(gs.avx == nil ? "automatic" : "set by hand"); automatic would be \(auto ? "shown" : "hidden: ships Bink 2 videos"))")
    case "on", "off", "auto":
        gs.avx = args[2] == "auto" ? nil : args[2] == "on"; s.games[g.id] = gs; try b.save(s)
        print("AVX \(args[2]) for \(g.name); the bottle restarts on the next Play if it is running with the other setting")
    default: fail(usage)
    }

case "pso":   // DirectX 12 pipeline cache on Mullion: status, on, off (rollback: takes Ferry's d3d12.dll away), warm
    let b = bottle(args.first)
    guard args.count > 2 else { fail(usage) }
    let q = args[1].lowercased()
    // A Steam game by app id or name, or any game folder (non-Steam games): its main exe is picked as for Play.
    var isDir: ObjCBool = false
    let byFolder = FileManager.default.fileExists(atPath: args[1], isDirectory: &isDir) && isDir.boolValue
    let found = byFolder
        ? GameScanner.mainExecutable(in: URL(fileURLWithPath: args[1])).map { GameScanner.describe(name: URL(fileURLWithPath: args[1]).lastPathComponent, bottle: b.name, appID: nil, folder: URL(fileURLWithPath: args[1]), exe: $0) }
        : GameScanner.steamGames(in: b).first(where: { String($0.steamAppID ?? -1) == q || $0.name.lowercased().contains(q) })
    guard let g = found else { fail("no game matching \(args[1])") }
    var s = b.loadSettings(); var gs = s.games[g.id] ?? GameSettings()
    switch args[2] {
    case "status":
        print("\(g.name): DX12 \(g.profile.dx12), cache \(gs.pipelineCache == false ? "off" : "on")")
        for exe in PsoCache.targets(g) {
            let dir = exe.deletingLastPathComponent(), dll = dir.appendingPathComponent("d3d12.dll")
            let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("ferry-pso.bin").path)[.size] as? Int) ?? 0
            let state = !FileManager.default.fileExists(atPath: dll.path) ? "no d3d12.dll" : PsoCache.isOurs(dll) ? "Ferry's d3d12.dll" : "the game's own d3d12.dll (left alone)"
            print("  \(exe.lastPathComponent): \(state), \(size) bytes recorded")
        }
    case "on", "off":
        gs.pipelineCache = args[2] == "on" ? nil : false; s.games[g.id] = gs; try b.save(s)
        PsoCache.prepare(g, on: args[2] == "on" && g.profile.dx12, bottle: b, engine: engine, settings: s)
        print("pipeline cache \(args[2]) for \(g.name)")
    case "warm":
        for line in PsoCache.warm(g, bottle: b, engine: engine, settings: s) { print(line) }
    default: fail(usage)
    }

case "kill":
    try engine.kill(bottle(args.first))

default:
    fail(usage)
}
