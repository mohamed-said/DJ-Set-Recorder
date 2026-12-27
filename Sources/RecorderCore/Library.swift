import Foundation

public enum Library {
    public static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/DJ Sets", isDirectory: true)

    public static func newFileURL(in dir: URL = folder, date: Date = Date()) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm"
        let base = f.string(from: date) + " Set"
        var url = dir.appendingPathComponent(base + ".wav"), n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) \(n).wav"); n += 1
        }
        return url
    }

    /// Space available right now, without counting on macOS purging caches.
    /// Measured on the drive that holds `dir`, even if `dir` doesn't exist yet or is a link.
    public static func freeBytes(at dir: URL = folder) -> Int64 {
        var existing = dir
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            existing.deleteLastPathComponent()
        }
        var s = statfs()
        guard statfs(existing.path, &s) == 0 else { return 0 }
        return Int64(s.f_bavail) * Int64(s.f_bsize)
    }
}
