import ParalaXSwiftUI
import SwiftUI

// Rules-only pieces of the design board (Main.dc.html), written once here: the kit has no component for them.

/// An 8 pt status dot.
struct StatusDot: View {
    var color: Color = ParalaXTheme.success

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
    }
}

/// A pill badge: 11 pt semibold text on a tinted capsule ("Supprimé", "Actuelle", sidebar counts).
struct CapsuleBadge: View {
    let text: String
    var foreground: Color = ParalaXTheme.text
    var background: Color = ParalaXTheme.track

    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).monospacedDigit()
            .padding(.horizontal, 7).padding(.vertical, 1)
            .foregroundStyle(foreground).background(background, in: Capsule())
    }
}

/// Inspector section title: 11 pt semibold, uppercase, tracked.
struct SectionHeader: View {
    let text: String

    init(_ text: LocalizedStringResource) { self.text = String(localized: text) }

    var body: some View {
        Text(text.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.66)
            .foregroundStyle(ParalaXTheme.header).accessibilityAddTraits(.isHeader)
    }
}
