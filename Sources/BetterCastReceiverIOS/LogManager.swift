#if canImport(UIKit)
import Foundation

class LogManager {
    static let shared = LogManager()

    /// Built once. Creating a DateFormatter per line is expensive, and the receiver logs
    /// from the network queue, the decoder callback and the main thread.
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()
    private let formatterLock = NSLock()

    func log(_ message: String) {
        formatterLock.lock()
        let timestamp = formatter.string(from: Date())
        formatterLock.unlock()
        // NSLog writes to the system log, so the timing and geometry lines can be read back
        // from the device without an Xcode session attached.
        NSLog("BetterCast [%@] %@", timestamp, message)
    }
}
#endif
