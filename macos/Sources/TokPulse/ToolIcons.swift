import AppKit
import SwiftUI
import TokPulseCore

/// Official tool icons, read at runtime from the apps installed on this Mac (nothing is bundled or
/// redistributed). Falls back to a neutral monogram when the app is not installed.
enum ToolIcons {
    private static let bundleIds: [ProviderFamily: [String]] = [
        .claude: ["com.anthropic.claudefordesktop", "com.anthropic.claude"],
        .codex: ["com.openai.codex", "com.openai.chat"],
    ]
    private static var cache: [ProviderFamily: NSImage?] = [:]

    static func image(for family: ProviderFamily) -> NSImage? {
        if let c = cache[family] { return c }
        let ws = NSWorkspace.shared
        let img = bundleIds[family]?.lazy.compactMap { ws.urlForApplication(withBundleIdentifier: $0) }.first.map { ws.icon(forFile: $0.path) }
        cache[family] = img
        return img
    }
}

extension ClientKind {
    var family: ProviderFamily { self == .claudeCode || self == .claudeDesktop ? .claude : .codex }
}

/// Tool icon (Claude / Codex) with a monogram fallback.
struct ToolIcon: View {
    let family: ProviderFamily
    var size: CGFloat = 26
    var body: some View {
        if let img = ToolIcons.image(for: family) {
            Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(family == .claude ? Theme.coral : Color(.sRGB, white: 0.15))
                .overlay(Text(family == .claude ? "C" : ">_").font(.system(size: size * 0.42, weight: .bold, design: .rounded)).foregroundStyle(.white))
                .frame(width: size * 0.84, height: size * 0.84)
                .frame(width: size, height: size)
        }
    }
}
