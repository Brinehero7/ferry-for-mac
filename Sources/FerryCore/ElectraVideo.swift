import Foundation

/// Unreal's Electra media player (MP4 cutscenes, menu videos, in-world screens) on a Metal DirectX 12 layer.
///
/// Electra's default H.264/H.265 output path asks D3D12 for an NV12 texture, which Apple's D3DMetal could not create
/// (Metal stopped the game: "MTLTextureDescriptor has invalid pixelFormat (0)"). Mullion lists planar video formats
/// as supported, so here the old path is a safe default rather than a proven need. Its old output path copies
/// decoded frames through system memory instead. Ferry turns it on from the game's own user Engine.ini,
/// together with FERRY_MF_NV12, which makes Wine's decoder offer NV12, say it is not D3D-aware and hand out
/// its own 2D samples (patches/mf-nv12-switch.patch). Found on Poppy Playtime Chapter 5, 2026-12-09; same
/// route as MacGameVideoFix's Beast of Reincarnation.
public enum ElectraVideo {
    static let video = ["Electra.Win.H264UseOldOutputPath": "1", "Electra.Win.H265UseOldOutputPath": "1"]

    /// Unreal 5's PSO precaching: pipelines for an area are built on background threads while it loads, and an
    /// object is not drawn until its pipeline is ready, so the frame never waits on a Metal pipeline compile (up to
    /// ~1.5 s each, the first-visit stutter). Ferry's own pipeline cache covers areas already visited.
    static let precache = ["r.PSOPrecaching": "1", "r.PSOPrecache.Components": "1", "r.PSOPrecache.Resources": "1",
                           "r.PSOPrecache.ProxyCreationWhenPSOReady": "1"]

    /// The pipeline list the developers ship (Content/PipelineCaches/<platform>/*.stable.upipelinecache): built in
    /// full at startup in Fast mode with no time cap, and not cut down to global shaders because precaching is on
    /// (meanings from the cvar help text in the game, UE 5). Ferry's own cache records every pipeline as it is
    /// built, so later launches get the whole set back in a second or two (PsoCache replay).
    static let shipped = ["r.ShaderPipelineCache.Enabled": "1", "r.ShaderPipelineCache.StartupMode": "1",
                          "r.ShaderPipelineCache.MaxPrecompileTime": "0",
                          "r.ShaderPipelineCache.GlobalShadersOnlyWhenPSOPrecaching": "0"]

    public static let settings = video.merging(precache) { a, _ in a }.merging(shipped) { a, _ in a }

    /// Unreal project folders in a game folder (and one level below): folders holding Binaries/Win64.
    static func unrealProjects(in folder: URL) -> [String] {
        let fm = FileManager.default
        var dirs = [folder]
        dirs += ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.hasDirectoryPath }
        var names = Set<String>()
        for d in dirs {
            for n in (try? fm.contentsOfDirectory(atPath: d.path)) ?? []
            where n != "Engine" && fm.fileExists(atPath: d.appendingPathComponent(n).appendingPathComponent("Binaries/Win64").path) {
                names.insert(n)
            }
        }
        return names.sorted()
    }

    /// `text` with every key of `settings` present under [SystemSettings]; everything else kept as it was.
    static func merged(_ text: String, settings: [String: String] = settings) -> String {
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let header = "[SystemSettings]"
        var start = lines.firstIndex { $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(header) == .orderedSame }
        if start == nil {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("") }
            lines.append(header); start = lines.count - 1
        }
        var end = start! + 1
        while end < lines.count, !lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("[") { end += 1 }
        for (k, v) in settings.sorted(by: { $0.key < $1.key }) {
            let entry = "\(k)=\(v)"
            if let i = (start! + 1 ..< end).first(where: {
                lines[$0].split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(k) == .orderedSame } ?? false
            }) {
                lines[i] = entry
            } else {
                var at = end
                while at > start! + 1, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
                lines.insert(entry, at: at); end += 1
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Written before every launch: some Unreal games rewrite their config folder on exit.
    public static func ensure(_ game: Game, bottle b: Bottle, settings: [String: String] = settings) {
        let fm = FileManager.default
        let users = b.cDrive.appendingPathComponent("users")
        let people = ((try? fm.contentsOfDirectory(atPath: users.path)) ?? []).filter { $0 != "Public" && !$0.hasPrefix(".") }
        for person in people {
            for project in unrealProjects(in: game.folder) {
                let config = users.appendingPathComponent(person).appendingPathComponent("AppData/Local")
                    .appendingPathComponent(project).appendingPathComponent("Saved/Config")
                for platform in ["Windows", "WindowsNoEditor"] {
                    let dir = config.appendingPathComponent(platform)
                    // UE5 reads Windows, UE4 WindowsNoEditor: write both, so a first launch of either is covered
                    // (the folder the engine does not read stays unused). UE4 ignores the UE5-only settings.
                    let file = dir.appendingPathComponent("Engine.ini")
                    let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                    let new = merged(old, settings: settings)
                    guard new != old else { continue }
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? new.write(to: file, atomically: true, encoding: .utf8)
                }
            }
        }
    }
}
