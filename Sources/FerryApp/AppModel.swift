import SwiftUI
import FerryCore

/// What a launch in progress looks like to the UI.
struct LaunchState: Equatable {
    var route: [Attempt] = []
    var currentIndex: Int?
    var failedIndices: Set<Int> = []
    var workingIndex: Int?
    var status = ""
    var issues: [Diagnose.Issue] = []
    var finished = true
    var startedAt = Date()
}

@MainActor
final class AppModel: ObservableObject {
    let store = BottleStore()
    let engine: Engine?
    @Published var bottles: [Bottle] = []
    @Published var crossOverBottles: [String] = []
    @Published var selectedBottle: String?
    @Published var games: [String: [Game]] = [:]        // by bottle
    @Published var scanning: Set<String> = []
    @Published var selectedGame: String?
    @Published var launches: [String: LaunchState] = [:] // by game id
    /// Long tasks in flight, newest last. One shared string let a finishing task hide another still running.
    @Published private var tasks: [(id: UUID, label: String)] = []
    var busy: String? { tasks.last.map { tasks.count > 1 ? "\($0.label)  (+\(tasks.count - 1) more)" : $0.label } }
    private func begin(_ label: String) -> UUID { let id = UUID(); tasks.append((id, label)); return id }
    private func update(_ id: UUID, _ label: String) { if let i = tasks.firstIndex(where: { $0.id == id }) { tasks[i].label = label } }
    private func end(_ id: UUID) { tasks.removeAll { $0.id == id } }
    @Published var alert: AppAlert?
    @Published var running: Set<String> = []
    /// The app's binary was replaced since this copy started (a rebuild): the running code is out of date.
    @Published var outdated = false
    private let binaryStamp = AppModel.stamp()
    /// Inode and modification time: a rebuild replaces the file (new inode) or rewrites it (new time).
    private static func stamp() -> String? {
        guard let p = Bundle.main.executablePath, let a = try? FileManager.default.attributesOfItem(atPath: p),
              let d = a[.modificationDate] as? Date, let n = a[.systemFileNumber] as? Int else { return nil }
        return "\(n)@\(d.timeIntervalSince1970)"
    }
    private var launchers: [String: Launcher] = [:]
    private var poll: Timer?
    private var activationObserver: NSObjectProtocol?
    private var libraryStamps: [String: String] = [:]

