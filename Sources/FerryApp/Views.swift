import SwiftUI
import FerryCore
import UniformTypeIdentifiers
import Combine

extension Color { static let harbour = Color(red: 0.05, green: 0.52, blue: 0.56) }

struct ContentView: View {
    @EnvironmentObject var m: AppModel
    @State private var newBottle = false

    var body: some View {
        Group {
            if m.engine == nil { EngineMissingView() }
            else {
                NavigationSplitView {
                    Sidebar(newBottle: $newBottle)
                        .navigationSplitViewColumnWidth(min: 200, ideal: 230)
                } content: {
                    GameList().navigationSplitViewColumnWidth(min: 300, ideal: 360)
                } detail: {
                    if let g = m.game { GameDetail(game: g) }
                    else { ContentUnavailableView("Pick a game", systemImage: "gamecontroller", description: Text("Its route, settings and log appear here.")) }
                }
            }
        }
        .tint(.harbour)
        .frame(maxWidth: .infinity, maxHeight: .infinity)   // the busy capsule anchors to the window's bottom in every state
        .overlay(alignment: .bottom) {
            if let b = m.busy {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(b) }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if m.outdated {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                    Text("Ferry was updated. This window is still running the old version.")
                    Button("Relaunch") { m.relaunch() }.buttonStyle(.borderedProminent)
                        .help("Opens the new version and closes this one. Steam and games keep running.")
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule()).padding(.top, 10)
            }
        }
        .animation(.easeOut(duration: 0.15), value: m.busy)
        .sheet(isPresented: $newBottle) { NewBottleSheet() }
        .alert(item: $m.alert) { a in
            if let p = a.primary {
                Alert(title: Text(a.title), message: Text(a.message), primaryButton: .default(Text(p.0), action: p.1), secondaryButton: .cancel())
            } else { Alert(title: Text(a.title), message: Text(a.message)) }
        }
    }
}

struct EngineMissingView: View {
    var body: some View {
        ContentUnavailableView("Engine not found", systemImage: "exclamationmark.triangle",
                               description: Text("\(Brand.name).app/Contents/SharedSupport/engine is missing. Rebuild with scripts/bundle-app.sh."))
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @EnvironmentObject var m: AppModel
    @Binding var newBottle: Bool

    var body: some View {
        List(selection: $m.selectedBottle) {
            if !m.bottles.isEmpty { Section("Bottles") {   // no empty header on first run; the middle column explains
                ForEach(m.bottles) { b in
                    HStack {
                        Label(b.name, systemImage: "shippingbox")
                        Spacer()
                        if m.running.contains(b.name) {
                            Circle().fill(Color.harbour).frame(width: 7, height: 7).help("Running")
                        }
                    }
                    .tag(b.name)
                    .contextMenu {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([b.url]) }
                        if m.running.contains(b.name) { Button("Stop Everything in Bottle") { m.stop(b) } }
                        Divider()
                        Button("Move to Trash…", role: .destructive) { confirmTrash(b) }
                    }
                }
            } }
            if !m.crossOverBottles.isEmpty {
                Section("From CrossOver") {
                    ForEach(m.crossOverBottles, id: \.self) { n in
                        HStack {
                            Label(n, systemImage: "shippingbox").foregroundStyle(.secondary)
                            Spacer()
                            Button("Import") { m.importCrossOver(n) }
                                .buttonStyle(.borderless).controlSize(.small)
                                .help("Copies the bottle (APFS clone: instant, no extra space). CrossOver's copy is left untouched.")
                        }
                        .selectionDisabled()
                    }
                }
            }
        }
        .toolbar { ToolbarItem { Button { newBottle = true } label: { Label("New Bottle", systemImage: "plus") }.help("New Bottle") } }
        .onChange(of: m.selectedBottle) { _, _ in m.selectedGame = m.gamesInSelection.first?.id }
    }

    func confirmTrash(_ b: Bottle) {
        let a = NSAlert()
        a.messageText = "Move “\(b.name)” to the Trash?"
        a.informativeText = "Everything installed in it goes with it. You can put it back from the Trash until you empty it."
        a.addButton(withTitle: "Move to Trash"); a.addButton(withTitle: "Cancel")
        a.buttons.first?.hasDestructiveAction = true
        if a.runModal() == .alertFirstButtonReturn { m.trash(b) }
    }
}

