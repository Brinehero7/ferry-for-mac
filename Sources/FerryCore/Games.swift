import Foundation

public enum GameEngine: String, Codable, Sendable { case unreal, unity, source, other }

/// Which graphics APIs a game's binaries ask for.
public struct DXProfile: Codable, Equatable, Sendable {
    public var dx12 = false, dx11 = false, dx9 = false, dx8 = false, gl = false, vulkan = false
    public var summary: String {
        let parts = [dx12 ? "DX12" : nil, dx11 ? "DX11" : nil, dx9 ? "DX9" : nil, dx8 ? "DX8" : nil,
                     gl ? "OpenGL" : nil, vulkan ? "Vulkan" : nil].compactMap { $0 }
        return parts.isEmpty ? "unknown" : parts.joined(separator: " + ")
    }
    mutating func add(_ imports: Set<String>) {
        for n in imports {
            if n.hasPrefix("d3d12") { dx12 = true }
            else if n == "d3d11.dll" || n == "dxgi.dll" || n.hasPrefix("d3d10") { dx11 = true }
            else if n == "d3d9.dll" { dx9 = true }
            else if n == "d3d8.dll" { dx8 = true }
            else if n == "opengl32.dll" { gl = true }
            else if n == "vulkan-1.dll" { vulkan = true }
        }
    }
}

public struct Game: Identifiable, Codable, Equatable, Sendable {
    public var id: String { bottle + "/" + (steamAppID.map(String.init) ?? exe.path) }
    public var name: String
    public var bottle: String
    public var steamAppID: Int?
    public var folder: URL
    public var exe: URL
    public var engine: GameEngine
    public var profile: DXProfile
    public var antiCheat: [AntiCheat.Finding]
}

public enum GameScanner {
    static let notGames: Set<Int> = [228980, 1070560, 1391110, 1628350, 1493710]   // redistributables, runtimes
    static let skipExe = ["unins", "setup", "redist", "dxsetup", "crashreport", "crashhandler", "easyanticheat",
                          "beservice", "battleye", "prereq", "dotnetfx", "vcredist", "vc_redist", "dxwebsetup", "cleanup"]

    /// Every Steam game installed in a bottle, with its main exe and graphics profile.
    public static func steamGames(in bottle: Bottle) -> [Game] {
        steamLibraries(in: bottle).flatMap { lib -> [Game] in
            let apps = lib.appendingPathComponent("steamapps")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: apps.path)) ?? []
            return files.filter { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }.compactMap { f in
                guard let text = try? String(contentsOf: apps.appendingPathComponent(f), encoding: .utf8),
                      let kv = KeyValues.parse(text)["AppState"]?.dict,
                      let id = kv["appid"]?.string.flatMap(Int.init), !notGames.contains(id),
                      let name = kv["name"]?.string, let dir = kv["installdir"]?.string else { return nil }
                let folder = apps.appendingPathComponent("common").appendingPathComponent(dir)
                guard let exe = mainExecutable(in: folder) else { return nil }
                return describe(name: name, bottle: bottle.name, appID: id, folder: folder, exe: exe)
            }
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static func describe(name: String, bottle: String, appID: Int?, folder: URL, exe: URL) -> Game {
        let engine = detectEngine(folder: folder, exe: exe)
        var profile = DXProfile()
        var scanned = [exe]
        if engine == .unity { scanned.append(exe.deletingLastPathComponent().appendingPathComponent("UnityPlayer.dll")) }
        for f in scanned { if let i = PEImports.read(f) { profile.add(i.imports) } }
        if profile == DXProfile() {   // dynamic loading: look for the DLL names in the binary itself
            for f in scanned { profile.add(stringScan(f)) }
        } else {
            // DirectX 12 is nearly always loaded at run time, even by games that import d3d11 (Teardown 2.2 imports
            // d3d11 and tries D3D12, then OpenGL). Missing it kept vkd3d, the one layer with Wine's dxgi for d3d12, off the route.
            if usesDX12AtRuntime(exe: exe, scanned: scanned) { profile.dx12 = true }
        }
        if engine == .source && profile == DXProfile() { profile.dx9 = true }
        return Game(name: name, bottle: bottle, steamAppID: appID, folder: folder, exe: exe,
                    engine: engine, profile: profile, antiCheat: AntiCheat.scan(folder))
    }

