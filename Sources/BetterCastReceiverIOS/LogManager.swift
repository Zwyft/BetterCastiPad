#if canImport(UIKit)
import Foundation

/// Writes every log line to the system log and to a file in the app's Documents folder.
///
/// The system log can drop lines that arrive in a burst at launch, and the launch lines
/// are exactly the ones that show how the app is laid out. The file keeps them.
class LogManager {
    static let shared = LogManager()

    private let queue = DispatchQueue(label: "com.bettercast.receiver.log")
    private let fileURL: URL? = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask).first?
        .appendingPathComponent("bettercast.log")

    /// Keep the file small: it only ever holds the newest part of the log.
    private let maxBytes = 1_000_000
    private let keepBytes = 200_000

    func log(_ message: String) {
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        // NSLog as well as the file: timing lines can be read back without an Xcode session.
        NSLog("BetterCast [%@] %@", timestamp, message)
        append("\(timestamp) \(message)")
    }

    private func append(_ line: String) {
        guard let url = fileURL, let data = (line + "\n").data(using: .utf8) else { return }
        queue.async {
            // A tool that launches the app outside its sandbox can point Documents at a
            // folder that does not exist yet.
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url, options: .atomic)
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            guard size > self.maxBytes else { return }
            let contents = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let tail = String(contents.suffix(self.keepBytes))
            try? tail.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
#endif