struct NewBottleSheet: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    var valid: Bool { !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") && !m.bottles.contains { $0.name == name } }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Bottle").font(.headline)
            Text("A bottle is a separate Windows setup. 64-bit, and runs 32-bit programs too.").font(.callout).foregroundStyle(.secondary)
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).onSubmit { if valid { go() } }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { go() }.keyboardShortcut(.defaultAction).disabled(!valid) }
        }.padding(20).frame(width: 380)
    }
    func go() { m.createBottle(name); dismiss() }
}

// MARK: - Games

struct GameList: View {
    @EnvironmentObject var m: AppModel
    @State private var settings = false
    @State private var pickProgram = false

    var body: some View {
        Group {
            if let b = m.bottle {
                if m.scanning.contains(b.name) && m.gamesInSelection.isEmpty { ProgressView("Looking for games…") }
                else if m.gamesInSelection.isEmpty {
                    // Steam already in the bottle: offering "Install Steam" again re-ran its setup on every click.
                    let steam = LauncherInstaller.all[0], hasSteam = steam.isInstalled(in: b)
                    ContentUnavailableView {
                        Label("No games in “\(b.name)”", systemImage: "gamecontroller")
                    } description: {
                        Text(hasSteam ? "Steam is installed. Open it to sign in and download a game; it shows up here when it's done."
                                      : "Install a store app, or run a game's installer.")
                    } actions: {
                        if hasSteam { Button("Open Steam") { m.openSteam(in: b) } }
                        else { Button("Install Steam") { m.install(steam, in: b) } }
                        Button("Run Program…") { pickProgram = true }
                    }
                } else {
                    List(selection: $m.selectedGame) {
                        ForEach(m.gamesInSelection) { g in GameRow(game: g).tag(g.id) }
                    }
                }
            } else {
                ContentUnavailableView("No bottle", systemImage: "shippingbox", description: Text("Create one with + or import one from CrossOver."))
            }
        }
        .navigationTitle(m.bottle?.name ?? Brand.name)
        .toolbar {
            if let b = m.bottle {
                ToolbarItemGroup {
                    if LauncherInstaller.all[0].isInstalled(in: b) {
                        // Labelled, not icon-only: once a bottle has games this is the only way to Steam, and the bare
                        // arrow icon wasn't recognisable as it.
                        Button { m.openSteam(in: b) } label: {
                            Label("Open Steam", systemImage: "arrow.up.forward.app")
                        }.labelStyle(.titleAndIcon)
                        .help("Open the Steam client in this bottle (to sign in, download or update games)")
                    }
                    Button { pickProgram = true } label: { Label("Run Program…", systemImage: "play.rectangle") }.help("Run a Windows program or installer in this bottle")
                    Menu {
                        Section("Stores") {
                            ForEach(LauncherInstaller.all) { li in
                                Button(li.isInstalled(in: b) ? "\(li.name) (installed)" : li.name) { m.install(li, in: b) }
                                    .disabled(li.isInstalled(in: b))
                            }
                        }
                        Section("Runtimes") {
                            ForEach(runtimes, id: \.0) { r in Button(r.1) { m.winetricks([r.0], in: b) } }
                        }
                    } label: { Label("Install", systemImage: "square.and.arrow.down") }.help("Install a store app or a Windows runtime")
                    Button { NSWorkspace.shared.open(b.cDrive) } label: { Label("C: Drive", systemImage: "internaldrive") }.help("Open the bottle's C: drive in Finder")
                    Button { settings = true } label: { Label("Bottle Settings", systemImage: "slider.horizontal.3") }.help("Bottle Settings")
                }
            }
        }
        .fileImporter(isPresented: $pickProgram, allowedContentTypes: [UTType(filenameExtension: "exe") ?? .data, UTType(filenameExtension: "msi") ?? .data, .data]) { r in
            if case .success(let u) = r, let b = m.bottle { m.runProgram(u, in: b) }
        }
        .sheet(isPresented: $settings) { if let b = m.bottle { BottleSettingsSheet(bottle: b, s: b.loadSettings()) } }
    }

    let runtimes: [(String, String)] = [
        ("vcrun2022", "Visual C++ 2015–2022"), ("vcrun2013", "Visual C++ 2013"), ("vcrun2010", "Visual C++ 2010"),
        ("d3dx9", "DirectX 9 extensions (d3dx9)"), ("d3dcompiler_47", "Direct3D compiler 47"), ("xact", "XAudio / XACT"),
        ("dotnet48", ".NET Framework 4.8 (Microsoft)"), ("physx", "NVIDIA PhysX"),
    ]
}

