import Foundation

/// One-click Windows launchers. URLs are the vendors' own installer links, checked 2026-11-07.
public struct LauncherInstaller: Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public let url: URL
    public let fileName: String
    public let installedMarker: String     // path under drive_c that exists once installed

    public static let all: [LauncherInstaller] = [
        .init(name: "Steam", url: URL(string: "https://cdn.akamai.steamstatic.com/client/installer/SteamSetup.exe")!,
              fileName: "SteamSetup.exe", installedMarker: "Program Files (x86)/Steam/steam.exe"),
        .init(name: "Epic Games Launcher", url: URL(string: "https://launcher-public-service-prod06.ol.epicgames.com/launcher/api/installer/download/EpicGamesLauncherInstaller.msi")!,
              fileName: "EpicGamesLauncherInstaller.msi", installedMarker: "Program Files (x86)/Epic Games/Launcher"),
        .init(name: "GOG Galaxy", url: URL(string: "https://webinstallers.gog-statics.com/download/GOG_Galaxy_2.0.exe")!,
              fileName: "GOG_Galaxy_2.0.exe", installedMarker: "Program Files (x86)/GOG Galaxy/GalaxyClient.exe"),
        .init(name: "Battle.net", url: URL(string: "https://www.battle.net/download/getInstallerForGame?os=win&gameProgram=BATTLENET_APP&version=Live")!,
              fileName: "Battle.net-Setup.exe", installedMarker: "Program Files (x86)/Battle.net"),
        .init(name: "EA app", url: URL(string: "https://origin-a.akamaihd.net/EA-Desktop-Client-Download/installer-releases/EAappInstaller.exe")!,
              fileName: "EAappInstaller.exe", installedMarker: "Program Files/Electronic Arts/EA Desktop"),
        .init(name: "Ubisoft Connect", url: URL(string: "https://static3.cdn.ubi.com/orbit/launcher_installer/UbisoftConnectInstaller.exe")!,
              fileName: "UbisoftConnectInstaller.exe", installedMarker: "Program Files (x86)/Ubisoft/Ubisoft Game Launcher"),
    ]

    public func isInstalled(in b: Bottle) -> Bool {
        FileManager.default.fileExists(atPath: b.cDrive.appendingPathComponent(installedMarker).path)
    }

    /// Downloads the installer into the bottle and runs it (the vendor's own setup window appears).
    /// `status` gets "Downloading Steam… 42%" lines, then "Running Steam setup…".
    public func install(in b: Bottle, engine: Engine, status: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        let dir = b.ferryDir.appendingPathComponent("installers")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent(fileName)
        status("Downloading \(name)…")
        try await Downloader.fetch(url, to: dst) { f in status("Downloading \(name)… \(Int(f * 100))%") }
        status("Running \(name) setup… finish it in its own window")
        let args = b.programArgs(dst)
        let s = b.loadSettings()
        let r = try await Task.detached {
            try Layers.runProgram(args, bottle: b, engine: engine, settings: s, timeout: 3600)
        }.value
        if r.status != 0 && !isInstalled(in: b) {
            throw BottleError.failed(r.timedOut ? "\(name) setup was still open after an hour and was stopped." : "\(name) setup exited with \(r.status).")
        }
    }
}

/// One download with progress. URLSession's async download(from:) reports none, so a slow installer looked frozen.
final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {   // callbacks arrive serially
    private let dst: URL, progress: @Sendable (Double) -> Void
    private var cont: CheckedContinuation<Void, Error>?
    private var lastReport = -1

    private init(dst: URL, progress: @escaping @Sendable (Double) -> Void) { self.dst = dst; self.progress = progress }

    static func fetch(_ url: URL, to dst: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let d = Downloader(dst: dst, progress: progress)
        let session = URLSession(configuration: .default, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }   // a session retains its delegate until invalidated
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            d.cont = c
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
        guard e > 0 else { return }
        let pct = Int(Double(w) / Double(e) * 100)
        if pct != lastReport { lastReport = pct; progress(Double(w) / Double(e)) }   // one UI update per percent
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo tmp: URL) {
        // The temp file is deleted when this returns: move it now.
        let code = (t.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { resume(BottleError.failed("Download failed (HTTP \(code)).")); return }
        do {
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
            resume(nil)
        } catch { resume(error) }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        resume(error ?? BottleError.failed("The download ended without a file."))   // no-op if finish already resumed
    }

    private func resume(_ e: Error?) {
        guard let c = cont else { return }   // finish and complete both report; first one wins
        cont = nil
        if let e { c.resume(throwing: e) } else { c.resume() }
    }
}

public enum Winetricks {
    public static var tool: URL? {
        ["/opt/homebrew/bin/winetricks", "/usr/local/bin/winetricks"].map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Installs runtime packages (e.g. vcrun2022) into the bottle, unattended.
    public static func install(_ verbs: [String], in b: Bottle, engine: Engine) throws -> RunResult {
        guard let t = tool else { throw BottleError.failed("winetricks isn't installed (brew install winetricks).") }
        let p = Process()
        p.executableURL = t
        p.arguments = ["-q", "--unattended"] + verbs
        var env = engine.environment(for: b, settings: b.loadSettings())
        env["WINE"] = engine.wine.path
        env["WINESERVER"] = engine.wineserver.path
        env["PATH"] = engine.root.appendingPathComponent("bin").path + ":/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        // Big verbs (.NET) take a while under Rosetta; past 45 min something is stuck behind a dialog.
        let r = try runToCompletion(p, timeout: 45 * 60) { p.terminate(); engine.killBottle(b) }
        if r.timedOut { throw BottleError.failed("Installing \(verbs.joined(separator: ", ")) took over 45 minutes and was stopped.") }
        return r
    }
}
