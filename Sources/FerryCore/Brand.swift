import Foundation

/// The name this build goes by, and every per-user folder named after it. Ferry for Mac is the public build of
/// Ferry: it keeps its own bottles, logs, caches and layer copies, so it never shares state with a Ferry install
/// on the same Mac.
public enum Brand {
    public static let name = "Ferry for Mac"
    public static let bundleID = "com.treadle.ferryformac"
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    public static var supportDir: URL { home.appendingPathComponent("Library/Application Support/\(name)", isDirectory: true) }
    public static var logsDir: URL { home.appendingPathComponent("Library/Logs/\(name)", isDirectory: true) }
    public static var cachesDir: URL { home.appendingPathComponent("Library/Caches/\(name)", isDirectory: true) }
}