struct GameRow: View {
    @EnvironmentObject var m: AppModel
    let game: Game
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(game.name).font(.body.weight(.medium)).lineLimit(1)
                if game.antiCheat.contains(where: { $0.severity == .blocks }) {
                    Image(systemName: "shield.slash").foregroundStyle(.red).help("Kernel anti-cheat: won't run online")
                } else if !game.antiCheat.isEmpty {
                    Image(systemName: "shield.lefthalf.filled").foregroundStyle(.orange).help("Anti-cheat: online modes may refuse")
                }
            }
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            RouteLine(route: m.route(for: game), state: m.launches[game.id], compact: true)
        }
        .padding(.vertical, 4)
    }
    var subtitle: String {
        let e = switch game.engine { case .unreal: "Unreal"; case .unity: "Unity"; case .source: "Source"; case .other: "" }
        return [e, game.profile.summary].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The signature element: the layers Ferry will try, in order, as stops on a route.
struct RouteLine: View {
    let route: [Attempt]
    let state: LaunchState?
    var compact = false

    var body: some View {
        // Never wrap a stop's name ("Mul-lion"): when the whole route won't fit,
        // show as many stops as fit and count the rest.
        ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: route.count, through: 1, by: -1)), id: \.self) { n in
                line(n)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Route: " + route.map(\.label).joined(separator: ", then "))
    }

    func line(_ n: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(route.prefix(n).enumerated()), id: \.offset) { i, a in
                if i > 0 { Rectangle().fill(.quaternary).frame(width: compact ? 10 : 22, height: 1.5) }
                stop(i, a)
            }
            if n < route.count {
                Text("+\(route.count - n)")
                    .font(compact ? .caption2.monospaced() : .callout.monospaced())
                    .foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    .padding(.leading, 4)
                    .help(route.dropFirst(n).map(\.label).joined(separator: ", "))
            }
        }
    }

    @ViewBuilder func stop(_ i: Int, _ a: Attempt) -> some View {
        let st = status(i)
        HStack(spacing: 4) {
            ZStack {
                Circle().strokeBorder(st.color, lineWidth: 1.5).background(Circle().fill(st.fill ? st.color : .clear))
                if let sym = st.symbol { Image(systemName: sym).font(.system(size: compact ? 6 : 8, weight: .bold)).foregroundStyle(.white) }
            }
            .frame(width: compact ? 9 : 14, height: compact ? 9 : 14)
            Text(compact ? short(a) : a.label)
                .font(compact ? .caption2.monospaced() : .callout.monospaced())
                .foregroundStyle(st.text)
                .lineLimit(1).fixedSize()
        }
        .padding(.horizontal, compact ? 2 : 4)
        .help(a.layer.detail)
    }

    func short(_ a: Attempt) -> String {
        let n = switch a.layer { case .mullion: "Mullion"; case .dxmt: "DXMT"; case .dxvk: "DXVK"; case .vkd3d: "VKD3D"; case .wined3d: "WineD3D"; case .wined3dVulkan: "WD3D·VK" }
        return a.args.isEmpty ? n : n + "·11"
    }

    func status(_ i: Int) -> (color: Color, fill: Bool, symbol: String?, text: Color) {
        if let s = state {
            if s.workingIndex == i { return (.green, true, "checkmark", .primary) }
            if s.failedIndices.contains(i) { return (.red, true, "xmark", .secondary) }
            if s.currentIndex == i && !s.finished { return (.harbour, true, nil, .primary) }
        }
        return i == 0 ? (.harbour, false, nil, .primary) : (.secondary, false, nil, .secondary)
    }
}

// MARK: - Detail

struct GameDetail: View {
    @EnvironmentObject var m: AppModel
    let game: Game
    @State private var args = ""

