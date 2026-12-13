#if canImport(UIKit)
import UIKit

/// Settings and the Setup Guide for iOS 14.
///
/// The SwiftUI screens need iOS 15 (SwiftUI crashes while laying out `SettingsView` on 14),
/// and a hand-built UIKit screen came out rotated: that screen was laid out against the
/// window, which is not the space the app draws in on this iPad. A `UIAlertController` is
/// laid out and rotated by the system, so it is always upright and always readable.
enum LegacySettingsAlerts {

    /// Delay before showing a follow-up alert. The first one is still going away.
    private static let followUpDelay: TimeInterval = 0.35

    // MARK: - Settings

    static func presentSettings(from connect: ViewController) {
        let alert = UIAlertController(title: "Settings", message: nil, preferredStyle: .alert)

        alert.addAction(UIAlertAction(title: "Device Name", style: .default) { _ in
            afterDismiss { presentDeviceName(from: connect) }
        })
        alert.addAction(UIAlertAction(title: "Aspect: \(connect.currentAspectFill ? "Fill" : "Fit")",
                                      style: .default) { _ in
            connect.applyAspectFill(!connect.currentAspectFill)
        })
        alert.addAction(UIAlertAction(title: "Input: \(connect.currentCursorMode ? "Cursor" : "Touch")",
                                      style: .default) { _ in
            connect.applyCursorMode(!connect.currentCursorMode)
        })
        alert.addAction(UIAlertAction(title: "Audio: \(connect.currentAudioEnabled ? "On" : "Off")",
                                      style: .default) { _ in
            connect.applyAudioEnabled(!connect.currentAudioEnabled)
        })
        alert.addAction(UIAlertAction(title: "Setup Guide", style: .default) { _ in
            afterDismiss { presentGuide(from: connect) }
        })
        alert.addAction(UIAlertAction(title: "About BetterCast", style: .default) { _ in
            open("https://bettercast.online")
        })
        alert.addAction(UIAlertAction(title: "Report an Issue", style: .default) { _ in
            open("https://github.com/StephenLovino/BetterCast/issues")
        })
        alert.addAction(UIAlertAction(title: "Hide Settings Button", style: .destructive) { _ in
            connect.hideSettingsButtonFromSibling()
        })
        alert.addAction(UIAlertAction(title: "Disconnect", style: .destructive) { _ in
            connect.disconnectAndRestore()
        })
        alert.addAction(UIAlertAction(title: "Close", style: .cancel))

        present(alert, from: connect)
    }

    private static func presentDeviceName(from connect: ViewController) {
        let alert = UIAlertController(title: "Device Name",
                                      message: "Shown to the Mac app. Restart the app to advertise the new name.",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.text = connect.currentDeviceName
            field.placeholder = "Device name"
            field.autocapitalizationType = .words
            field.autocorrectionType = .no
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Save", style: .default) { _ in
            let name = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                connect.commitDeviceName(name)
            }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        present(alert, from: connect)
    }

    // MARK: - Setup Guide

    static func presentGuide(from connect: ViewController) {
        let steps = """
        1. Install BetterCast Sender on your Mac and open it.

        2. Connect the Mac and this device to the same Wi-Fi network.

        3. Pick this device in the Mac app. This screen becomes your extra display.
        """

        let alert = UIAlertController(title: "Setup Guide", message: steps, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Download Sender", style: .default) { _ in
            open("https://bettercast.online/#install")
        })
        alert.addAction(UIAlertAction(title: "Close", style: .cancel))
        present(alert, from: connect)
    }

    // MARK: - Presentation

    /// Shows an alert, turned to match the app.
    ///
    /// On this iPad the app draws in landscape (view 1366x1024) while an alert is laid out
    /// in the scene's portrait space and arrives sideways. Rotating it keeps it readable.
    private static func present(_ alert: UIAlertController, from host: UIViewController) {
        host.present(alert, animated: true) {
            let landscape = host.view.bounds.width > host.view.bounds.height
            guard landscape else { return }
            alert.view.transform = CGAffineTransform(rotationAngle: .pi / 2)
        }
    }

    // MARK: - Helpers

    private static func afterDismiss(_ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + followUpDelay, execute: work)
    }

    private static func open(_ string: String) {
        if let url = URL(string: string) {
            UIApplication.shared.open(url)
        }
    }
}
#endif
