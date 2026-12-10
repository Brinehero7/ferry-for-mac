import Foundation

/// Finds anti-cheat in a game folder before launch, so a game that can't work says why instead of failing silently.
public enum AntiCheat {
    public enum Severity: String, Codable, Sendable { case blocks, onlineOnly }

    public struct Finding: Codable, Equatable, Hashable, Sendable {
        public var name: String
        public var severity: Severity
        public var file: String
        public var note: String
    }

    // (marker in lowercased file name, product, severity, note)
    static let markers: [(String, String, Severity, String)] = [
        ("vgk.sys", "Riot Vanguard", .blocks, "Kernel driver. Cannot run under Wine on a Mac."),
        ("vgc.exe", "Riot Vanguard", .blocks, "Kernel driver. Cannot run under Wine on a Mac."),
        ("bedaisy.sys", "BattlEye", .blocks, "BattlEye's kernel driver. Online play will refuse to start."),
        ("beservice", "BattlEye", .onlineOnly, "Online modes usually refuse; offline modes may work."),
        ("easyanticheat.sys", "Easy Anti-Cheat", .blocks, "EAC kernel driver. Online play will refuse to start."),
        ("easyanticheat", "Easy Anti-Cheat", .onlineOnly, "EAC has no Mac Wine runtime; online modes usually refuse."),
        ("eac_launcher", "Easy Anti-Cheat", .onlineOnly, "EAC has no Mac Wine runtime; online modes usually refuse."),
        ("gameguard", "nProtect GameGuard", .blocks, "Kernel-level; does not run under Wine."),
        ("xigncode", "XIGNCODE3", .blocks, "Kernel-level; does not run under Wine."),
        ("ricochet", "Ricochet", .blocks, "Kernel driver (Call of Duty). Cannot run under Wine."),
        ("faceit", "FACEIT", .blocks, "Kernel driver. Cannot run under Wine."),
        ("mhyprot", "mhyprot", .blocks, "Kernel driver. Cannot run under Wine."),
        ("pnkbstr", "PunkBuster", .onlineOnly, "Online servers that require PunkBuster will kick you."),
    ]

    public static func scan(_ folder: URL) -> [Finding] {
        guard let en = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var found: [String: Finding] = [:]
        let base = folder.pathComponents.count
        for case let u as URL in en {
            if u.pathComponents.count - base > 6 { en.skipDescendants(); continue }
            let n = u.lastPathComponent.lowercased()
            // Only binaries: asset names like "ricochet.wav" must not count.
            guard ["sys", "exe", "dll"].contains(u.pathExtension.lowercased()) else { continue }
            for (m, product, sev, note) in markers where n.contains(m) {
                // keep the most severe finding per product
                if found[product]?.severity != .blocks {
                    found[product] = Finding(name: product, severity: sev, file: u.path.replacingOccurrences(of: folder.path + "/", with: ""), note: note)
                }
                break
            }
        }
        return found.values.sorted { ($0.severity == .blocks ? 0 : 1, $0.name) < ($1.severity == .blocks ? 0 : 1, $1.name) }
    }
}