    var launch: LaunchState? { m.launches[game.id] }
    var launching: Bool { launch.map { !$0.finished } ?? false }
    /// Another game's route in this bottle may restart it, which would close this one: one launch per bottle.
    var bottleBusy: Bool { m.launches.contains { $0.key != game.id && $0.key.hasPrefix(game.bottle + "/") && !$0.value.finished } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                section("Route") {
                    RouteLine(route: launch?.route ?? m.route(for: game), state: launch)
                    if let s = launch?.status, !s.isEmpty { Text(s).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                    Text("Ferry starts on the first stop. If the game closes within 30 seconds, it moves to the next by itself and remembers the one that works.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                if let issues = launch?.issues, !issues.isEmpty { section("What went wrong") { ForEach(issues) { IssueRow(issue: $0, game: game) } } }
                if !game.antiCheat.isEmpty {
                    section("Anti-cheat") {
                        ForEach(game.antiCheat, id: \.self) { a in
                            Label { VStack(alignment: .leading) { Text(a.name).bold(); Text(a.note).font(.callout).foregroundStyle(.secondary) } }
                                icon: { Image(systemName: a.severity == .blocks ? "shield.slash" : "shield.lefthalf.filled").foregroundStyle(a.severity == .blocks ? .red : .orange) }
                        }
                    }
                }
                section("Settings") { settings }
                section("Log") { LogView(bottle: game.bottle, live: launching) }
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .onAppear { args = m.gameSettings(game).arguments }
        .onChange(of: game.id) { _, _ in args = m.gameSettings(game).arguments }
    }

    var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(game.name).font(.largeTitle.weight(.semibold))
                Text([game.engine == .other ? nil : game.engine.rawValue.capitalized, game.profile.summary, game.exe.lastPathComponent]
                    .compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if launching {
                Button(role: .cancel) { m.cancel(game) } label: { Label("Stop", systemImage: "stop.fill").frame(minWidth: 90) }
                    .controlSize(.large)
            } else {
                Button { m.play(game) } label: { Label("Play", systemImage: "play.fill").frame(minWidth: 90) }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.return, modifiers: .command)
                    .disabled(bottleBusy).help(bottleBusy ? "Another game in “\(game.bottle)” is starting" : "Play")
            }
        }
    }

    var settings: some View {
        Form {
            Picker("Graphics layer", selection: Binding(get: { m.gameSettings(game).layer }, set: { m.setLayer($0, for: game) })) {
                Text("Automatic (route above)").tag(GraphicsLayer?.none)
                Divider()
                ForEach(GraphicsLayer.allCases) { l in
                    Text(l.title).tag(GraphicsLayer?.some(l))
                }
            }
            Picker("Resolution", selection: Binding(get: { m.resolution(bottle: game.bottle) },
                                                    set: { m.setResolution($0, bottle: game.bottle) })) {
                Text("Standard · \(ScreenSize.text(retina: false))").tag(AppModel.Resolution.standard)
                if let mid = ScreenSize.middle {
                    Text("Balanced · \(ScreenSize.pretty(mid))").tag(AppModel.Resolution.middle)
                }
                Text("High (Retina) · \(ScreenSize.text(retina: true))").tag(AppModel.Resolution.high)
            }
            .help("Applies to every game in “\(game.bottle)”. High is sharper and costs more GPU time. Games that don\u{2019}t scale their own menus draw them at half size: pick \(ScreenSize.text(retina: false)) in the game\u{2019}s video settings for normal-size menus. If the bottle is running, Play restarts it.")
            TextField("Launch arguments", text: $args, prompt: Text("e.g. -windowed"))
                .onSubmit { m.setArguments(args, for: game) }
                .onChange(of: args) { _, v in m.setArguments(v, for: game) }
            LabeledContent("Folder") {
                Button(game.folder.lastPathComponent) { NSWorkspace.shared.activateFileViewerSelecting([game.exe]) }.buttonStyle(.link)
            }
        }
        .formStyle(.columns)
    }

    func section<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary).tracking(0.6)
            c()
        }
    }
}

struct IssueRow: View {
    @EnvironmentObject var m: AppModel
    let issue: Diagnose.Issue
    let game: Game
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(issue.title).bold()
                Text(issue.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if case .winetricks(let verbs) = issue.fix, let b = m.bottles.first(where: { $0.name == game.bottle }) {
                Button("Install \(verbs.joined(separator: ", "))") { m.winetricks(verbs, in: b) { m.play(game) } }
            }
        }
        .padding(10)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Tail of the bottle's session log. Only redraws when the text actually changed.
struct LogView: View {
    let bottle: String
    let live: Bool
    @State private var text = ""
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text.isEmpty ? "No log yet. Press Play." : text)
                    .font(.caption.monospaced()).foregroundStyle(text.isEmpty ? .tertiary : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(10)
                Color.clear.frame(height: 1).id("end")
            }
            .frame(height: 220)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .onAppear { load(); proxy.scrollTo("end") }
            .onReceive(timer) { _ in if live { if load() { proxy.scrollTo("end") } } }
            .onChange(of: bottle) { _, _ in load() }
        }
    }

    @discardableResult func load() -> Bool {
        let u = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/\(Brand.name)/\(bottle)/session.log")
        guard let h = try? FileHandle(forReadingFrom: u) else { return false }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > 24_000 ? end - 24_000 : 0)
        let t = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        let lines = t.split(separator: "\n", omittingEmptySubsequences: false).suffix(200).joined(separator: "\n")
        guard lines != text else { return false }
        text = lines
        return true
    }
}

