import XCTest
@testable import FerryCore

final class FerryCoreTests: XCTestCase {
    /// Minimal PE32+ with one section holding an import table that names `dll`.
    func makePE(importing dlls: [String], delay: Bool = false) -> Data {
        var b = [UInt8](repeating: 0, count: 0x400)
        func put16(_ o: Int, _ v: Int) { b[o] = UInt8(v & 0xff); b[o+1] = UInt8(v >> 8 & 0xff) }
        func put32(_ o: Int, _ v: Int) { for i in 0..<4 { b[o+i] = UInt8(v >> (8*i) & 0xff) } }
        b[0] = 0x4D; b[1] = 0x5A; put32(0x3C, 0x40)
        put32(0x40, 0x4550); put16(0x44, 0x8664); put16(0x46, 1); put16(0x54, 240)
        let opt = 0x58; put16(opt, 0x20B); put32(opt + 108, 16)   // NumberOfRvaAndSizes, as in every real PE
        let dir = delay ? 13 : 1, stride = delay ? 32 : 20, nameAt = delay ? 4 : 12
        put32(opt + 112 + dir * 8, 0x1000); put32(opt + 112 + dir * 8 + 4, stride * (dlls.count + 1))
        let sec = opt + 240
        put32(sec + 8, 0x200); put32(sec + 12, 0x1000); put32(sec + 16, 0x200); put32(sec + 20, 0x200)
        var nameRVA = 0x1100
        for (i, d) in dlls.enumerated() {
            put32(0x200 + i * stride + nameAt, nameRVA)
            for (j, c) in d.utf8.enumerated() { b[0x200 + (nameRVA - 0x1000) + j] = c }
            nameRVA += d.utf8.count + 1
        }
        return Data(b)
    }

    func testPEImportsNormalAndDelay() {
        XCTAssertEqual(PEImports.parse(makePE(importing: ["KERNEL32.dll", "d3d11.dll"]))?.imports, ["kernel32.dll", "d3d11.dll"])
        XCTAssertEqual(PEImports.parse(makePE(importing: ["d3d12.dll"], delay: true))?.imports, ["d3d12.dll"])
        XCTAssertEqual(PEImports.parse(makePE(importing: []))?.is64Bit, true)
        XCTAssertNil(PEImports.parse(Data("not a pe file at all, just text....................................................".utf8)))
    }

    func testKeyValues() {
        let acf = """
        "AppState"
        {
        \t"appid"\t\t"703080"
        \t"name"\t\t"Planet Zoo"   // comment
        \t"installdir"\t\t"Planet Zoo"
        \t"UserConfig" { "language" "english" }
        }
        """
        let kv = KeyValues.parse(acf)["AppState"]
        XCTAssertEqual(kv?["appid"]?.string, "703080")
        XCTAssertEqual(kv?["installdir"]?.string, "Planet Zoo")
        XCTAssertEqual(kv?["UserConfig"]?["language"]?.string, "english")
    }

    func game(_ engine: GameEngine, _ p: DXProfile) -> Game {
        Game(name: "T", bottle: "b", steamAppID: 1, folder: URL(fileURLWithPath: "/tmp"), exe: URL(fileURLWithPath: "/tmp/t.exe"),
             engine: engine, profile: p, antiCheat: [])
    }

    func testLayerChains() {
        var dx12 = DXProfile(); dx12.dx12 = true
        let ue = Layers.chain(for: game(.unreal, dx12)).map(\.label)
        XCTAssertEqual(ue, ["Mullion", "DXMT -dx11", "DXVK -dx11", "vkd3d", "WineD3D -dx11"], "UE DX12: Mullion first, then DX11 mode")
        var dx11 = DXProfile(); dx11.dx11 = true
        XCTAssertEqual(Layers.chain(for: game(.other, dx11)).map(\.layer), [.dxmt, .mullion, .dxvk, .wined3d])
        var dx9 = DXProfile(); dx9.dx9 = true
        XCTAssertEqual(Layers.chain(for: game(.source, dx9)).map(\.layer), [.wined3d, .wined3dVulkan])
        // A DX12-only game with no DX11 flag: Mullion, then vkd3d, and nothing that needs DX11.
        XCTAssertEqual(Layers.chain(for: game(.other, dx12)).map(\.layer), [.mullion, .vkd3d])
        // no duplicates in any chain
        for c in [ue, Layers.chain(for: game(.unity, dx12)).map(\.label)] { XCTAssertEqual(c.count, Set(c).count) }
    }

