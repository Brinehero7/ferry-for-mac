import Foundation

/// Reads a Wine log and says what went wrong in plain words, with a fix where one exists.
public enum Diagnose {
    /// `engine`: Ferry's own engine is broken; no layer or runtime will help, so the route stops.
    public enum Fix: Equatable, Codable, Sendable { case winetricks([String]), nextLayer, none, engine }

    public struct Issue: Equatable, Codable, Identifiable, Sendable {
        public var id: String { title }
        public var title: String
        public var detail: String
        public var fix: Fix
        public var isCrash: Bool
    }

    /// Missing Windows runtime DLL → winetricks verb that installs it.
    static let dllFixes: [(prefix: String, verb: String, what: String)] = [
        ("msvcp140", "vcrun2022", "Visual C++ 2015–2022 runtime"), ("vcruntime140", "vcrun2022", "Visual C++ 2015–2022 runtime"),
        ("vcomp140", "vcrun2022", "Visual C++ 2015–2022 runtime"), ("concrt140", "vcrun2022", "Visual C++ 2015–2022 runtime"),
        ("msvcp120", "vcrun2013", "Visual C++ 2013 runtime"), ("msvcr120", "vcrun2013", "Visual C++ 2013 runtime"),
        ("msvcp110", "vcrun2012", "Visual C++ 2012 runtime"), ("msvcr110", "vcrun2012", "Visual C++ 2012 runtime"),
        ("msvcp100", "vcrun2010", "Visual C++ 2010 runtime"), ("msvcr100", "vcrun2010", "Visual C++ 2010 runtime"),
        ("msvcp90", "vcrun2008", "Visual C++ 2008 runtime"), ("msvcr90", "vcrun2008", "Visual C++ 2008 runtime"),
        ("msvcp80", "vcrun2005", "Visual C++ 2005 runtime"), ("msvcr80", "vcrun2005", "Visual C++ 2005 runtime"),
        ("d3dx9_", "d3dx9", "DirectX 9 extensions"), ("d3dx10", "d3dx10", "DirectX 10 extensions"),
        ("d3dx11_", "d3dx11_43", "DirectX 11 extensions"), ("d3dcompiler_43", "d3dcompiler_43", "Direct3D shader compiler 43"),
        ("d3dcompiler_47", "d3dcompiler_47", "Direct3D shader compiler 47"), ("xaudio2_", "xact", "XAudio2"),
        ("x3daudio", "xact", "X3DAudio"), ("xactengine", "xact", "XACT audio"), ("physxloader", "physx", "NVIDIA PhysX"),
        ("physxcore", "physx", "NVIDIA PhysX"), ("mfc140", "mfc140", "MFC 14"), ("mfc42", "mfc42", "MFC 4.2"),
        ("vb6", "vb6run", "Visual Basic 6 runtime"), ("msvbvm60", "vb6run", "Visual Basic 6 runtime"),
        ("atl100", "vcrun2010", "Visual C++ 2010 ATL"), ("atl110", "vcrun2012", "Visual C++ 2012 ATL"),
    ]

    public static func read(_ log: String) -> [Issue] {
        var out: [Issue] = []
        func add(_ i: Issue) { if !out.contains(where: { $0.title == i.title }) { out.append(i) } }

        // err:module:import_dll Library MSVCP140.dll (which is needed by L"C:\\...\\game.exe") not found
        let missing = try! NSRegularExpression(pattern: #"Library ([^\s]+\.dll) \(which is needed by L"([^"]+)"\) not found"#, options: [.caseInsensitive])
        let ns = log as NSString
        for m in missing.matches(in: log, range: NSRange(location: 0, length: ns.length)) {
            let dll = ns.substring(with: m.range(at: 1)).lowercased()
            // debugstr_w doubles backslashes: L"C:\\Program Files\\…\\game.exe"
            let path = ns.substring(with: m.range(at: 2)).replacingOccurrences(of: "\\\\", with: "\\")
            // Steam's own helpers (steamwebhelper…) aren't the game: don't stop the route for what they lack.
            let lp = path.lowercased()
            if lp.contains("\\steam\\") && !lp.contains("\\steamapps\\") { continue }
            let who = path.split(separator: "\\").last.map(String.init) ?? path
            if let f = dllFixes.first(where: { dll.hasPrefix($0.prefix) }) {
                add(Issue(title: "Missing \(f.what)", detail: "\(who) needs \(dll), which comes with the \(f.what).",
                          fix: .winetricks([f.verb]), isCrash: true))
            } else if lp.hasPrefix("c:\\windows\\") {   // a Wine or layer DLL lacks its dependency: the layer is broken, not the game
                add(Issue(title: "This graphics layer couldn't load \(dll)", detail: "Wine's \(who) needs \(dll), which this layer didn't provide. Trying the next layer.",
                          fix: .nextLayer, isCrash: true))
            } else {
                add(Issue(title: "Missing \(dll)", detail: "\(who) needs \(dll). Ferry has no automatic installer for it.", fix: .none, isCrash: true))
            }
        }
        let lower = log.lowercased()
        // Wine abort()s when one debug message overflows its buffer (ntdll/unix/debug.c); the process then dies in
        // "Exception frame is not in stack limits". Every layer hits it the same way.
        if lower.contains("debugstr buffer overflow") || lower.contains("failed to load libvulkan") {
            add(Issue(title: "Ferry's engine failed to start Vulkan",
                      detail: "This is a fault in Ferry's engine, not the game, and no graphics layer avoids it. Rebuild the engine (scripts/build-wine.sh).",
                      fix: .engine, isCrash: true))
        }
        if lower.contains("unhandled page fault") || lower.contains("unhandled exception") || lower.contains("wine: unhandled") {
            add(Issue(title: "The game crashed", detail: "Wine caught an unhandled crash. A different graphics layer often fixes this.", fix: .nextLayer, isCrash: true))
        }
        if lower.contains("vk_error_initialization_failed") || lower.contains("vk_error_incompatible_driver") || lower.contains("failed to create vulkan instance") {
            add(Issue(title: "Vulkan (MoltenVK) failed to start", detail: "The Vulkan path couldn't start on this Mac.", fix: .nextLayer, isCrash: true))
        }
        if lower.contains("d3d12createdevice") && (lower.contains("failed") || lower.contains("e_fail") || lower.contains("e_notimpl")) {
            add(Issue(title: "DirectX 12 isn't available on this layer", detail: "Ferry will retry in DirectX 11 mode where the game supports it.", fix: .nextLayer, isCrash: true))
        }
        if lower.contains("easyanticheat") && (lower.contains("error") || lower.contains("failed")) || lower.contains("bedaisy") {
            add(Issue(title: "Anti-cheat refused to start", detail: "This anti-cheat has no Mac/Wine support. Online play won't work; offline modes sometimes do.", fix: .none, isCrash: true))
        }
        if lower.contains("wine mono is not installed") {   // dlls/mscoree/metahost.c
            add(Issue(title: ".NET (Wine Mono) is missing", detail: "The engine's Mono folder wasn't found.", fix: .none, isCrash: true))
        }
        return out
    }
}
