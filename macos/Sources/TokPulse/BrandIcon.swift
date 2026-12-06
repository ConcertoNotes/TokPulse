import AppKit
import SwiftUI

/// Product logo (public/logo.png → Resources/logo-mark.png via scripts/make-brand-assets.swift).
enum BrandLogo {
    static let image: NSImage = {
        if let url = Bundle.module.url(forResource: "logo-mark", withExtension: "png"), let img = NSImage(contentsOf: url) { return img }
        return NSImage(size: NSSize(width: 1, height: 1))
    }()

    /// 18 × 18 pt colored menu bar image (not a template: the logo is the brand).
    static func menuBarImage() -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: NSRect(x: 0, y: -1, width: 20, height: 20), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        img.isTemplate = false
        return img
    }
}

/// Logo on a soft white rounded tile (panel header / settings).
struct LogoTile: View {
    var size: CGFloat = 40
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(scheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.9))
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            Image(nsImage: BrandLogo.image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .padding(size * 0.1)
        }
        .frame(width: size, height: size)
    }
}
