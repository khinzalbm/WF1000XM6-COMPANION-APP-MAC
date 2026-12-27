import Foundation

public enum Log {
    public static let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Codecast.log")
    private static let queue = DispatchQueue(label: "codecast.log", qos: .utility)
    private static let handle: FileHandle? = {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 5_000_000 || !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }()
    public static func write(_ text: String) {
        let now = Date()
        queue.async {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            try? handle?.write(contentsOf: Data("\(f.string(from: now)) \(text)\n".utf8))
        }
    }
    public static func flush() { queue.sync {} }
}
