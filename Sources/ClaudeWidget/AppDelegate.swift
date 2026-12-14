import AppKit
import Combine
import ServiceManagement
import SwiftUI

private final class PinnedWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // isMovableByWindowBackground doesn't work over a SwiftUI ScrollView, so drag manually.
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            dragStart = (NSEvent.mouseLocation, frame.origin)
        case .leftMouseDragged:
            if let s = dragStart {
                let now = NSEvent.mouseLocation
                let dx = now.x - s.mouse.x, dy = now.y - s.mouse.y
                if abs(dx) > 3 || abs(dy) > 3 {
                    setFrameOrigin(NSPoint(x: s.origin.x + dx, y: s.origin.y + dy))
                    return
                }
            }
        case .leftMouseUp:
            dragStart = nil
        default: break
        }
        super.sendEvent(event)
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = UsageStore()
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var desktopWindow: NSWindow?
    private var outsideClickMonitor: Any?
    private var usageSubscription: AnyCancellable?
    private var widgetHeight: CGFloat {
        min(570, max(500, (NSScreen.main?.visibleFrame.height ?? 570) - 24))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: "Tokens Monitor")
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        statusItem = item
        usageSubscription = store.$usage.sink { [weak self] snapshots in
            self?.updateStatusItem(snapshots)
        }

        let popup = NSPopover()
        popup.behavior = .transient
        popup.delegate = self
        popup.contentSize = NSSize(width: 370, height: widgetHeight)
        popup.contentViewController = NSHostingController(rootView: ContentView(store: store, height: widgetHeight))
        popover = popup

        if SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }

        store.onPinChanged = {[weak self] pinned in self?.setPinned(pinned) }
        if store.pinned { setPinned(true) }
        store.refreshAll()
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button, let popover else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // Accessory apps aren't active after a status-item click, so a .transient
            // popover never sees outside clicks. Activate and take key focus.
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
            startOutsideClickMonitor()
            store.refreshAll()
        }
    }

    private func startOutsideClickMonitor() {
        stopOutsideClickMonitor()
        // Catches clicks in other apps' windows, which don't always resign our activation.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.popover?.performClose(nil) }
        }
    }

    private func stopOutsideClickMonitor() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m) }
        outsideClickMonitor = nil
    }

    func popoverDidClose(_ notification: Notification) { stopOutsideClickMonitor() }

    private func setPinned(_ pinned: Bool) {
        if pinned {
            if desktopWindow == nil {
                let window = PinnedWindow(contentRect: NSRect(x: 0, y: 0, width: 370, height: widgetHeight),
                                      styleMask: [.borderless, .fullSizeContentView],
                                      backing: .buffered, defer: false)
                window.level = .floating
                window.backgroundColor = .clear
                window.isOpaque = false
                window.hasShadow = true
                window.isMovableByWindowBackground = true
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                window.contentView = NSHostingView(rootView: ContentView(store: store, height: widgetHeight))
                if let saved = UserDefaults.standard.string(forKey: "widgetFrame") {
                    let frame = NSRectFromString(saved)
                    if frame != .zero {
                        window.setFrame(NSRect(origin: frame.origin, size: window.frame.size), display: false)
                    }
                    else { positionDefault(window) }
                } else { positionDefault(window) }
                NotificationCenter.default.addObserver(self, selector: #selector(savePosition),
                                                       name: NSWindow.didMoveNotification, object: window)
                desktopWindow = window
            }
            desktopWindow?.orderFront(nil)
        } else {
            desktopWindow?.orderOut(nil)
        }
    }

    private func updateStatusItem(_ snapshots: [Provider: ProviderUsage]) {
        let candidates = snapshots.values.filter { !$0.isStale }.flatMap { usage in
            usage.limits.map { (usage.provider, $0, usage.observedAt) }
        }.filter { _, _, observedAt in
            observedAt.map { Date().timeIntervalSince($0) < 300 } ?? false
        }
        guard let button = statusItem?.button else { return }
        guard let highest = candidates.max(by: { $0.1.usedPercent < $1.1.usedPercent }) else {
            button.title = " —"
            button.toolTip = "Tokens Monitor · Waiting for current account data"
            return
        }
        let shortName: String
        switch highest.0 {
        case .anthropic: shortName = "Claude"
        case .openAI: shortName = "Codex"
        case .xAI: shortName = "Grok"
        }
        button.title = " \(shortName) \(Int(highest.1.usedPercent.rounded()))%"
        button.toolTip = "\(highest.0.name) \(highest.1.label): \(Int(highest.1.usedPercent.rounded()))% used"
    }

    private func positionDefault(_ window: NSWindow) {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        window.setFrameTopLeftPoint(NSPoint(x: frame.maxX - 385, y: frame.maxY))
    }

    @objc private func savePosition() {
        guard let desktopWindow else { return }
        UserDefaults.standard.set(NSStringFromRect(desktopWindow.frame), forKey: "widgetFrame")
    }
}