    init() {
        engine = Engine.locate()
        refresh()
        // Build GStreamer's plugin registry now, not inside the first Steam or game window (minutes, the first time).
        if let engine {
            let id = FileManager.default.fileExists(atPath: engine.gstRegistry.path) ? nil : begin("Preparing video support (first run only)…")
            Task.detached { engine.prepareMedia(); await MainActor.run { if let id { self.end(id) } } }
        }
        poll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshRunning() }
        }
        yieldToGames(under: store.root)
        // Setup can spin with nothing timing it (left by an earlier run, or woken by a program with no deadline).
        let root = store.root
        Task.detached {
            while true {
                let names = WineProcesses.endStuckSetups(under: root)
                if !names.isEmpty {
                    await MainActor.run {
                        self.alert = AppAlert(title: "Ferry stopped a stuck setup",
                                               message: "Setup never finished in: \(names.joined(separator: ", ")). It may be missing parts of Windows, so if programs misbehave there, make a new bottle.")
                    }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Since macOS 14 an app comes to the front only when the app in front lets it. A Wine program that opens a window
    /// asks the other Wine programs in its bottle to step aside (winemac cocoa_app.m, WineAppWillActivateNotification),
    /// but after Play the app in front is Ferry, which never answered: the game opened behind as an inactive app, and
    /// macOS ignored its hidden, locked pointer until the player switched away and back (Poppy Playtime, 2026-12-08).
    /// Ferry answers the same way Wine does, for programs in its own bottles only, and only while it is in front.
    private func yieldToGames(under root: URL) {
        let rootPath = root.standardizedFileURL.path
        activationObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("WineAppWillActivateNotification"), object: nil, queue: .main) { note in
            guard NSApp.isActive,
                  let pid = (note.userInfo?["ActivatingAppPID"] as? NSNumber)?.int32Value
                    ?? (note.userInfo?["ActivatingAppPID"] as? String).flatMap({ Int32($0) }),
                  let prefix = note.userInfo?["ActivatingAppPrefix"] as? String,
                  URL(fileURLWithPath: prefix).standardizedFileURL.path.hasPrefix(rootPath + "/"),
                  let app = NSRunningApplication(processIdentifier: pid) else { return }
            NSApp.yieldActivation(to: app)
            app.activate(from: .current, options: [])
        }
    }

    /// Starts the new build, then quits this one. Games and Steam are separate processes and keep running.
    func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, error in
            DispatchQueue.main.async {
                if let error { self.alert = AppAlert(title: "Couldn't relaunch Ferry", message: error.localizedDescription) }
                else { NSApp.terminate(nil) }
            }
        }
    }

    var bottle: Bottle? { bottles.first { $0.name == selectedBottle } }
    var gamesInSelection: [Game] { selectedBottle.flatMap { games[$0] } ?? [] }
    var game: Game? { gamesInSelection.first { $0.id == selectedGame } }

    func refresh() {
        bottles = store.list()
        crossOverBottles = store.crossOverBottles().filter { n in !bottles.contains { $0.name == n } }
        if selectedBottle == nil || !bottles.contains(where: { $0.name == selectedBottle }) { selectedBottle = bottles.first?.name }
        for b in bottles where games[b.name] == nil { scan(b) }
        refreshRunning()
    }

    func refreshRunning() {
        if !outdated, let was = binaryStamp, let now = Self.stamp(), now != was { outdated = true }
        guard let engine else { return }
        let now = Set(bottles.filter { engine.isRunning($0) }.map(\.name))
        if now != running { running = now }   // only publish on change: no flicker
        // A game Steam just installed appears without waiting for Steam to quit. Only a running bottle can change.
        for b in bottles where now.contains(b.name) {
            let stamp = GameScanner.libraryStamp(in: b)
            if let was = libraryStamps[b.name], was != stamp { scan(b, quiet: true) }
            libraryStamps[b.name] = stamp
        }
    }

    /// `quiet` keeps the "Looking for games…" spinner away: a download rewrites its manifest every few seconds.
    func scan(_ b: Bottle, quiet: Bool = false) {
        if !quiet { scanning.insert(b.name) }
        Task.detached {
            let found = GameScanner.steamGames(in: b)
            await MainActor.run {
                if self.games[b.name] != found { self.games[b.name] = found }
                self.scanning.remove(b.name)
                if self.selectedBottle == b.name && self.selectedGame == nil { self.selectedGame = found.first?.id }
            }
        }
    }

    func route(for g: Game) -> [Attempt] {
        guard engine != nil else { return [] }
        let s = bottles.first { $0.name == g.bottle }?.loadSettings().games[g.id]
        var chain = Layers.chain(for: g)
        if let f = s?.layer { chain = [Attempt(layer: f, args: [])] + chain.filter { $0.layer != f } }
        else if let l = s?.learnedLayer {
            let a = Attempt(layer: l, args: s?.learnedArgs ?? [])
            chain = [a] + chain.filter { $0 != a }
        }
        return chain
    }

    // MARK: long tasks

    private func work(_ label: String, _ job: @escaping @Sendable () throws -> Void, then: @escaping @MainActor () -> Void = {}) {
        let id = begin(label)
        Task.detached {
            do { try job(); await MainActor.run { self.end(id); then() } }
            catch { await MainActor.run { self.end(id); self.alert = AppAlert(title: label + " failed", message: error.localizedDescription) } }
        }
    }

    func createBottle(_ name: String) {
        guard let engine else { return }
        let store = store
        work("Creating “\(name)”…", { _ = try store.create(name, engine: engine) }) { self.refresh(); self.selectedBottle = name }
    }

    func importCrossOver(_ name: String) {
        guard let engine else { return }
        let store = store
        work("Importing “\(name)” from CrossOver…", { _ = try store.importCrossOver(name, engine: engine) }) {
            self.games[name] = nil; self.refresh(); self.selectedBottle = name
        }
    }

    func trash(_ b: Bottle) {
        guard let engine else { return }
        let store = store
        work("Moving “\(b.name)” to the Trash…", { try store.trash(b, engine: engine) }) { self.games[b.name] = nil; self.refresh() }
    }

    func stop(_ b: Bottle) {
        guard let engine else { return }
        work("Stopping “\(b.name)”…", { try engine.kill(b) }) { self.refreshRunning() }
    }

    func runProgram(_ url: URL, in b: Bottle) {
        guard let engine else { return }
        let s = b.loadSettings()
        Task.detached {
            let args = b.programArgs(url)
            // Refreshes stale DPI defaults and starts on a real graphics layer: Steam opened here, not via Play, was black.
            _ = try? Layers.runProgram(args, bottle: b, engine: engine, settings: s, timeout: 24 * 3600)
            await MainActor.run { self.games[b.name] = nil; self.scan(b) }
        }
    }

    /// Opens the bottle's Steam client, with "Opening Steam…" shown until Steam has taken the request (it writes an
    /// ExecCommandLine line to its console log, for a fresh start and for one already running) or 90 s pass. A cold
    /// Wine start shows no window for ~16 s; with no feedback in that time the button looked like it did nothing.
    func openSteam(in b: Bottle) {
        let exe = b.cDrive.appendingPathComponent(LauncherInstaller.all[0].installedMarker)
        let log = exe.deletingLastPathComponent().appendingPathComponent("logs/console_log.txt")
        let start = Self.fileSize(log)
        let id = begin("Opening Steam in “\(b.name)”…")
        runProgram(exe, in: b)
        Task {
            for _ in 0..<90 {
                try? await Task.sleep(for: .seconds(1))
                if Self.text(of: log, from: start).contains("ExecCommandLine") { break }
            }
            end(id)
        }
    }

    private static func fileSize(_ u: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// What was written to `u` after byte `from`; the whole file when Steam started a new log since (it got shorter).
    private static func text(of u: URL, from: UInt64) -> String {
        guard let h = try? FileHandle(forReadingFrom: u) else { return "" }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size >= from ? from : 0)
        return String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
    }

    func install(_ li: LauncherInstaller, in b: Bottle) {
        guard let engine else { return }
        let id = begin("Downloading \(li.name)…")
        Task {
            do {
                try await li.install(in: b, engine: engine) { s in Task { @MainActor in self.update(id, s) } }
                end(id); games[b.name] = nil; scan(b)
            } catch { end(id); alert = AppAlert(title: "\(li.name) install failed", message: error.localizedDescription) }
        }
    }

    func winetricks(_ verbs: [String], in b: Bottle, then: @escaping @MainActor () -> Void = {}) {
        guard let engine else { return }
        work("Installing \(verbs.joined(separator: ", "))…", {
            let r = try Winetricks.install(verbs, in: b, engine: engine)
            if r.status != 0 { throw BottleError.failed(String(r.output.suffix(600))) }
        }, then: then)
    }

    func saveSettings(_ s: BottleSettings, for b: Bottle) {
        guard let engine else { return }
        let old = b.loadSettings()
        try? b.save(s)
        if old.gpuSpoof != s.gpuSpoof || old.retina != s.retina {
            work("Applying settings…", { try Layers.applyBottleDefaults(b, engine: engine, settings: s) })
        }
        objectWillChange.send()
    }

    func bottle(named n: String) -> Bottle? { bottles.first { $0.name == n } }

    func setRetina(_ on: Bool, bottle n: String) {
        setResolution(on ? .high : .standard, bottle: n)
    }

    /// Standard = points, middle = ScreenSize.middle in pixels, high = the screen's full pixels. The two
    /// pixel choices both need Retina mode; middle also sets the size Wine starts the desktop at.
    enum Resolution: Hashable { case standard, middle, high }

    func resolution(bottle n: String) -> Resolution {
        let s = bottle(named: n)?.loadSettings() ?? BottleSettings()
        return !s.retina ? .standard : s.desktopSize == nil ? .high : .middle
    }

    func setResolution(_ r: Resolution, bottle n: String) {
        guard let b = bottle(named: n) else { return }
        var s = b.loadSettings()
        s.retina = r != .standard
        s.desktopSize = r == .middle ? ScreenSize.middle : nil
        guard s != b.loadSettings() else { return }
        saveSettings(s, for: b)
    }

    // MARK: launching

    func play(_ g: Game, restart: Bool = false, ignoreAntiCheat: Bool = false) {
        guard let engine, let b = bottles.first(where: { $0.name == g.bottle }) else { return }
        let l = Launcher(engine: engine)
        launchers[g.id] = l
        launches[g.id] = LaunchState(route: route(for: g), finished: false)
        Thread.detachNewThread {
            l.launch(g, in: b, restartIfBusy: restart, ignoreAntiCheat: ignoreAntiCheat) { e in
                DispatchQueue.main.async { self.apply(e, to: g) }
            }
            DispatchQueue.main.async { self.launches[g.id]?.finished = true; self.refreshRunning() }
        }
    }

    func cancel(_ g: Game) { launchers[g.id]?.cancel() }

    private func apply(_ e: Launcher.Event, to g: Game) {
        guard var s = launches[g.id] else { return }
        switch e {
        case .status(let t): s.status = t
        case .attempt(let a, let i, _):
            if let idx = s.route.firstIndex(of: a) { s.currentIndex = idx } else { s.route.append(a); s.currentIndex = s.route.count - 1 }
            _ = i; s.status = "Trying \(a.label)…"; s.issues = []
        case .running(let a): s.status = "Running on \(a.label)"
        case .working(let a):
            s.workingIndex = s.route.firstIndex(of: a); s.status = "Running on \(a.label). Ferry will use it next time."
        case .failed(let a, let issues):
            if let idx = s.route.firstIndex(of: a) { s.failedIndices.insert(idx) }
            s.issues = issues
        case .blocked(let f):
            s.finished = true
            alert = AppAlert(title: "\(g.name) uses anti-cheat that can't run on a Mac",
                             message: f.map { "\($0.name): \($0.note)" }.joined(separator: "\n"),
                             primary: ("Try Anyway", { self.play(g, ignoreAntiCheat: true) }))
        case .needsRestart(let r):
            s.finished = true
            alert = AppAlert(title: "“\(g.bottle)” is already running \(r)",
                             message: "\(g.name) can't join it: it needs a different graphics layer or settings, or Ferry was updated since it started. Restarting the bottle closes everything open in it (Steam included).",
                             primary: ("Restart and Play", { self.play(g, restart: true) }))
        case .finished(let t): s.status = t
        }
        launches[g.id] = s
    }

    func setLayer(_ l: GraphicsLayer?, for g: Game) {
        guard let b = bottles.first(where: { $0.name == g.bottle }) else { return }
        var s = b.loadSettings()
        var gs = s.games[g.id] ?? GameSettings()
        gs.layer = l
        s.games[g.id] = gs
        try? b.save(s)
        objectWillChange.send()
    }

    func gameSettings(_ g: Game) -> GameSettings {
        bottles.first { $0.name == g.bottle }?.loadSettings().games[g.id] ?? GameSettings()
    }

    func setArguments(_ a: String, for g: Game) {
        guard let b = bottles.first(where: { $0.name == g.bottle }) else { return }
        var s = b.loadSettings()
        var gs = s.games[g.id] ?? GameSettings()
        guard gs.arguments != a else { return }
        gs.arguments = a; s.games[g.id] = gs
        try? b.save(s)
    }
}

struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var primary: (String, () -> Void)? = nil
}
