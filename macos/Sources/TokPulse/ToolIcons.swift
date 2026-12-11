import AppKit
import SwiftUI
import TokPulseCore

/// Bundled vendor marks are available even when the matching client is not installed.
enum ToolIcons {
    private static let images: [ProviderFamily: NSImage] = Dictionary(uniqueKeysWithValues:
        ProviderFamily.allCases.compactMap { family in
            guard let image = load(family.rawValue) else { return nil }
            return (family, image)
        }
    )
    private static let darkImages: [ProviderFamily: NSImage] = [
        ProviderFamily.codex: load("codex-dark"),
        ProviderFamily.copilot: load("copilot-dark"),
    ].compactMapValues { $0 }

    private static func load(_ name: String) -> NSImage? {
        Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "ProviderIcons").flatMap(NSImage.init(contentsOf:))
    }

    static func image(for family: ProviderFamily, dark: Bool) -> NSImage? {
        if dark, let image = darkImages[family] { return image }
        return images[family]
    }
}

extension ClientKind {
    var family: ProviderFamily { self == .claudeCode || self == .claudeDesktop ? .claude : .codex }
}

struct ToolIcon: View {
    let family: ProviderFamily
    var size: CGFloat = 26
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if let icon = ToolIcons.image(for: family, dark: scheme == .dark) {
                Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "terminal").foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
