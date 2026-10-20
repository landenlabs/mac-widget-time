// Copyright (c) 2026 LanDen Labs - Dennis Lang
import AppKit
import SwiftUI

class DesktopWindowManager: NSObject, ObservableObject {
    let widgetID: UUID
    private let appState: AppState
    private var window: DesktopWindow?
    private var hostingController: NSHostingController<DesktopClockView>?
    private var sizeObservation: NSKeyValueObservation?
    private var dragOverlay: DragOverlayView?
    private var isDragModeActive = false

    @Published var isDragging: Bool = false

    private let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(CGWindowLevelKey(rawValue: 2)!)) + 1)

    init(widgetID: UUID, appState: AppState) {
        self.widgetID = widgetID
        self.appState = appState
    }

    private var screenObserver: NSObjectProtocol?
    private var screenChangeWork: DispatchWorkItem?

    func setup() {
        let view = DesktopClockView(appState: appState, windowManager: self, widgetID: widgetID)
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = .preferredContentSize
        hostingController = controller

        let win = DesktopWindow(
            contentRect: NSRect(x: 0, y: 0, width: 350, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.backgroundColor = .clear
        win.isOpaque = false
        win.hasShadow = false
        win.isReleasedWhenClosed = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        win.level = desktopLevel
        win.contentViewController = controller

        placeWindow(win)
        win.orderFront(nil)
        self.window = win

        // When displays are added/removed (or wake/login finishes attaching
        // externals) move to the position remembered for the new arrangement.
        // Debounced: macOS posts several notifications while displays settle.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.screenChangeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.updatePosition() }
            self?.screenChangeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }

        sizeObservation = controller.observe(\.preferredContentSize, options: [.new]) { [weak self, weak win] ctrl, _ in
            let size = ctrl.preferredContentSize
            guard size.width > 0, size.height > 0, let win = win else { return }
            DispatchQueue.main.async { [weak self, weak win] in
                guard let win = win else { return }
                // Position is stored as the TOP edge, so keep the top-left corner
                // anchored while the content size settles — growing/shrinking the
                // window downward, never sliding the top edge.
                let topEdge  = win.frame.maxY
                let leftEdge = win.frame.minX
                let screen   = win.screen ?? NSScreen.main
                var x = leftEdge
                if let vf = screen?.visibleFrame {
                    x = min(max(x, vf.minX), vf.maxX - size.width)
                }
                win.setFrame(
                    NSRect(x: x, y: topEdge - size.height, width: size.width, height: size.height),
                    display: true, animate: false
                )
                if let self {
                    self.appState.widgetSizes[self.widgetID] = size
                    self.dragOverlay?.frame = win.contentView?.bounds ?? .zero
                }
            }
        }
    }

    func teardown() {
        sizeObservation?.invalidate()
        sizeObservation = nil
        if let o = screenObserver { NotificationCenter.default.removeObserver(o) }
        screenObserver = nil
        screenChangeWork?.cancel()
        if isDragModeActive { isDragging = false }
        dragOverlay?.removeFromSuperview()
        dragOverlay = nil
        window?.close()
        window = nil
        hostingController = nil
    }

    // MARK: - Position

    private func placeWindow(_ win: NSWindow) {
        guard let config = appState.widgets.first(where: { $0.id == widgetID }) else { return }
        let size = win.frame.size
        var x = config.positionX
        var y = config.positionY  // stored as TOP edge (frame.maxY)

        // No saved position for this set of displays → seed a sensible default
        // anchored to the top-right of the main screen.
        let hasSaved = config.screenPositions[ScreenFingerprint.current] != nil
        if !hasSaved && x == 0 && y == 0 {
            guard let screen = NSScreen.main else { return }
            let widgetIndex = appState.widgets.firstIndex(where: { $0.id == widgetID }) ?? 0
            x = screen.visibleFrame.maxX - size.width - 20 - Double(widgetIndex) * 30
            y = screen.visibleFrame.maxY - Double(widgetIndex) * 30
            appState.updatePosition(for: widgetID, x: x, y: y)
        } else {
            // Only pull the widget back on-screen when it lies entirely off every
            // connected display. Otherwise keep the saved spot exactly: at first
            // launch the window still has a placeholder size, so clamping against
            // it would shift the widget (the size observer clamps once it settles).
            let widgetRect = NSRect(x: x, y: y - size.height, width: size.width, height: size.height)
            if bestScreen(for: widgetRect) == nil, let vf = NSScreen.main?.visibleFrame {
                x = min(max(x, vf.minX), vf.maxX - size.width)
                y = min(max(y, vf.minY + size.height), vf.maxY)
            }
        }

        win.setFrameTopLeftPoint(NSPoint(x: x, y: y))
    }

    /// The connected screen whose frame overlaps `rect` the most, or nil if
    /// the rect lies entirely off every screen.
    private func bestScreen(for rect: NSRect) -> NSScreen? {
        NSScreen.screens
            .map { (screen: $0, overlap: overlapArea($0.frame, rect)) }
            .filter { $0.overlap > 0 }
            .max { $0.overlap < $1.overlap }?
            .screen
    }

    private func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let r = a.intersection(b)
        return r.isNull ? 0 : r.width * r.height
    }

    func updatePosition() {
        guard let win = window else { return }
        placeWindow(win)
    }

    // MARK: - Drag mode

    func toggleDragMode() {
        isDragModeActive ? disableDragMode() : enableDragMode()
    }

    private func enableDragMode() {
        guard let win = window else { return }
        isDragModeActive = true
        isDragging = true

        win.ignoresMouseEvents = false
        win.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        win.orderFrontRegardless()
        win.makeKey()

        let overlay = DragOverlayView(frame: win.contentView?.bounds ?? .zero)
        overlay.autoresizingMask = [.width, .height]
        overlay.onMove = { [weak self] origin in
            guard let self else { return }
            let topY = origin.y + (self.window?.frame.height ?? 0)
            self.appState.updatePosition(for: self.widgetID, x: origin.x, y: topY)
        }
        win.contentView?.addSubview(overlay, positioned: .above, relativeTo: nil)
        dragOverlay = overlay
        (win as? DesktopWindow)?.onDragMove = overlay.onMove
    }

    private func disableDragMode() {
        guard let win = window else { return }
        isDragModeActive = false
        isDragging = false

        dragOverlay?.removeFromSuperview()
        dragOverlay = nil
        (win as? DesktopWindow)?.onDragMove = nil

        win.ignoresMouseEvents = true
        win.level = desktopLevel

        appState.updatePosition(for: widgetID, x: win.frame.origin.x, y: win.frame.maxY)
    }
}

/// Borderless window that can take key status and handles drag-mode mouse events itself.
class DesktopWindow: NSWindow {
    override var canBecomeKey:  Bool { true }
    override var canBecomeMain: Bool { false }

    /// Set while in drag mode; handles the drag before any view (incl. SwiftUI's) sees the event.
    var onDragMove: ((NSPoint) -> Void)?
    private var dragStart: NSPoint = .zero
    private var winStart:  NSPoint = .zero

    override func sendEvent(_ event: NSEvent) {
        guard onDragMove != nil else { return super.sendEvent(event) }
        switch event.type {
        case .leftMouseDown:
            dragStart = NSEvent.mouseLocation
            winStart  = frame.origin
            NSCursor.closedHand.set()
        case .leftMouseDragged:
            let loc = NSEvent.mouseLocation
            let origin = NSPoint(x: winStart.x + loc.x - dragStart.x,
                                 y: winStart.y + loc.y - dragStart.y)
            setFrameOrigin(origin)
            onDragMove?(origin)
        case .leftMouseUp:
            NSCursor.openHand.set()
            onDragMove?(frame.origin)
        default:
            super.sendEvent(event)
        }
    }
}
