import Foundation

/// Which x86 extensions Rosetta shows a game.
///
/// Ferry asks Rosetta to advertise AVX/AVX2 (Engine.environment), because some games refuse to start without it.
/// Bink 2 picks its AVX path when CPUID offers it, and under Rosetta that path decodes every frame to black:
/// Poppy Playtime Chapter 5 (UE5, BinkMediaPlayer) showed its Mob logo and title videos as black with AVX
/// advertised, and played both with it hidden (measured 2026-12-08 on Apple's D3DMetal in Ferry, cache on and off alike; not yet measured on Mullion).
/// So a game that ships Bink 2 runs with AVX hidden unless the player says otherwise (`ferry avx`).
public enum CPUFeatures {
    /// Bink 2 movies (.bk2) or Bink 2 DLLs anywhere under the game folder. Stops at the first hit and after
    /// `limit` entries, so a huge install costs a bounded walk.
    public static func shipsBink2(_ folder: URL, limit: Int = 50_000) -> Bool {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return false }
        var n = 0
        for case let u as URL in e {
            n += 1; if n > limit { return false }
            let name = u.lastPathComponent.lowercased()
            if name.hasSuffix(".bk2") || name.hasPrefix("bink2w") { return true }
        }
        return false
    }

    /// Whether Wine's H.264 decoder offers NV12 (patches/mf-nv12-switch.patch). CrossOver hides it on macOS (CW HACK
    /// 26265), and Unreal's Electra media player accepts nothing else: Poppy Playtime Chapter 5's New Game intro
    /// (an .mp4) stayed black with no sound, the trace showing only "Skipping NV12 output format". Other engines keep
    /// CrossOver's choice, whose reason isn't published.
    public static func offerNV12(_ game: Game) -> Bool { game.engine == .unreal }

    /// Whether Rosetta advertises AVX to this game: the player's choice, else off for Bink 2 games, else on.
    public static func advertiseAVX(_ game: Game, _ gs: GameSettings) -> Bool {
        gs.avx ?? !shipsBink2(game.folder)
    }
}
