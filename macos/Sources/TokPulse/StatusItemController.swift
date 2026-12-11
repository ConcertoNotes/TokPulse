import AppKit
import SwiftUI
import Observation
import TokPulseCore

/// Borderless, non-activating floating panel. Never activates the app; becomes key only when
/// the user clicks inside it (so Esc works) — hovering never takes keyboard focus.
final class HealthPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        if #available(macOS 26.0, *) {
            // The glass already defines the rounded edge. A window shadow adds a rectangular
            // outline around its backdrop on some backgrounds.
            hasShadow = false
        } else {
            hasShadow = true
        }
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        becomesKeyOnlyIfNeeded = false   // a click inside makes it key (Esc); hover alone never does
    }

    override func cancelOperation(_ sender: Any?) { onEscape?() }
    var onEscape: (() -> Void)?
}

/// Tracking view placed over the panel content to detect mouse enter/exit without any global
/// mouse monitoring (no Accessibility permission needed).
final class TrackingContainer: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

@MainActor
final class StatusItemController: NSObject {
    private let engine: MonitorEngine
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let dot = NSView()
    private var buttonTracking: NSTrackingArea?
    private var panel: HealthPanel?
    private var container: TrackingContainer?
    private var openTimer: Timer?
    private var closeTimer: Timer?
    /// Debug/screenshot only (TOKPULSE_STICKY): keep the panel open when the mouse leaves.
    private var sticky = false
    private var suppressHoverUntilExit = false
    private var outsideClickMonitor: Any?
    private var keyMonitor: Any?
    private var lastHealth: HealthLevel?
    let openSettings: () -> Void
    private let checkForUpdates: () -> Void

    init(engine: MonitorEngine, openSettings: @escaping () -> Void, checkForUpdates: @escaping () -> Void) {
        self.engine = engine
        self.openSettings = openSettings
        self.checkForUpdates = checkForUpdates
        super.init()
        setupButton()
        observeHealth()
        // Pay SwiftUI / Charts first-use cost off-screen once, so the first hover opens in < 150 ms.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.prewarm() }
        if ProcessInfo.processInfo.environment["TOKPULSE_DEBUG"] != nil {
            // NSTrackingArea delivers exactly these selectors to its owner.
            NSLog("TokPulse tracking selectors: mouseEntered:=%d mouseExited:=%d",
                  responds(to: Selector(("mouseEntered:"))) ? 1 : 0, responds(to: Selector(("mouseExited:"))) ? 1 : 0)
        }
    }

    // MARK: menu bar button

    private func setupButton() {
        guard let button = statusItem.button else { return }
        button.image = BrandLogo.menuBarImage()
        button.imagePosition = .imageLeading
        button.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        button.target = self
        button.action = #selector(buttonClicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityLabel("TOKPULSE 健康面板")

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.borderWidth = 0.8
        dot.layer?.borderColor = NSColor.windowBackgroundColor.withAlphaComponent(0.9).cgColor
        // Health dot sits on the bottom-right of the logo (logo is the leading 20 pt of the button).
        dot.frame = NSRect(x: 15, y: 2, width: 6, height: 6)
        dot.autoresizingMask = [.maxXMargin, .maxYMargin]
        button.addSubview(dot)
        applyHealth(engine.snapshot?.health ?? .unknown)
        applyTitle()

        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        button.addTrackingArea(area)
        buttonTracking = area
    }

