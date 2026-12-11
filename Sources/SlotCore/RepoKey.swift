public enum RepoKey {
    // FNV-1a 64-bit of mainRoot UTF-8 bytes
    public static func make(mainRoot: String) -> String {
        let basename = mainRoot.split(separator: "/").last.map(String.init) ?? mainRoot
        let hash = fnv1a64(mainRoot.utf8)
        let hex = String(hash, radix: 16, uppercase: false)
        // Zero-pad to 16 hex digits, then take the last 6 chars
        let padded = String(repeating: "0", count: max(0, 16 - hex.count)) + hex
        let suffix = String(padded.suffix(6))
        return "\(basename)-\(suffix)"
    }

    private static func fnv1a64(_ bytes: String.UTF8View) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}
