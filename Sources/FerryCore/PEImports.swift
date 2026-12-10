import Foundation

/// Reads the DLL names a Windows executable imports (normal + delay-load tables).
public enum PEImports {
    public struct Info: Equatable {
        public var is64Bit: Bool
        public var imports: Set<String>   // lowercased, e.g. "d3d11.dll"
    }

    public static func read(_ url: URL) -> Info? {
        // Mapped, not read: a 300 MB Unreal exe keeps its import table past .text, and only the pages touched load.
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return parse(data)
    }

    public static func parse(_ d: Data) -> Info? {
        let s = d.startIndex, count = d.count
        func byte(_ o: Int) -> Int { Int(d[s + o]) }
        func u16(_ o: Int) -> Int? { o >= 0 && o + 2 <= count ? byte(o) | byte(o+1) << 8 : nil }
        func u32(_ o: Int) -> Int? {
            guard o >= 0, o + 4 <= count else { return nil }
            return byte(o) | byte(o+1) << 8 | byte(o+2) << 16 | byte(o+3) << 24
        }
        guard count > 0x40, byte(0) == 0x4D, byte(1) == 0x5A, let pe = u32(0x3C),
              u32(pe) == 0x0000_4550, let nsec = u16(pe + 6), let optSize = u16(pe + 20) else { return nil }
        let opt = pe + 24
        guard let magic = u16(opt) else { return nil }
        let is64 = magic == 0x20B
        guard is64 || magic == 0x10B else { return nil }
        let dirs = opt + (is64 ? 112 : 96)
        let nDirs = u32(opt + (is64 ? 108 : 92)) ?? 0   // NumberOfRvaAndSizes: tiny headers omit the delay-import slot
        let secTable = opt + optSize

        func offset(ofRVA rva: Int) -> Int? {
            for i in 0..<nsec {
                let s = secTable + i * 40
                guard let vsize = u32(s + 8), let va = u32(s + 12), let rawSize = u32(s + 16), let raw = u32(s + 20) else { return nil }
                if rva >= va && rva < va + max(vsize, rawSize) { return rva - va + raw }
            }
            return nil
        }
        func cString(atRVA rva: Int) -> String? {
            guard let o = offset(ofRVA: rva), o >= 0, o < count else { return nil }
            var e = o
            while e < count && d[s + e] != 0 && e - o < 256 { e += 1 }
            return String(bytes: d[(s + o)..<(s + e)], encoding: .ascii)
        }

        var names = Set<String>()
        // Directory 1: imports (20-byte descriptors, name RVA at +12). Directory 13: delay imports (32 bytes, name at +4).
        for (dir, stride, nameAt) in [(1, 20, 12), (13, 32, 4)] {
            guard dir < nDirs, dirs + dir * 8 + 8 <= secTable,
                  let rva = u32(dirs + dir * 8), rva != 0, var o = offset(ofRVA: rva) else { continue }
            for _ in 0..<4096 {
                guard let nameRVA = u32(o + nameAt), nameRVA != 0 else { break }
                if let n = cString(atRVA: nameRVA) { names.insert(n.lowercased()) }
                o += stride
            }
        }
        return Info(is64Bit: is64, imports: names)
    }
}