    private func observeHealth() {
        withObservationTracking { _ = engine.snapshot; _ = engine.settings.menuBarShowsTokens } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.applyHealth(self.engine.snapshot?.health ?? .unknown)
                self.applyTitle()
                self.observeHealth()
            }
        }
    }

    /// Short "13.1M" (today, Claude + Codex) next to the logo — optional, never a long number.
    private func applyTitle() {
        guard let button = statusItem.button else { return }
        var title = ""
        if engine.settings.menuBarShowsTokens, let s = engine.snapshot {
            let total = s.todayTokens ?? (s.claude.usage.today.total + s.codex.usage.today.total)
            title = " " + Fmt.tokens(total)
        }
        if button.title != title { button.title = title }
    }

    /// Low-frequency state change: a single short crossfade, no continuous animation.
    private func applyHealth(_ h: HealthLevel) {
        guard h != lastHealth else { return }
        lastHealth = h
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            dot.animator().alphaValue = 0.2
        } completionHandler: { [weak self] in
            guard let self else { return }
            self.dot.layer?.backgroundColor = Theme.nsColor(h).cgColor
            NSAnimationContext.runAnimationGroup { $0.duration = 0.35; self.dot.animator().alphaValue = 1 }
        }
        statusItem.button?.toolTip = engine.snapshot?.healthReason.map { "TOKPULSE · \($0)" } ?? "TOKPULSE"
    }

    // MARK: hover logic (NSTrackingArea only)

    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) {
        closeTimer?.invalidate()
        guard !suppressHoverUntilExit, panel?.isVisible != true else { return }
        openTimer?.invalidate()
        openTimer = Timer.scheduledTimer(withTimeInterval: Double(engine.settings.hoverOpenDelayMs) / 1000, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.showPanel() }
        }
    }

    @objc(mouseExited:) func mouseExited(with event: NSEvent) {
        openTimer?.invalidate()
        suppressHoverUntilExit = false
        scheduleClose()
    }

    private func scheduleClose() {
        guard !sticky, panel?.isVisible == true else { return }
        closeTimer?.invalidate()
        closeTimer = Timer.scheduledTimer(withTimeInterval: Double(engine.settings.hoverCloseDelayMs) / 1000, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.sticky else { return }
                if self.mouseIsOverIconOrPanel() { return }   // moving from the icon down into the panel keeps it open
                self.hidePanel()
            }
        }
    }

    private func mouseIsOverIconOrPanel() -> Bool {
        let p = NSEvent.mouseLocation
        if let panel, panel.isVisible, panel.frame.insetBy(dx: -2, dy: -2).contains(p) { return true }
        if let b = statusItem.button, let w = b.window {
            let r = w.convertToScreen(b.convert(b.bounds, to: nil))
            // Include the small gap between the menu bar and the panel.
            if r.insetBy(dx: -2, dy: -10).contains(p) { return true }
        }
        return false
    }

    private func prewarm() {
        guard panel?.isVisible != true else { return }
        let warm = NSHostingView(rootView: PanelRootView(engine: engine, onSizeChange: { _ in }, openSettings: {}, maxHeight: maxPanelHeight))
        warm.frame = NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 600)
        warm.layoutSubtreeIfNeeded()
        _ = warm.fittingSize
    }

    // MARK: click / pin

    @objc private func buttonClicked() {
        openTimer?.invalidate()
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu(); return
        }
        // Click = open immediately / close. Leaving the icon + panel always closes it.
        if panel?.isVisible == true {
            suppressHoverUntilExit = true
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showContextMenu() {
        let m = NSMenu()
        m.addItem(withTitle: "设置…", action: #selector(menuSettings), keyEquivalent: ",").target = self
        m.addItem(withTitle: "立即刷新", action: #selector(menuRefresh), keyEquivalent: "r").target = self
        m.addItem(withTitle: "检查更新…", action: #selector(menuUpdate), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "退出 TOKPULSE", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = m
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }
    @objc private func menuSettings() { openSettings() }
    @objc private func menuRefresh() { engine.manualRefresh() }
    @objc private func menuUpdate() { hidePanel(); checkForUpdates() }

    // MARK: panel

    func showPanel(sticky: Bool = false) {
        self.sticky = sticky
        closeTimer?.invalidate()
        let p = panel ?? makePanel()
        panel = p
        if !p.isVisible {
            let t0 = CFAbsoluteTimeGetCurrent()
            engine.panelWillOpen()
            installContent(in: p)
            p.contentView?.layoutSubtreeIfNeeded()
            if ProcessInfo.processInfo.environment["TOKPULSE_PERF"] != nil {
                NSLog("TOKPULSE_PERF panel_open_ms=%.1f", (CFAbsoluteTimeGetCurrent() - t0) * 1000)
            }
            position(p)
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.14; p.animator().alphaValue = 1 }
            startOutsideClickMonitor()
            startKeyMonitor()
        }
    }

    func hidePanel() {
        guard let p = panel else { return }
        closeTimer?.invalidate()
        sticky = false
        stopMonitors()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; p.animator().alphaValue = 0 }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, let p = self.panel, p.alphaValue == 0 else { return }
                p.orderOut(nil)
                // Release the whole SwiftUI tree (charts, timelines) while hidden.
                p.contentView = nil
                self.container = nil
                self.engine.panelDidClose()
            }
        })
    }

    private func makePanel() -> HealthPanel {
        let p = HealthPanel()
        p.onEscape = { [weak self] in self?.hidePanel() }
        return p
    }

    private func installContent(in p: HealthPanel) {
        let root = PanelRootView(engine: engine, onSizeChange: { _ in },
                                 openSettings: { [weak self] in self?.hidePanel(); self?.openSettings() },
                                 maxHeight: maxPanelHeight)
        let hosting = SizingHostingView(rootView: root)
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.onSizeChange = { [weak self] size in self?.resize(to: size) }
        // Measure with the real width; cap to the screen so a bad measurement never pushes the panel off-screen.
        hosting.frame = NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 10)
        let fitting = hosting.fittingSize
        let size = NSSize(width: Theme.panelWidth, height: min(maxPanelHeight, max(120, fitting.height)))

        let tracking = TrackingContainer(frame: NSRect(origin: .zero, size: size))
        tracking.onEnter = { [weak self] in self?.closeTimer?.invalidate() }
        tracking.onExit = { [weak self] in self?.scheduleClose() }
        let glass: NSView
        if #available(macOS 26.0, *) {
            // Clip the entire surface as SwiftUI switches pages and the glass resizes.
            tracking.wantsLayer = true
            tracking.layer?.cornerRadius = Theme.corner
            tracking.layer?.cornerCurve = .continuous
            tracking.layer?.masksToBounds = true

            let g = NSGlassEffectView(frame: tracking.bounds)
            g.cornerRadius = Theme.corner
            g.style = .regular                     // frosted enough that windows behind never hurt legibility
            g.contentView = hosting
            glass = g
        } else {
            let v = NSVisualEffectView(frame: tracking.bounds)
            v.material = .popover
            v.blendingMode = .behindWindow
            v.state = .active
            v.wantsLayer = true
            v.layer?.cornerRadius = Theme.corner
            v.layer?.masksToBounds = true
            hosting.frame = v.bounds
            hosting.autoresizingMask = [.width, .height]
            v.addSubview(hosting)
            glass = v
        }
        glass.autoresizingMask = [.width, .height]
        tracking.addSubview(glass)
        p.contentView = tracking
        p.setContentSize(size)
        container = tracking
    }

    private var maxPanelHeight: CGFloat {
        let visible = (statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        return min(visible - 16, 620)   // compact: never covers most of the screen
    }

    private func resize(to size: CGSize) {
        guard let p = panel, p.contentView != nil, size.height > 1 else { return }
        if ProcessInfo.processInfo.environment["TOKPULSE_DEBUG"] != nil { NSLog("TokPulse resize to %@", NSStringFromSize(size)) }
        let h = min(maxPanelHeight, max(120, ceil(size.height)))
        guard abs(p.frame.height - h) > 0.5 else { return }
        p.setContentSize(NSSize(width: Theme.panelWidth, height: h))
        position(p)   // re-anchor the top edge under the menu bar icon
    }

    /// Below the status item on the screen that hosts it (multi-display aware).
    private func position(_ p: NSPanel) {
        guard let b = statusItem.button, let w = b.window else { return }
        let iconRect = w.convertToScreen(b.convert(b.bounds, to: nil))
        let screen = w.screen ?? NSScreen.screens.first { $0.frame.contains(iconRect.origin) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        var x = iconRect.midX - p.frame.width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - p.frame.width - 8)
        let top = min(iconRect.minY, visible.maxY) - 6
        p.setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 8, top - p.frame.height)))
    }

    // MARK: outside clicks / Esc

    private func startOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        // Global mouse-down monitoring does not require Accessibility permission.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.sticky else { return }
                if !self.mouseIsOverIconOrPanel() { self.hidePanel() }
            }
        }
    }

    private func startKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { Task { @MainActor in self?.hidePanel() }; return nil }
            return e
        }
    }

    private func stopMonitors() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }
}


/// Reports SwiftUI's ideal size whenever the content changes so the panel can grow/shrink
/// with its content (height is content-driven, width fixed).
final class SizingHostingView<Content: View>: NSHostingView<Content> {
    var onSizeChange: ((CGSize) -> Void)?
    private var lastReported: CGSize = .zero
    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let s = self.intrinsicContentSize
            guard s.height > 1, abs(s.height - self.lastReported.height) > 0.5 else { return }
            self.lastReported = s
            self.onSizeChange?(s)
        }
    }
}
