import Foundation

/// Logt naar stdout én naar ~/Library/Application Support/Praktijk Beller en Deurbel/app.log
/// (alleen leesbaar voor de gebruiker). Roteert bij 1 MB, ook terwijl de app
/// draait — de app staat weken aan, dus enkel bij het opstarten roteren volstaat niet.
enum Log {
    static let directory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Praktijk Beller en Deurbel", isDirectory: true)
    static let file = directory.appendingPathComponent("app.log")

    private static let queue = DispatchQueue(label: "deurbel.log")
    private static var handle: FileHandle?
    private static let maxSize: UInt64 = 1_000_000
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func info(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        print(message)
        queue.async { write(line) }
    }

    private static func write(_ line: String) {
        if handle == nil { open() }
        guard let h = handle else { return }
        if (try? h.seekToEnd()) ?? 0 > maxSize { rotate() }
        try? handle?.write(contentsOf: Data(line.utf8))
    }

    private static func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: file.path) {
            fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
    }

    private static func rotate() {
        try? handle?.close()
        handle = nil
        let old = directory.appendingPathComponent("app.log.old")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: file, to: old)
        open()
    }
}
