import Foundation

/// "1.2 GB used · 48 GB free on this iPhone".
func downloadStorageSummary(used: UInt64, free: UInt64) -> String {
    let usedText = ByteCountFormatter.string(fromByteCount: Int64(used), countStyle: .file)
    let freeText = ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file)
    return "\(usedText) used · \(freeText) free on this iPhone"
}

/// How much of the phone's free-plus-downloaded space the downloads take, for the thin bar.
func downloadCapacityFraction(used: UInt64, free: UInt64) -> Double {
    let total = Double(used) + Double(free)
    guard total > 0 else { return 0 }
    return min(1, max(0, Double(used) / total))
}
