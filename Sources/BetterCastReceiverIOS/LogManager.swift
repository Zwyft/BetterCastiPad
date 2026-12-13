#if canImport(UIKit)
import Foundation

class LogManager {
    static let shared = LogManager()
    
    func log(_ message: String) {
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        // NSLog as well as print: NSLog goes to the system log, so the timing lines can be
        // read back from the device without an Xcode session attached.
        NSLog("BetterCast [%@] %@", timestamp, message)
    }
}
#endif