    /// Changes whenever Steam adds, removes or rewrites a game's manifest (a download starting, progressing, ending).
    /// Cheap enough to poll: the app compares it while a bottle runs, because the list used to refresh only once Steam
    /// had quit and a game installed in an open Steam stayed missing ("No games") until then.
    public static func libraryStamp(in bottle: Bottle) -> String {
        steamLibraries(in: bottle).flatMap { lib -> [String] in
            let apps = lib.appendingPathComponent("steamapps")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: apps.path)) ?? []
            return files.filter { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }.map { f in
                let a = try? FileManager.default.attributesOfItem(atPath: apps.appendingPathComponent(f).path)
                let t = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                return "\(apps.path)/\(f)@\(t)#\(a?[.size] as? Int ?? 0)"
            }
        }.sorted().joined(separator: "\n")
    }

    static func steamLibraries(in bottle: Bottle) -> [URL] {
        let c = bottle.url.appendingPathComponent("drive_c")
        var libs = ["Program Files (x86)/Steam", "Program Files/Steam"].map { c.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("steamapps").path) }
        for root in libs {
            let vdf = root.appendingPathComponent("steamapps/libraryfolders.vdf")
            guard let text = try? String(contentsOf: vdf, encoding: .utf8),
                  let folders = KeyValues.parse(text)["libraryfolders"]?.dict else { continue }
            for (_, v) in folders {
                if let p = v.dict?["path"]?.string, let u = bottle.unixPath(forWindows: p),
                   !libs.contains(where: { $0.standardizedFileURL == u.standardizedFileURL }) { libs.append(u) }
            }
        }
        return libs
    }

    public static func mainExecutable(in folder: URL) -> URL? {
        guard let en = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey],
                                                      options: [.skipsHiddenFiles]) else { return nil }
        var exes: [(URL, Int, Int)] = []   // url, depth, size
        let base = folder.pathComponents.count
        for case let u as URL in en {
            let depth = u.pathComponents.count - base
            if depth > 5 { en.skipDescendants(); continue }
            guard u.pathExtension.lowercased() == "exe" else { continue }
            let n = u.lastPathComponent.lowercased()
            if skipExe.contains(where: n.contains) { continue }
            exes.append((u, depth, (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
        }
        // Unreal's real binary, then a top-level exe named like the folder, then the biggest exe.
        if let ue = exes.first(where: { $0.0.lastPathComponent.lowercased().hasSuffix("-shipping.exe") }) { return ue.0 }
        let folderName = folder.lastPathComponent.lowercased().replacingOccurrences(of: " ", with: "")
        if let named = exes.filter({ $0.1 <= 2 }).first(where: {
            $0.0.deletingPathExtension().lastPathComponent.lowercased().replacingOccurrences(of: " ", with: "") == folderName
        }) { return named.0 }
        // A Source game starts from the exe beside bin/: the biggest exe is a tool in bin/ (Garry's Mod came out as
        // elementviewer.exe, which imports no DirectX, so its route was WineD3D → DXMT → DXVK for a DirectX 9 game).
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.appendingPathComponent("bin/engine.dll").path) ||
           fm.fileExists(atPath: folder.appendingPathComponent("bin/win64/engine.dll").path),
           let top = exes.filter({ $0.0.deletingLastPathComponent().resolvingSymlinksInPath() == folder.resolvingSymlinksInPath() }).max(by: { $0.2 < $1.2 }) { return top.0 }
        return exes.max { ($0.2, -$0.1) < ($1.2, -$1.1) }?.0
    }

    static func detectEngine(folder: URL, exe: URL) -> GameEngine {
        let fm = FileManager.default
        let dir = exe.deletingLastPathComponent()
        if exe.lastPathComponent.lowercased().hasSuffix("-shipping.exe") || fm.fileExists(atPath: folder.appendingPathComponent("Engine/Binaries").path) { return .unreal }
        if fm.fileExists(atPath: dir.appendingPathComponent("UnityPlayer.dll").path) ||
           fm.fileExists(atPath: dir.appendingPathComponent(exe.deletingPathExtension().lastPathComponent + "_Data").path) { return .unity }
        if fm.fileExists(atPath: dir.appendingPathComponent("bin/engine.dll").path) ||
           fm.fileExists(atPath: dir.appendingPathComponent("bin/win64/engine.dll").path) { return .source }
        return .other
    }

    /// A game that fetches D3D12CreateDevice itself, names d3d12.dll, or ships Microsoft's Agility SDK
    /// (D3D12\D3D12Core.dll beside the exe). Teardown 2.2 does the first and third: it loads "d3d12" with no ".dll".
    static func usesDX12AtRuntime(exe: URL, scanned: [URL]) -> Bool {
        if FileManager.default.fileExists(atPath: exe.deletingLastPathComponent().appendingPathComponent("D3D12/D3D12Core.dll").path) { return true }
        return scanned.contains { f in
            guard let d = try? Data(contentsOf: f, options: .alwaysMapped) else { return false }
            return d.range(of: Data("D3D12CreateDevice".utf8)) != nil || stringScan(f).contains("d3d12.dll")
        }
    }

    static func stringScan(_ url: URL) -> Set<String> {
        guard let d = try? Data(contentsOf: url, options: .alwaysMapped) else { return [] }
        var found = Set<String>()
        for n in ["d3d12.dll", "d3d11.dll", "d3d9.dll", "d3d8.dll", "opengl32.dll", "vulkan-1.dll"] {
            for variant in [n, n.uppercased(), n.prefix(1).uppercased() + n.dropFirst()] {
                if d.range(of: Data(variant.utf8)) != nil { found.insert(n); break }
            }
        }
        return found
    }
}

