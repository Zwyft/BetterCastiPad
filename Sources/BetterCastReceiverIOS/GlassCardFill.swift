#if canImport(UIKit)
import SwiftUI

/// Background fill for the rounded "glass" cards.
///
/// `.ultraThinMaterial` is iOS 15 and newer. The iOS 14 build (old, jailbroken iPads) gets a
/// translucent white instead, so the card still separates from the video behind it.
struct GlassCardFill: View {
    var cornerRadius: CGFloat = 20

    var body: some View {
        if #available(iOS 15.0, *) {
            shape.fill(.ultraThinMaterial)
        } else {
            shape.fill(Color.white.opacity(0.12))
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }
}
#endif