// MARK: - Settings

struct BottleSettingsSheet: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) var dismiss
    let bottle: Bottle
    @State var s: BottleSettings
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("“\(bottle.name)” Settings").font(.headline)
            Form {
                Toggle(isOn: $s.gpuSpoof) {
                    Text("Report a common graphics card"); Text("Games see an \(Layers.spoofName) instead of an Apple GPU, which stops most “unsupported GPU or driver” refusals.")
                }
                Toggle(isOn: $s.msync) { Text("MSync"); Text("Faster thread syncing (CodeWeavers). Turn off only if a game hangs.") }
                Picker(selection: Binding(get: { !s.retina ? AppModel.Resolution.standard : s.desktopSize == nil ? .high : .middle },
                                          set: { s.retina = $0 != .standard; s.desktopSize = $0 == .middle ? ScreenSize.middle : nil })) {
                    Text("Standard · \(ScreenSize.text(retina: false))").tag(AppModel.Resolution.standard)
                    if let mid = ScreenSize.middle { Text("Balanced · \(ScreenSize.pretty(mid))").tag(AppModel.Resolution.middle) }
                    Text("High (Retina) · \(ScreenSize.text(retina: true))").tag(AppModel.Resolution.high)
                } label: { Text("Resolution"); Text("The desktop size games start with. Higher is sharper but more GPU work. For normal-size menus in games that don\u{2019}t scale them, pick \(ScreenSize.text(retina: false)) in the game.") }
                Toggle(isOn: $s.metalHUD) { Text("Metal performance HUD"); Text("Frame rate and frame time overlay.") }
                Toggle(isOn: Binding(get: { s.commandBothClick == true }, set: { s.commandBothClick = $0 ? true : nil })) {
                    Text("Command key = left + right click"); Text("Tap Command to click both mouse buttons at once in games; hold it to keep both held. Handy on a trackpad.")
                }
                Toggle(isOn: Binding(get: { s.allowTearing != true }, set: { s.allowTearing = $0 ? nil : true })) {
                    Text("Prevent screen tearing"); Text("Keeps every frame in step with the display (V-Sync), up to its refresh rate. Turn off only for the lowest input delay.")
                }
                Toggle(isOn: $s.muted) { Text("Mute"); Text("Starts games with Windows audio off.") }
            }.formStyle(.grouped)
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { m.saveSettings(s, for: bottle); dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 480)
    }
}

/// The desktop size Windows programs get on the main screen: points without Retina mode, pixels with it.
enum ScreenSize {
    static func text(retina: Bool) -> String {
        guard let sc = NSScreen.main else { return retina ? "full pixels" : "points" }
        let k = retina ? sc.backingScaleFactor : 1
        return "\(Int(sc.frame.width * k)) × \(Int(sc.frame.height * k))"
    }
    /// Balanced: the in-between pixel size for the main screen, in its shape (2336x1510 on a 3456x2234 screen).
    static var middle: String? {
        guard let sc = NSScreen.main else { return nil }
        return BottleSettings.middleSize(screenWidth: Int(sc.frame.width * sc.backingScaleFactor), screenHeight: Int(sc.frame.height * sc.backingScaleFactor))
    }
    /// "2336x1510" → "2336 × 1510".
    static func pretty(_ size: String) -> String { size.replacingOccurrences(of: "x", with: " × ") }
}

struct AppSettings: View {
    @EnvironmentObject var m: AppModel
    var body: some View {
        Form {
            Section("Engine") {
                LabeledContent("Wine", value: "CodeWeavers 26.3 source (Wine 11.0), built locally")
                LabeledContent("Folder") { Text(m.engine?.root.path ?? "missing").textSelection(.enabled).font(.caption.monospaced()) }
                LabeledContent("Layers", value: "Mullion 0.5 · DXMT 0.80 · DXVK-macOS 1.10.3 · vkd3d (Wine) · MoltenVK 1.4.2 · WineD3D GL/Vulkan")
            }
            Section("DirectX 12") {
                Text("DirectX 12 games run on Mullion (github.com/dttdrv/mullion), an open-source Direct3D 10/11/12 to Metal layer built on DXMT. It is a pre-release: if a game breaks, its log and a report on Mullion's issue page help.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).frame(width: 560, height: 400)
    }
}