    /// Mullion's engine copy is built by build-wine.sh; its environment names its own config file and keeps d3d12 out of
    /// the override list (the pipeline cache's per-exe entry must outrank the registry's built-in d3d12).
    func testMullionLayerEnvironmentAndEngine() throws {
        let d = tempDir("mullion"), b = Bottle(name: "b", url: d), e = Engine(root: d.appendingPathComponent("engine"))
        let env = try Layers.environment(.mullion, engine: e, bottle: b, settings: BottleSettings())
        XCTAssertEqual(env["WINEDLLOVERRIDES"], "dxgi,d3d11,d3d10core,winemetal,d3d12core=b")
        XCTAssertFalse(env["WINEDLLOVERRIDES"]!.split(separator: ",").contains("d3d12"))
        let conf = try String(contentsOfFile: env["MULLION_CONFIG_FILE"]!, encoding: .utf8)
        XCTAssertTrue(conf.contains("dxgi.customVendorId = 1002"), conf)
        XCTAssertEqual(Layers.steamClientArgs(.mullion), [])
        XCTAssertThrowsError(try Layers.engine(for: .mullion, base: e), "no variants/mullion in a bare folder")
        for dir in ["variants/mullion/bin"] { try FileManager.default.createDirectory(at: e.root.appendingPathComponent(dir), withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: e.root.appendingPathComponent("variants/mullion/bin/wine").path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(try Layers.engine(for: .mullion, base: e).root.lastPathComponent, "mullion")
    }

    /// Settings saved by Ferry with D3DMetal chosen still load, as Mullion; an unknown layer fails loudly.
    func testOldD3DMetalChoiceDecodesAsMullion() throws {
        let dec = JSONDecoder()
        XCTAssertEqual(try dec.decode([GraphicsLayer].self, from: Data(#"["d3dmetal","dxmt"]"#.utf8)), [.mullion, .dxmt])
        XCTAssertThrowsError(try dec.decode(GraphicsLayer.self, from: Data(#""nope""#.utf8)))
        XCTAssertEqual(String(data: try JSONEncoder().encode(GraphicsLayer.mullion), encoding: .utf8), #""mullion""#)
    }

    func testDiagnose() {
        let log = """
        0024:err:module:import_dll Library MSVCP140.dll (which is needed by L"C:\\\\Games\\\\X\\\\x.exe") not found
        0024:err:module:import_dll Library foo_custom.dll (which is needed by L"C:\\\\Games\\\\X\\\\x.exe") not found
        wine: Unhandled page fault on read access to 0000000000000000 at address 0000000140001000
        """
        let issues = Diagnose.read(log)
        XCTAssertEqual(issues.first?.fix, .winetricks(["vcrun2022"]))
        XCTAssertTrue(issues.contains { $0.title == "Missing foo_custom.dll" && $0.fix == .none })
        XCTAssertTrue(issues.contains { $0.fix == .nextLayer })
        XCTAssertTrue(Diagnose.read("all fine\n").isEmpty)
    }

    func testAntiCheatIgnoresAssets() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d.appendingPathComponent("EasyAntiCheat"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: d.appendingPathComponent("sound"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: d.appendingPathComponent("sound/ricochet.wav").path, contents: nil)
        XCTAssertTrue(AntiCheat.scan(d).isEmpty)
        FileManager.default.createFile(atPath: d.appendingPathComponent("EasyAntiCheat/EasyAntiCheat_EOS_Setup.exe").path, contents: nil)
        FileManager.default.createFile(atPath: d.appendingPathComponent("BEDaisy.sys").path, contents: nil)
        let f = AntiCheat.scan(d)
        XCTAssertEqual(f.map(\.name), ["BattlEye", "Easy Anti-Cheat"])
        XCTAssertEqual(f.first?.severity, .blocks)
        try FileManager.default.removeItem(at: d)
    }

    func testWindowsPathMapping() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d.appendingPathComponent("drive_c/Games"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: d.appendingPathComponent("dosdevices"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: d.appendingPathComponent("dosdevices/c:").path, withDestinationPath: "../drive_c")
        let b = Bottle(name: "t", url: d)
        XCTAssertEqual(b.unixPath(forWindows: "C:\\\\Games\\\\X")?.path, d.appendingPathComponent("drive_c/Games/X").resolvingSymlinksInPath().path)
        XCTAssertEqual(b.windowsPath(for: d.appendingPathComponent("drive_c/Games")), "C:\\Games")
        try FileManager.default.removeItem(at: d)
    }

    func testGameProcessDetection() {
        let folders = ["c:\\program files (x86)\\steam\\steamapps\\common\\garrysmod\\", "/b/drive_c/program files (x86)/steam/steamapps/common/garrysmod/"]
        // Steam started hl2.exe although Ferry picked gmod.exe: the folder match catches it.
        XCTAssertTrue(Launcher.gameAlive(psOutput: "C:\\Program Files (x86)\\Steam\\steamapps\\common\\GarrysMod\\hl2.exe -steam -game garrysmod\n", exe: "gmod.exe", folders: folders))
        // A crash reporter left in the game folder is not the game.
        XCTAssertFalse(Launcher.gameAlive(psOutput: "C:\\Program Files (x86)\\Steam\\steamapps\\common\\GarrysMod\\bin\\CrashReportClient.exe\n", exe: "gmod.exe", folders: folders))
        // Our own launch line, Steam itself, and a longer exe name ending the same way don't count.
        XCTAssertFalse(Launcher.gameAlive(psOutput: "C:\\Program Files (x86)\\Steam\\steam.exe -applaunch 4000\nC:\\Program Files (x86)\\Steam\\steam.exe -silent\n/x/mygmod.exe\n", exe: "gmod.exe", folders: folders))
        XCTAssertTrue(Launcher.gameAlive(psOutput: "\"Z:\\Games\\gmod.exe\" -windowed\n", exe: "gmod.exe", folders: []))
    }

    func testDiagnoseReadsWineMessages() {
        let log = #"""
        0124:err:module:import_dll Library MSVCP140.dll (which is needed by L"C:\\Program Files (x86)\\Steam\\steamapps\\common\\Game\\Game.exe") not found
        0130:err:module:import_dll Library d3dcompiler_47.dll (which is needed by L"C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win7x64\\steamwebhelper.exe") not found
        0140:err:mscoree:CLRRuntimeInfo_GetRuntimeHost Wine Mono is not installed
        """#
        let i = Diagnose.read(log)
        XCTAssertEqual(i.first?.fix, .winetricks(["vcrun2022"]))
        XCTAssertEqual(i.first?.detail.hasPrefix("Game.exe needs msvcp140.dll"), true, i.first?.detail ?? "")
        XCTAssertFalse(i.contains { $0.detail.contains("steamwebhelper") }, "Steam's helpers must not stop the route")
        XCTAssertTrue(i.contains { $0.title.contains("Mono") })
    }

    func testBottleUserAndProgramArgs() throws {
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("ferry-user-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: d) }
        for u in ["Public", "crossover"] { try fm.createDirectory(at: d.appendingPathComponent("drive_c/users/\(u)"), withIntermediateDirectories: true) }
        let b = Bottle(name: "t", url: d)
        XCTAssertEqual(b.windowsUser, "crossover")
        XCTAssertEqual(b.programArgs(URL(fileURLWithPath: "/Users/x/Setup.msi")), ["msiexec", "/i", "Z:\\Users\\x\\Setup.msi"])
        XCTAssertEqual(b.programArgs(URL(fileURLWithPath: "/Users/x/Setup.exe")), ["/Users/x/Setup.exe"])
        XCTAssertEqual(Engine(root: d).environment(for: b, settings: BottleSettings())["USER"], "crossover")
    }

    func tempDir(_ tag: String) -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-\(tag)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }
    func write(_ s: String, _ u: URL) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try s.write(to: u, atomically: true, encoding: .utf8)
    }

    /// Installers, Open Steam and Run Program… started on the bare engine (wined3d, D3D11 feature level 9_3): a freshly
    /// installed Steam opened black. They must get the program layer's engine copy, overrides and placeholders.
    func testProgramsOutsidePlayStartOnAGraphicsLayer() throws {
        let root = tempDir("prog-eng"), d = tempDir("prog-bottle"), b = Bottle(name: "b", url: d)
        let v = root.appendingPathComponent("variants/dxmt")
        try write("#!/bin/sh\n", v.appendingPathComponent("bin/wine"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: v.appendingPathComponent("bin/wine").path)
        try write("metal", v.appendingPathComponent("lib/wine/x86_64-windows/winemetal.dll"))
        for f in ["system32", "syswow64"] {   // a 64-bit bottle has both
            try FileManager.default.createDirectory(at: d.appendingPathComponent("drive_c/windows/\(f)"), withIntermediateDirectories: true)
        }
        let got = Layers.programSetup(b, engine: Engine(root: root), settings: BottleSettings())
        XCTAssertEqual(got.engine.root.path, v.path)
        XCTAssertEqual(got.extra["WINEDLLOVERRIDES"], try Layers.environment(.dxmt, engine: Engine(root: root), bottle: b, settings: BottleSettings())["WINEDLLOVERRIDES"])
        XCTAssertTrue(got.extra["WINEDLLOVERRIDES"]?.contains("d3d11") == true)
        XCTAssertEqual(try String(contentsOf: d.appendingPathComponent("drive_c/windows/system32/winemetal.dll"), encoding: .utf8), "metal")
        // An engine without the layer still starts the program, on the bare engine.
        let bare = tempDir("prog-bare"), fallback = Layers.programSetup(b, engine: Engine(root: bare), settings: BottleSettings())
        XCTAssertEqual(fallback.engine.root.path, bare.path)
        XCTAssertTrue(fallback.extra.isEmpty)
    }

    /// The app polls this while Steam is open; before it, a game installed in an open Steam stayed out of the list.
    func testLibraryStampFollowsSteamsManifests() throws {
        let d = tempDir("stamp"), b = Bottle(name: "b", url: d)
        let apps = d.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps")
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        let empty = GameScanner.libraryStamp(in: b)
        try write("downloading", apps.appendingPathComponent("appmanifest_10.acf"))
        let added = GameScanner.libraryStamp(in: b)
        XCTAssertNotEqual(empty, added)
        XCTAssertEqual(added, GameScanner.libraryStamp(in: b))                 // steady while nothing changes
        try write("fully installed", apps.appendingPathComponent("appmanifest_10.acf"))
        XCTAssertNotEqual(added, GameScanner.libraryStamp(in: b))              // rewritten when the download ends
        try write("x", apps.appendingPathComponent("libraryfolders.vdf"))       // not a game: no rescan
        let withOther = GameScanner.libraryStamp(in: b)
        try FileManager.default.removeItem(at: apps.appendingPathComponent("appmanifest_10.acf"))
        XCTAssertNotEqual(withOther, GameScanner.libraryStamp(in: b))
    }

    /// Steam's web view crashes on Wine's own d3d11 ("steamwebhelper.exe has encountered a serious problem"), so on the
    /// layers that run the plain engine Steam must start without GPU compositing; the layers it draws on stay as they are.
    func testSteamClientSkipsTheGPUOnWinesOwnD3D11() {
        for l in [GraphicsLayer.wined3d, .wined3dVulkan, .vkd3d] { XCTAssertEqual(Layers.steamClientArgs(l), ["-cef-disable-gpu"], "\(l)") }
        for l in [GraphicsLayer.dxmt, .dxvk, .mullion] { XCTAssertEqual(Layers.steamClientArgs(l), [], "\(l)") }
        // Only the layers that keep Wine's d3d11 need it: every other one replaces d3d11 in its own engine copy.
        XCTAssertNotEqual(Launcher.sessionKey(Attempt(layer: .wined3d, args: []), BottleSettings()).suffix(2), "|3")
    }

    /// Retina on: a game that never declared DPI awareness drew in the top-left quarter of its window. The bottle-wide
    /// flag is Wine's default value of the Layers key; Retina off removes it again.
    func testRetinaMakesEveryProgramDPIAware() throws {
        var s = BottleSettings(); s.retina = true
        let on = Layers.awarenessText(s)
        XCTAssertTrue(on.contains("[HKEY_CURRENT_USER\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AppCompatFlags\\Layers]\r\n@=\"~ HIGHDPIAWARE\""))
        s.retina = false
        XCTAssertTrue(Layers.awarenessText(s).contains("]\r\n@=-"))
        // Retina on: a game's switch to a smaller mode is faked instead of dropping the Mac display to 1x.
        XCTAssertTrue(on.contains("[HKEY_CURRENT_USER\\Software\\Wine\\X11 Driver]\r\n\"EmulateModeset\"=\"y\""))
        XCTAssertTrue(Layers.awarenessText(s).contains("\"EmulateModeset\"=-"))
        // A bottle that never had the flag isn't touched with Retina off (no engine here: an import would throw).
        let d = tempDir("aware"), b = Bottle(name: "b", url: d), e = Engine(root: d.appendingPathComponent("no-engine"))
        XCTAssertNoThrow(try Layers.ensureAwareness(b, engine: e, settings: s))
        s.retina = true
        XCTAssertThrowsError(try Layers.ensureAwareness(b, engine: e, settings: s))   // it does try to import with Retina on
    }

    func testPlaceholdersForLayerDLLs() throws {
        let eng = tempDir("eng"), wow = tempDir("wow"), x32 = tempDir("x32")
        for f in ["x86_64-windows/winemetal.dll", "x86_64-windows/nvngx.dll", "x86_64-windows/dxgi.dll", "i386-windows/winemetal.dll"] {
            try write(f, eng.appendingPathComponent("lib/wine/\(f)"))
        }
        try write("native dxgi", wow.appendingPathComponent("drive_c/windows/system32/dxgi.dll"))
        try FileManager.default.createDirectory(at: wow.appendingPathComponent("drive_c/windows/syswow64"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: x32.appendingPathComponent("drive_c/windows/system32"), withIntermediateDirectories: true)
        let ov = "dxgi,d3d11,winemetal=b;foo=n"
        try Layers.installPlaceholders(overrides: ov, from: Engine(root: eng), into: Bottle(name: "w", url: wow))
        try Layers.installPlaceholders(overrides: ov, from: Engine(root: eng), into: Bottle(name: "x", url: x32))
        let read = { (u: URL, p: String) in try? String(contentsOf: u.appendingPathComponent("drive_c/windows/\(p)"), encoding: .utf8) }
        XCTAssertEqual(read(wow, "system32/winemetal.dll"), "x86_64-windows/winemetal.dll")
        XCTAssertEqual(read(wow, "syswow64/winemetal.dll"), "i386-windows/winemetal.dll")
        XCTAssertEqual(read(wow, "system32/dxgi.dll"), "native dxgi")   // an existing file is never replaced
        XCTAssertNil(read(wow, "system32/nvngx.dll"))                   // not overridden to built-in: not placed
        XCTAssertEqual(read(x32, "system32/winemetal.dll"), "i386-windows/winemetal.dll")   // 32-bit-only bottle
    }

    func testWineD3DUsesOpenGL() throws {
        let d = tempDir("env"), b = Bottle(name: "b", url: d), e = Engine(root: d)
        XCTAssertEqual(try Layers.environment(.wined3d, engine: e, bottle: b, settings: BottleSettings())["WINE_D3D_CONFIG"], "renderer=gl")
        XCTAssertEqual(try Layers.environment(.wined3dVulkan, engine: e, bottle: b, settings: BottleSettings())["WINE_D3D_CONFIG"], "renderer=vulkan")
    }


    func testReportedVideoMemoryFollowsThisMac() throws {
        func reported(_ mb: Int) throws -> String {
            Layers.defaultsText(BottleSettings(), caps: GPUCaps(hardwareRayTracing: false, workingSetMB: mb))
        }
        XCTAssertTrue(try reported(5461).contains("\"VideoMemorySize\"=\"5461\""))     // 8 GB Mac: never overstated
        XCTAssertTrue(try reported(52000).contains("\"VideoMemorySize\"=\"32768\""))    // 64 GB Mac: capped
    }

    func testEveryLaunchAsksRosettaForAVX() {
        let d = tempDir("avx")
        XCTAssertEqual(Engine(root: d).environment(for: Bottle(name: "b", url: d), settings: BottleSettings())["ROSETTA_ADVERTISE_AVX"], "1")
    }

    func testDefaultsReg() throws {
        let b = Bottle(name: "b", url: tempDir("reg"))
        var s = BottleSettings()
        let on = Layers.defaultsText(s)
        XCTAssertTrue(on.hasPrefix("REGEDIT4\r\n"))
        XCTAssertTrue(on.contains("\"VideoPciVendorID\"=dword:00001002\r\n\"VideoPciDeviceID\"=dword:000073bf"))
        s.gpuSpoof = false; s.retina = true
        let off = Layers.defaultsText(s)
        XCTAssertTrue(off.contains("\"VideoPciVendorID\"=-") && off.contains("\"RetinaMode\"=\"y\""))
    }

    func testDPIFollowsRetina() throws {
        let b = Bottle(name: "b", url: tempDir("dpi"))
        var s = BottleSettings()
        let off = Layers.defaultsText(s)
        XCTAssertTrue(off.contains("\"RetinaMode\"=\"n\""))
        XCTAssertTrue(off.contains("[HKEY_CURRENT_USER\\Control Panel\\Desktop]\r\n\"LogPixels\"=dword:00000060"))
        XCTAssertTrue(off.contains("[HKEY_CURRENT_USER\\Software\\Wine\\Fonts]\r\n\"LogPixels\"=dword:00000060"))
        s.retina = true
        let on = Layers.defaultsText(s)
        XCTAssertTrue(on.contains("\"RetinaMode\"=\"y\""))
        XCTAssertEqual(on.components(separatedBy: "\"LogPixels\"=dword:000000c0").count, 3)   // both keys
        XCTAssertFalse(on.contains("dword:00000060"))
    }

    func testImportKeepsCrossOversRetinaMode() throws {
        let d = tempDir("coreg"), u = d.appendingPathComponent("user.reg")
        let head = "WINE REGISTRY Version 2\n\n[Control Panel\\\\Desktop] 1795005085\n\"LogPixels\"=dword:000000c0\n\n"
        try write(head + "[Software\\\\Wine\\\\Mac Driver] 1795005164\n#time=1dc\n\"RetinaMode\"=\"y\"\n\n[Software\\\\Wine\\\\X] 1\n\"RetinaMode\"=\"n\"\n", u)
        XCTAssertTrue(BottleStore.retinaMode(inUserReg: u))
        try write(head + "[Software\\\\Wine\\\\Mac Driver] 1\n\"RetinaMode\"=\"n\"\n", u)
        XCTAssertFalse(BottleStore.retinaMode(inUserReg: u))
        try write(head + "[Software\\\\Wine\\\\Other] 1\n\"RetinaMode\"=\"y\"\n", u)   // not the Mac driver's key
        XCTAssertFalse(BottleStore.retinaMode(inUserReg: u))
        XCTAssertFalse(BottleStore.retinaMode(inUserReg: d.appendingPathComponent("missing.reg")))
    }

    func testForwardCompatibleGLIsAlwaysOn() {
        let d = tempDir("gl")
        XCTAssertEqual(Engine(root: d).environment(for: Bottle(name: "b", url: d), settings: BottleSettings())["CX_FWD_COMPAT_GL_CTX"], "1")
    }

    func testDisplaySettingsRestartTheSession() {
        let a = Attempt(layer: .dxmt, args: [])
        var s = BottleSettings(); let base = Launcher.sessionKey(a, s)
        s.retina = true; XCTAssertNotEqual(Launcher.sessionKey(a, s), base)
        s = BottleSettings(); s.gpuSpoof = false; XCTAssertNotEqual(Launcher.sessionKey(a, s), base)
        XCTAssertEqual(Launcher.sessionKey(a, BottleSettings()), base)
    }

    func testRuntimeLoadedDX12IsFoundBesideImports() throws {
        let d = tempDir("dyn12"), exe = d.appendingPathComponent("game.exe")
        var pe = makePE(importing: ["d3d11.dll"]); pe.append(Data("\0d3d12.dll\0".utf8))
        try pe.write(to: exe)
        let g = GameScanner.describe(name: "T", bottle: "b", appID: nil, folder: d, exe: exe)
        XCTAssertTrue(g.profile.dx11 && g.profile.dx12)
        XCTAssertTrue(Layers.chain(for: g).contains { $0.layer == .vkd3d })
        try makePE(importing: ["d3d11.dll"]).write(to: exe)   // no d3d12 anywhere: DX11 route unchanged
        let g11 = GameScanner.describe(name: "T", bottle: "b", appID: nil, folder: d, exe: exe)
        XCTAssertFalse(g11.profile.dx12)
        XCTAssertFalse(Layers.chain(for: g11).contains { $0.layer == .vkd3d })
        var tdPE = makePE(importing: ["d3d11.dll"]); tdPE.append(Data("\0d3d12\0D3D12CreateDevice\0".utf8))   // Teardown's shape
        try tdPE.write(to: exe)
        XCTAssertTrue(GameScanner.describe(name: "T", bottle: "b", appID: nil, folder: d, exe: exe).profile.dx12)
        try makePE(importing: ["d3d11.dll"]).write(to: exe)
        try write("", d.appendingPathComponent("D3D12/D3D12Core.dll"))   // Agility SDK beside the exe
        XCTAssertTrue(GameScanner.describe(name: "T", bottle: "b", appID: nil, folder: d, exe: exe).profile.dx12)
    }

    func testRetinaMarksOnlyTheGameDPIAware() {
        let on = Layers.gameDPIText(exe: "Teardown.exe", aware: true)!
        XCTAssertTrue(on.contains("[HKEY_CURRENT_USER\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AppCompatFlags\\Layers]\r\n\"teardown.exe\"=\"~ HIGHDPIAWARE\""))
        XCTAssertTrue(Layers.gameDPIText(exe: "Teardown.exe", aware: false)!.contains("\"teardown.exe\"=-"))
        for bad in ["", "a\"b.exe", "a\\b.exe", "spiel\u{e9}.exe", "x\ny.exe"] { XCTAssertNil(Layers.gameDPIText(exe: bad, aware: true), bad) }
    }

    func testRegistryImportsOnlyWhenStale() throws {
        let d = tempDir("regcache"), b = Bottle(name: "b", url: d), e = Engine(root: d.appendingPathComponent("no-engine"))
        let s = BottleSettings()
        // Never marked and Retina off: nothing to undo, so no Wine start (this engine can't start one and would throw).
        XCTAssertNoThrow(try Layers.ensureGameDPI(exe: "game.exe", aware: false, bottle: b, engine: e, settings: s))
        // Already applied: no import.
        try FileManager.default.createDirectory(at: b.ferryDir, withIntermediateDirectories: true)
        try Layers.defaultsText(s).data(using: .ascii)!.write(to: Layers.appliedDefaults(b))
        XCTAssertNoThrow(try Layers.ensureBottleDefaults(b, engine: e, settings: s))
        // Stale (Retina changed): it must try to import, which this engine can't do.
        var r = s; r.retina = true
        XCTAssertThrowsError(try Layers.ensureBottleDefaults(b, engine: e, settings: r))
        XCTAssertEqual(try Data(contentsOf: Layers.appliedDefaults(b)), Layers.defaultsText(s).data(using: .ascii))   // a failed import isn't recorded
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: b.ferryDir.path).filter { $0.hasPrefix(".") }, [])   // no pending files left
    }

    func testDX12FailurePointsAtMullion() throws {
        let d = tempDir("dx12msg"), exe = d.appendingPathComponent("game.exe")
        var pe = makePE(importing: ["d3d11.dll"]); pe.append(Data("\0D3D12CreateDevice\0".utf8)); try pe.write(to: exe)
        let g = GameScanner.describe(name: "Teardown", bottle: "b", appID: nil, folder: d, exe: exe)
        XCTAssertTrue(Launcher.allLayersFailed(g).contains("Mullion"))
        XCTAssertFalse(Launcher.allLayersFailed(g).contains("D3DMetal"))
        try makePE(importing: ["d3d11.dll"]).write(to: exe)
        XCTAssertFalse(Launcher.allLayersFailed(GameScanner.describe(name: "X", bottle: "b", appID: nil, folder: d, exe: exe)).contains("Mullion"))
    }

    func testStagingIsHiddenAndCleared() throws {
        let root = tempDir("store"), store = BottleStore(root: root)
        try write("", root.appendingPathComponent("Real/system.reg"))
        try write("", root.appendingPathComponent(".creating-Half/system.reg"))
        XCTAssertEqual(store.list().map(\.name), ["Real"])
        let u = try store.staging("creating", "Half")
        XCTAssertFalse(FileManager.default.fileExists(atPath: u.path))   // a crashed run's leftover is cleared
    }

    func testDiagnoseEngineAndLayerFaults() {
        XCTAssertEqual(Diagnose.read("wine_dbg_output: debugstr buffer overflow (contents: 'x')\n").first?.fix, .engine)
        let layer = #"0024:err:module:import_dll Library winemetal.dll (which is needed by L"C:\\windows\\system32\\DXGI.DLL") not found"#
        XCTAssertEqual(Diagnose.read(layer).first?.fix, .nextLayer)
        let runtime = #"0024:err:module:import_dll Library VCRUNTIME140.dll (which is needed by L"C:\\windows\\system32\\msvcp140.dll") not found"#
        XCTAssertEqual(Diagnose.read(runtime).first?.fix, .winetricks(["vcrun2022"]))
    }

    func testRunDoesNotWaitForInheritedOutput() throws {
        // A child that outlives its parent keeps the output open (Wine's server, Steam): reading to EOF used to hang.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", "sleep 5 & echo hi"]
        let t0 = Date()
        let r = try runToCompletion(p, timeout: 30) {}
        XCTAssertLessThan(Date().timeIntervalSince(t0), 3)
        XCTAssertEqual(r.output.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
        let q = Process()
        q.executableURL = URL(fileURLWithPath: "/bin/sleep"); q.arguments = ["30"]
        let t1 = Date()
        let s = try runToCompletion(q, timeout: 1) { q.terminate() }
        XCTAssertTrue(s.timedOut); XCTAssertEqual(s.status, -1)
        XCTAssertLessThan(Date().timeIntervalSince(t1), 5)
    }

    /// Laid out as KERN_PROCARGS2 returns it; the strings are what a stuck setup really had (2026-11-08).
    func argumentArea(exec: String = "/x/engine/lib/wine/x86_64-unix/wine", _ strings: [String]) -> ArraySlice<UInt8> {
        ArraySlice([7, 0, 0, 0] + Array(exec.utf8) + [0, 0, 0] + strings.flatMap { Array($0.utf8) + [0] })
    }
    let setupArgs = [#"C:\windows\system32\rundll32.exe"#, "setupapi,InstallHinfSection", "PreInstall", "128", #"\\?\Z:\engine\share\wine\wine.inf"#]

    func wineProcess(_ args: [String], prefix: String, cpu: TimeInterval, pid: pid_t = 1) -> WineProcess {
        WineProcess(pid: pid, argumentArea: argumentArea(args + ["WINEPREFIX=\(prefix)"]), cpu: cpu)!
    }

    func testWineProcessReadsTheKernelsArgumentArea() {
        let p = WineProcess(pid: 9, argumentArea: argumentArea(setupArgs + ["PATH=/bin", "WINEPREFIX=/b/Steam 5", "HOME=/h"]), cpu: 2)
        XCTAssertEqual(p?.prefix, "/b/Steam 5"); XCTAssertEqual(p?.pid, 9); XCTAssertEqual(p?.isSetupStep, true)
        // A program's arguments can't pretend to be its environment.
        XCTAssertEqual(WineProcess(pid: 9, argumentArea: argumentArea(["a.exe", "WINEPREFIX=/fake", "WINEPREFIX=/real"]), cpu: 0)?.prefix, "/real")
        XCTAssertNil(WineProcess(pid: 9, argumentArea: argumentArea(exec: "/bin/zsh", ["WINEPREFIX=/b/Steam"]), cpu: 0), "a shell that merely has the variable")
        XCTAssertNil(WineProcess(pid: 9, argumentArea: argumentArea(exec: "/x/bin/wineserver", ["WINEPREFIX=/b/Steam"]), cpu: 0), "the server must flush the registry")
        XCTAssertNil(WineProcess(pid: 9, argumentArea: argumentArea(setupArgs), cpu: 0), "no bottle")
        for junk: [UInt8] in [[], [1, 2], [7, 0, 0, 0], [7, 0, 0, 0, 65]] { XCTAssertNil(WineProcess(pid: 9, argumentArea: junk[...], cpu: 0)) }
    }

    func testOnlySpinningSetupStepsInOurBottlesCountAsStuck() {
        let root = "/f/Bottles", over = WineProcesses.setupCPULimit + 1
        let stuck = [wineProcess(setupArgs, prefix: "/f/Bottles/Steam", cpu: over),
                     wineProcess(setupArgs, prefix: "/f/Bottles/.creating-New", cpu: over)]
        let safe = [wineProcess(setupArgs, prefix: "/f/Bottles/Healthy", cpu: 30),
                    wineProcess(setupArgs, prefix: "/f/Bottles-old/Steam", cpu: over),
                    wineProcess(setupArgs, prefix: "/c/CrossOver/Steam", cpu: over),
                    wineProcess([#"C:\Steam\steam.exe"#], prefix: "/f/Bottles/Steam", cpu: 1e6),
                    wineProcess([#"C:\windows\system32\rundll32.exe"#, "shell32.dll,Control_RunDLL"], prefix: "/f/Bottles/Steam", cpu: 1e6)]
        XCTAssertEqual(WineProcesses.stuckSetups(stuck + safe, under: root), stuck)
        XCTAssertGreaterThan(WineProcesses.setupCPULimit, 600, "must stay above create()'s deadline, or a half-made bottle reports success")
    }

    func testLeftoversGetTimeToDieAndOtherBottlesAreUntouched() {
        let mine = wineProcess(setupArgs, prefix: "/b/Steam", cpu: 0, pid: 10), other = wineProcess(setupArgs, prefix: "/b/Steam 5", cpu: 0, pid: 11)
        var sent: [pid_t] = [], reads = 0
        WineProcesses.endLeftovers(inBottle: "/b/Steam", grace: 30, list: { reads += 1; return reads < 3 ? [mine, other] : [other] }, send: { sent.append($0) })
        XCTAssertEqual(sent, [], "it exited by itself within the grace period")
        WineProcesses.endLeftovers(inBottle: "/b/Steam", grace: 0, list: { [mine, other] }, send: { sent.append($0) })
        XCTAssertEqual(sent, [10])
    }

    /// A real process that looks like Wine to the kernel. Built here because macOS kills a copy of a system binary
    /// (exit 137) and hides the environment of the originals (both measured on /bin/sleep, 2026-11-08).
    func fakeWine(inBottle path: String) throws -> Process {
        let dir = tempDir("fakewine"), src = dir.appendingPathComponent("w.c"), bin = dir.appendingPathComponent("wine")
        try "#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n".write(to: src, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/clang"); cc.arguments = [src.path, "-o", bin.path]
        XCTAssertEqual(try runToCompletion(cc, timeout: 60) { cc.terminate() }.status, 0)
        let p = Process()
        p.executableURL = bin; p.arguments = ["60"]; p.environment = ["WINEPREFIX": path]
        try p.run()
        addTeardownBlock { p.terminate() }
        return p
    }

    func testKillBottleEndsWhatTheServerLeftInThatBottleOnly() throws {
        let bottle = Bottle(name: "Steam", url: tempDir("leftover").appendingPathComponent("Steam"))
        let mine = try fakeWine(inBottle: bottle.url.path), other = try fakeWine(inBottle: bottle.url.path + " 5")
        var sent: [pid_t] = []
        // This engine has no wineserver at all, so `-k` can't help. The guard means a selection bug fails this test
        // instead of signalling anything on the machine this runs on.
        Engine(root: tempDir("no-server")).killBottle(bottle) { pid in
            sent.append(pid)
            if pid == mine.processIdentifier { kill(pid, SIGKILL) }
        }
        XCTAssertEqual(sent, [mine.processIdentifier])
        mine.waitUntilExit()
        XCTAssertEqual(mine.terminationStatus, SIGKILL); XCTAssertEqual(mine.terminationReason, .uncaughtSignal)
        XCTAssertTrue(other.isRunning)
    }

    /// Every layer and bottle must find the same plugin paths and registry, or switching either rebuilds it (minutes).
    func testGStreamerRegistryIsSharedAcrossLayersAndBottles() throws {
        let root = tempDir("gst"), fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("lib64/gstreamer"), withIntermediateDirectories: true)
        let variant = root.appendingPathComponent("variants/dxmt")
        try fm.createDirectory(at: variant, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: variant.appendingPathComponent("lib64").path, withDestinationPath: "../../lib64")
        let a = Bottle(name: "a", url: tempDir("gst-a")), b = Bottle(name: "b", url: tempDir("gst-b"))
        let base = Engine(root: root).environment(for: a, settings: BottleSettings())
        let layered = Engine(root: variant).environment(for: b, settings: BottleSettings())
        for k in ["GST_PLUGIN_SYSTEM_PATH", "GST_PLUGIN_SCANNER", "GST_REGISTRY", "DYLD_FALLBACK_LIBRARY_PATH"] {
            XCTAssertNotNil(base[k]); XCTAssertEqual(base[k], layered[k], k)
        }
        XCTAssertFalse(base["GST_REGISTRY"]!.contains(a.url.lastPathComponent))
        // A second copy of the engine has other plugin paths, which would invalidate a registry they shared.
        let other = tempDir("gst2")
        try fm.createDirectory(at: other.appendingPathComponent("lib64/gstreamer"), withIntermediateDirectories: true)
        XCTAssertNotEqual(Engine(root: other).gstRegistry, Engine(root: root).gstRegistry)
    }

    func testPrepareMediaBuildsTheRegistryWithWinesPathsAndFlagsOnlySlowRuns() throws {
        let root = tempDir("gst-run"), fm = FileManager.default
        let tool = root.appendingPathComponent("lib64/gstreamer/bin/gst-inspect-1.0")
        try fm.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write("#!/bin/sh\nprintf '%s' \"$GST_PLUGIN_SCANNER\" > \"$GST_REGISTRY\"\n", tool)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let e = Engine(root: root)
        addTeardownBlock { try? fm.removeItem(at: e.gstRegistry) }

        var slow = 0
        e.prepareMedia { slow += 1 }
        XCTAssertEqual(slow, 1, "no registry yet: the UI must be told")
        let wine = e.environment(for: Bottle(name: "x", url: tempDir("gst-x")), settings: BottleSettings())
        XCTAssertEqual(try String(contentsOf: e.gstRegistry, encoding: .utf8), wine["GST_PLUGIN_SCANNER"])
        XCTAssertEqual(e.gstRegistry.path, wine["GST_REGISTRY"])
        e.prepareMedia { slow += 1 }
        XCTAssertEqual(slow, 1, "registry present: no label, so no flash on every launch")
    }

    func testPrepareMediaWithoutItsToolDoesNothing() {
        var slow = 0
        Engine(root: tempDir("gst-none")).prepareMedia { slow += 1 }   // an engine built before the tool was bundled
        XCTAssertEqual(slow, 0)
    }

    /// Quitting a game in its first 30 s must not bring it back on the next layer (Garry's Mod reopened on DXVK).
    func testClosingAGameEarlyDoesNotTryTheNextLayer() {
        XCTAssertTrue(Launcher.closedByUser(lived: 15, logged: false, quickExit: 8))
        XCTAssertFalse(Launcher.closedByUser(lived: 15, logged: true, quickExit: 8))    // an error was logged: a crash
        XCTAssertFalse(Launcher.closedByUser(lived: 2, logged: false, quickExit: 8))    // too fast to be a person
    }

    func testSourceGameStartsFromTheExeBesideBin() throws {
        let g = tempDir("GarrysMod")
        try FileManager.default.createDirectory(at: g.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data(count: 10).write(to: g.appendingPathComponent("bin/engine.dll"))
        try Data(count: 9000).write(to: g.appendingPathComponent("bin/elementviewer.exe"))
        try Data(count: 400).write(to: g.appendingPathComponent("gmod.exe"))
        XCTAssertEqual(GameScanner.mainExecutable(in: g)?.lastPathComponent, "gmod.exe")
        try FileManager.default.removeItem(at: g.appendingPathComponent("bin/engine.dll"))
        XCTAssertEqual(GameScanner.mainExecutable(in: g)?.lastPathComponent, "elementviewer.exe")   // not Source: biggest still wins
    }

    func testPreloadPlanTakesBiggestDataFilesWithinBudget() {
        let files: [(path: String, size: Int64)] = [
            ("/g/Game.exe", 900), ("/g/a.pak", 500), ("/g/b.pak", 300), ("/g/c.resS", 250),
            ("/g/tiny.bundle", 10), ("/g/x.dll", 800), ("/g/empty.pak", 0), ("/g/settings.ini", 5)]
        // 500 + 300 fit, 250 doesn't (50 left), 10 does; exe/dll/ini and empty files never.
        XCTAssertEqual(Boost.preloadPlan(files, budget: 860), ["/g/a.pak", "/g/b.pak", "/g/tiny.bundle"])
        XCTAssertEqual(Boost.preloadPlan(files, budget: 0), [])
    }

    func testPreloadBudgetLeavesRoomForGameAndMacOS() {
        XCTAssertEqual(Boost.preloadBudget(physicalMemory: 64 << 30), 24 << 30)
        XCTAssertEqual(Boost.preloadBudget(physicalMemory: 8 << 30), 0)
    }

    func testWarmFilesReadsEveryByteAndStopsWhenCancelled() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-warm-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.pak"), b = dir.appendingPathComponent("b.pak")
        try Data(count: 9 << 20).write(to: a); try Data(count: 1234).write(to: b)
        XCTAssertEqual(Boost.warmFiles([a.path, b.path, dir.appendingPathComponent("missing").path]), (9 << 20) + 1234)
        XCTAssertEqual(Boost.warmFiles([a.path, b.path], cancel: { true }), 0)
        XCTAssertEqual(Set(Boost.listFiles(dir).map { ($0.path as NSString).lastPathComponent }), ["a.pak", "b.pak"])
    }

    // MARK: DirectX 12 pipeline cache

    func testPsoCacheInstallsBesideEveryExeButNeverOverAForeignDLL() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pso-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let ship = root.appendingPathComponent("Game/Binaries/Win64"), other = root.appendingPathComponent("Mod/Binaries/Win64")
        try fm.createDirectory(at: ship, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let top = root.appendingPathComponent("Game.exe"); try Data("MZ".utf8).write(to: top)
        try Data("MZ".utf8).write(to: ship.appendingPathComponent("Game-Win64-Shipping.exe"))
        try Data("MZ".utf8).write(to: other.appendingPathComponent("Mod-Win64-Shipping.exe"))
        let foreign = Data("someone else's d3d12".utf8)
        try foreign.write(to: other.appendingPathComponent("d3d12.dll"))   // a mod's or the game's own: never touched
        let src = root.appendingPathComponent("src.dll"); try (Data("xx".utf8) + PsoCache.marker + Data("v2".utf8)).write(to: src)
        let old = PsoCache.marker + Data("v1".utf8); try old.write(to: ship.appendingPathComponent("d3d12.dll"))   // older Ferry copy
        var g = GameScanner.describe(name: "G", bottle: "b", appID: nil, folder: root, exe: top); g.profile.dx12 = true

        XCTAssertEqual(Set(PsoCache.targets(g).map(\.lastPathComponent)), ["Game.exe", "Game-Win64-Shipping.exe", "Mod-Win64-Shipping.exe"])
        XCTAssertEqual(Set(PsoCache.install(g, from: src)), ["Game.exe", "Game-Win64-Shipping.exe"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("d3d12.dll")), try Data(contentsOf: src))
        XCTAssertEqual(try Data(contentsOf: ship.appendingPathComponent("d3d12.dll")), try Data(contentsOf: src), "older Ferry copy updated")
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("d3d12.dll")), foreign)
        XCTAssertFalse(fm.fileExists(atPath: ship.appendingPathComponent(".ferry-d3d12.tmp").path))

        PsoCache.uninstall(g)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("d3d12.dll").path))
        XCTAssertFalse(fm.fileExists(atPath: ship.appendingPathComponent("d3d12.dll").path))
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("d3d12.dll")), foreign, "uninstall leaves a foreign DLL")
    }

    func testPsoCacheOnlyOnMullionAndOnlyDX12() {
        var g = Game(name: "T", bottle: "b", steamAppID: 1, folder: URL(fileURLWithPath: "/tmp"), exe: URL(fileURLWithPath: "/tmp/t.exe"),
                     engine: .other, profile: DXProfile(), antiCheat: [])
        var gs = GameSettings()
        XCTAssertFalse(PsoCache.applies(g, layer: .mullion, settings: gs))
        g.profile.dx12 = true
        XCTAssertTrue(PsoCache.applies(g, layer: .mullion, settings: gs))
        for l in [GraphicsLayer.vkd3d, .dxmt, .dxvk, .wined3d, .wined3dVulkan] { XCTAssertFalse(PsoCache.applies(g, layer: l, settings: gs)) }
        gs.pipelineCache = false
        XCTAssertFalse(PsoCache.applies(g, layer: .mullion, settings: gs))
    }

    func testPsoCacheRegistryText() {
        let on = PsoCache.registryText(exes: ["Game.exe"], on: true)!
        XCTAssertTrue(on.contains("[HKEY_CURRENT_USER\\Software\\Wine\\AppDefaults\\Game.exe\\DllOverrides]\r\n\"d3d12\"=\"native,builtin\""))
        XCTAssertTrue(PsoCache.registryText(exes: ["Game.exe"], on: false)!.contains("\"d3d12\"=\"builtin\""))
        XCTAssertNil(PsoCache.registryText(exes: ["bad\"name.exe"], on: true))
        XCTAssertNil(PsoCache.registryText(exes: ["a]b.exe"], on: true))
        XCTAssertNil(PsoCache.registryText(exes: [], on: true))
    }

    /// Wine reads WINEDLLOVERRIDES before the registry: if any layer forced d3d12 there, the cache could never load.
    func testNoLayerForcesD3D12InTheEnvironmentAndTheBottleDefaultDoes() throws {
        let src = Layers.defaultsText(BottleSettings())
        XCTAssertTrue(src.contains("[HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides]\r\n\"d3d12\"=\"builtin\""))
        for l in [GraphicsLayer.vkd3d, .wined3d, .wined3dVulkan, .dxvk] {
            let env = try Layers.environment(l, engine: Engine(root: URL(fileURLWithPath: "/nonexistent")), bottle: Bottle(name: "x", url: FileManager.default.temporaryDirectory), settings: BottleSettings())
            let names = (env["WINEDLLOVERRIDES"] ?? "").split(separator: "=").first.map { $0.split(separator: ",").map(String.init) } ?? []
            XCTAssertFalse(names.contains("d3d12"), "\(l)"); XCTAssertTrue(names.contains("d3d12core"), "\(l)")
        }
    }

    func testGameSettingsWithoutPipelineCacheStillDecode() throws {
        let old = #"{"arguments":"","environment":{},"learnedArgs":[]}"#
        let gs = try JSONDecoder().decode(GameSettings.self, from: Data(old.utf8))
        XCTAssertNil(gs.pipelineCache)
    }

    func testVCRuntimeOverridesOnlyMicrosoftsDLLs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-vc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var wine = Data(repeating: 0, count: 0x80); wine.replaceSubrange(0x40..<0x50, with: Data("Wine builtin DLL".utf8))
        let ms = Data(repeating: 0x4d, count: 0x80)
        for n in ["msvcp140", "vcruntime140", "msvcp140_2"] { FileManager.default.createFile(atPath: dir.appendingPathComponent(n + ".dll").path, contents: wine) }
        XCTAssertNil(Layers.vcRuntimeOverridesText(system32: dir, exes: ["g.exe"]))   // Wine's own files: not installed
        for n in ["msvcp140", "vcruntime140", "msvcp140_2"] { FileManager.default.createFile(atPath: dir.appendingPathComponent(n + ".dll").path, contents: ms) }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("concrt140.dll").path, contents: wine)
        XCTAssertNil(Layers.vcRuntimeOverridesText(system32: dir, exes: []))   // never bottle-wide: Steam crashed with it
        XCTAssertEqual(Layers.vcRuntimeOverridesText(system32: dir, exes: ["ch5_pro.exe"]),
                       ["REGEDIT4", "", "[HKEY_CURRENT_USER\\Software\\Wine\\AppDefaults\\ch5_pro.exe\\DllOverrides]",
                        "\"msvcp140\"=\"native,builtin\"", "\"msvcp140_2\"=\"native,builtin\"", "\"vcruntime140\"=\"native,builtin\"", ""].joined(separator: "\r\n"))
        // Launcher found beside its Unreal folder, not the shipping exe inside it.
        let game = dir.appendingPathComponent("Chapter5"); let bin = game.appendingPathComponent("ch5_pro/Binaries/Win64")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: game.appendingPathComponent("ch5_pro.exe").path, contents: Data())
        FileManager.default.createFile(atPath: bin.appendingPathComponent("ch5_pro-Win64-Shipping.exe").path, contents: Data())
        XCTAssertEqual(Layers.unrealLaunchers(in: dir), ["ch5_pro.exe"])
    }

    func testBink2GamesRunWithoutAVX() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-avx-\(UUID().uuidString)")
        let movies = dir.appendingPathComponent("Game/Content/Movies")
        try FileManager.default.createDirectory(at: movies, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(CPUFeatures.shipsBink2(dir))
        FileManager.default.createFile(atPath: movies.appendingPathComponent("Intro.BK2").path, contents: Data())
        XCTAssertTrue(CPUFeatures.shipsBink2(dir))
        XCTAssertFalse(CPUFeatures.shipsBink2(dir, limit: 1))   // the walk stops at the limit
        let g = Game(name: "G", bottle: "B", steamAppID: 1, folder: dir, exe: dir.appendingPathComponent("g.exe"),
                     engine: .unreal, profile: DXProfile(), antiCheat: [])
        var gs = GameSettings()
        XCTAssertFalse(CPUFeatures.advertiseAVX(g, gs))
        gs.avx = true; XCTAssertTrue(CPUFeatures.advertiseAVX(g, gs))
        let a = Attempt(layer: .mullion, args: [])
        XCTAssertEqual(Launcher.sessionKey(a, BottleSettings()), Launcher.sessionKey(a, BottleSettings(), avx: true))
        XCTAssertNotEqual(Launcher.sessionKey(a, BottleSettings()), Launcher.sessionKey(a, BottleSettings(), avx: false))
        XCTAssertNotEqual(Launcher.sessionKey(a, BottleSettings()), Launcher.sessionKey(a, BottleSettings(), nv12: true))
        XCTAssertNotEqual(Launcher.sessionKey(a, BottleSettings()), Launcher.sessionKey(a, BottleSettings(), hands: true))
        XCTAssertTrue(CPUFeatures.offerNV12(g))   // an Unreal game
        var other = g; other.engine = .unity; XCTAssertFalse(CPUFeatures.offerNV12(other))
    }

    func testMiddleSizeKeepsScreenShape() {
        XCTAssertEqual(BottleSettings.middleSize(screenWidth: 3456, screenHeight: 2234), "2336x1510")   // 16" MacBook Pro
        XCTAssertEqual(BottleSettings.middleSize(screenWidth: 3024, screenHeight: 1964), "2044x1328")   // 14"
        XCTAssertNil(BottleSettings.middleSize(screenWidth: 0, screenHeight: 0))
        XCTAssertNil(BottleSettings.middleSize(screenWidth: 800, screenHeight: 600))                    // too small to offer
    }

    func testElectraOldOutputPathMergedIntoEngineIni() throws {
        let v = ElectraVideo.video
        let both = "Electra.Win.H264UseOldOutputPath=1\nElectra.Win.H265UseOldOutputPath=1\n"
        XCTAssertEqual(ElectraVideo.merged("", settings: v), "[SystemSettings]\n" + both)
        XCTAssertTrue(ElectraVideo.merged("").contains("r.PSOPrecache.ProxyCreationWhenPSOReady=1\n"))
        XCTAssertEqual(ElectraVideo.merged("").components(separatedBy: "\n").filter { $0.contains("=") }.count, 10)
        // Other sections and keys kept; a stale value replaced, not duplicated; idempotent.
        let old = "[Core.System]\nPaths=../x\n\n[SystemSettings]\nr.Foo=2\nelectra.win.h264useoldoutputpath = 0\n\n[/Script/Engine.X]\nA=1\n"
        let new = ElectraVideo.merged(old, settings: v)
        XCTAssertEqual(new, "[Core.System]\nPaths=../x\n\n[SystemSettings]\nr.Foo=2\nElectra.Win.H264UseOldOutputPath=1\nElectra.Win.H265UseOldOutputPath=1\n\n[/Script/Engine.X]\nA=1\n")
        XCTAssertEqual(ElectraVideo.merged(new, settings: v), new)
        XCTAssertEqual(ElectraVideo.merged("[A]\nB=1", settings: v), "[A]\nB=1\n\n[SystemSettings]\n" + both)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("electra-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for p in ["Chapter5/ch5_pro/Binaries/Win64", "Chapter5/Engine/Binaries/Win64", "WindowsNoEditor/Playtime_Prototype4/Binaries/Win64", "Docs"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(p), withIntermediateDirectories: true)
        }
        XCTAssertEqual(ElectraVideo.unrealProjects(in: dir), ["Playtime_Prototype4", "ch5_pro"])
    }
}