/// Valve KeyValues text (appmanifest .acf, libraryfolders.vdf).
public enum KeyValues {
    public indirect enum Value { case string(String), dict([String: Value])
        public var string: String? { if case .string(let s) = self { return s }; return nil }
        public var dict: [String: Value]? { if case .dict(let d) = self { return d }; return nil }
        public subscript(_ k: String) -> Value? { dict?[k] }
    }

    public static func parse(_ text: String) -> [String: Value] {
        var tokens: [String?] = []   // nil = "}" , "{" encoded as "\u{1}{"
        var it = Array(text.unicodeScalars)[...]
        while let c = it.first {
            if c == "\"" {
                it = it.dropFirst(); var s = String.UnicodeScalarView()
                while let ch = it.first, ch != "\"" {
                    if ch == "\\", it.count > 1 { let nx = it[it.index(after: it.startIndex)]; s.append(nx == "n" ? "\n" : nx); it = it.dropFirst(2); continue }
                    s.append(ch); it = it.dropFirst()
                }
                it = it.dropFirst(); tokens.append(String(s))
            } else if c == "{" { tokens.append("\u{1}{"); it = it.dropFirst() }
            else if c == "}" { tokens.append(nil); it = it.dropFirst() }
            else if c == "/", it.dropFirst().first == "/" { while let ch = it.first, ch != "\n" { it = it.dropFirst() } }
            else { it = it.dropFirst() }
        }
        var i = 0
        func block() -> [String: Value] {
            var d: [String: Value] = [:]
            while i < tokens.count {
                guard let key = tokens[i] else { i += 1; return d }
                i += 1
                guard i < tokens.count else { break }
                if tokens[i] == "\u{1}{" { i += 1; d[key] = .dict(block()) }
                else if let v = tokens[i] { d[key] = .string(v); i += 1 }
            }
            return d
        }
        return block()
    }
}
