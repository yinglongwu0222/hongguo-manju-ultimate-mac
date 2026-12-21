import AppKit
import AVFoundation
import SwiftUI

/// Native macOS Metal video surface hosting `AVSampleBufferDisplayLayer` directly inside the main `NSWindow`.
/// Translates macOS mouse clicks, smooth trackpad 2-finger swipes, keyboard shortcuts, and text/paste
/// directly into sub-millisecond Android touch/input events.
struct VideoCanvasView: NSViewRepresentable {
    let session: ScrcpyNativeSession
    let videoSize: CGSize
    let onToggleFullScreen: () -> Void
    let onToggleAlwaysOnTop: () -> Void
    let onPointerActivity: () -> Void

    func makeNSView(context: Context) -> VideoCanvasNSView {
        let view = VideoCanvasNSView()
        view.session = session
        view.videoSize = videoSize
        view.onToggleFullScreen = onToggleFullScreen
        view.onToggleAlwaysOnTop = onToggleAlwaysOnTop
        view.onPointerActivity = onPointerActivity
        session.attach(displayLayer: view.displayLayer)
        return view
    }

    func updateNSView(_ nsView: VideoCanvasNSView, context: Context) {
        nsView.session = session
        nsView.videoSize = videoSize
        nsView.onToggleFullScreen = onToggleFullScreen
        nsView.onToggleAlwaysOnTop = onToggleAlwaysOnTop
        nsView.onPointerActivity = onPointerActivity
        session.attach(displayLayer: nsView.displayLayer)
        nsView.needsLayout = true
    }
}

final class VideoCanvasNSView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()

    weak var session: ScrcpyNativeSession?
    var videoSize: CGSize = CGSize(width: 576, height: 1280)
    var onToggleFullScreen: (() -> Void)?
    var onToggleAlwaysOnTop: (() -> Void)?
    var onPointerActivity: (() -> Void)?

    private var isMouseDragging = false
    private var isTrackpadSwiping = false
    private var trackpadX: CGFloat = 0
    private var trackpadY: CGFloat = 0
    private var lastWheelSwipeTime: TimeInterval = 0
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerActivity?()
    }

    // MARK: - Aspect-Fit Coordinate Mapping (Works identically in Windowed & Full Screen!)

    private func renderedVideoRect() -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let videoAspect = videoSize.width / videoSize.height
        let viewAspect = bounds.width / bounds.height
        if viewAspect > videoAspect {
            let h = bounds.height
            let w = h * videoAspect
            return CGRect(x: (bounds.width - w) / 2, y: 0, width: w, height: h)
        } else {
            let w = bounds.width
            let h = w / videoAspect
            return CGRect(x: 0, y: (bounds.height - h) / 2, width: w, height: h)
        }
    }

    private func androidPoint(from windowPoint: NSPoint) -> (x: Int, y: Int)? {
        let local = convert(windowPoint, from: nil)
        let rect = renderedVideoRect()
        guard rect.width > 1, rect.height > 1 else { return nil }

        let normX = (local.x - rect.minX) / rect.width
        // NSView Y grows upward; Android Y grows downward
        let normY = 1.0 - ((local.y - rect.minY) / rect.height)
        guard normX >= -0.02, normX <= 1.02, normY >= -0.02, normY <= 1.02 else { return nil }

        let screen = session?.currentScreenSize() ?? (width: Int(videoSize.width), height: Int(videoSize.height))
        let ax = Int(max(0, min(1, normX)) * CGFloat(screen.width))
        let ay = Int(max(0, min(1, normY)) * CGFloat(screen.height))
        return (ax, ay)
    }

    // MARK: - Direct Mouse Touch (1:1 Sub-Millisecond)

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onPointerActivity?()
        guard let pt = androidPoint(from: event.locationInWindow) else { return }
        isMouseDragging = true
        session?.sendTouch(action: 0, x: pt.x, y: pt.y, pointerId: -2)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMouseDragging, let pt = androidPoint(from: event.locationInWindow) else { return }
        session?.sendTouch(action: 2, x: pt.x, y: pt.y, pointerId: -2)
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseDragging else { return }
        isMouseDragging = false
        if let pt = androidPoint(from: event.locationInWindow) {
            session?.sendTouch(action: 1, x: pt.x, y: pt.y, pointerId: -2)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        // Right click acts as quick Android Back
        session?.sendBack()
    }

    // MARK: - Silky Native MacBook Trackpad 2-Finger Swipe -> Real-Time Android Touch Fling

    override func scrollWheel(with event: NSEvent) {
        guard let session else { return }

        // Ignore post-release macOS momentum frames so one flick never skips 2 episodes
        if !event.momentumPhase.isEmpty { return }

        if event.hasPreciseScrollingDeltas {
            let screen = session.currentScreenSize()
            let scaleY: CGFloat = 2.6
            let scaleX: CGFloat = 2.2

            switch event.phase {
            case .began:
                let startPt = androidPoint(from: event.locationInWindow) ?? (screen.width / 2, screen.height / 2)
                trackpadX = CGFloat(startPt.x)
                trackpadY = CGFloat(startPt.y)
                isTrackpadSwiping = true
                session.sendTouch(action: 0, x: Int(trackpadX), y: Int(trackpadY), pointerId: -3)

            case .changed:
                if !isTrackpadSwiping {
                    let startPt = androidPoint(from: event.locationInWindow) ?? (screen.width / 2, screen.height / 2)
                    trackpadX = CGFloat(startPt.x)
                    trackpadY = CGFloat(startPt.y)
                    isTrackpadSwiping = true
                    session.sendTouch(action: 0, x: Int(trackpadX), y: Int(trackpadY), pointerId: -3)
                }
                trackpadX = max(10, min(CGFloat(screen.width - 10), trackpadX + event.scrollingDeltaX * scaleX))
                trackpadY = max(10, min(CGFloat(screen.height - 10), trackpadY + event.scrollingDeltaY * scaleY))
                session.sendTouch(action: 2, x: Int(trackpadX), y: Int(trackpadY), pointerId: -3)

            case .ended, .cancelled:
                if isTrackpadSwiping {
                    session.sendTouch(action: 1, x: Int(trackpadX), y: Int(trackpadY), pointerId: -3)
                    isTrackpadSwiping = false
                }

            default:
                break
            }
        } else {
            // Standard external mouse scroll wheel -> debounced crisp episode swipe
            let now = Date().timeIntervalSinceReferenceDate
            guard now - lastWheelSwipeTime > 0.28, abs(event.scrollingDeltaY) > 0.1 else { return }
            lastWheelSwipeTime = now
            if event.scrollingDeltaY < 0 {
                session.sendSmoothSwipe(fromYRatio: 0.78, toYRatio: 0.22)
            } else {
                session.sendSmoothSwipe(fromYRatio: 0.24, toYRatio: 0.78)
            }
        }
    }

    // MARK: - Native macOS Keyboard Shortcuts & Direct Text / Paste

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Cmd+V: instant clipboard paste into Hongguo search / SMS verification
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
                session?.sendPasteClipboard(str)
            }
            return
        }

        // Cmd+Ctrl+F or Cmd+Return: standard macOS native fullscreen
        if (mods == [.command, .control] && event.charactersIgnoringModifiers?.lowercased() == "f")
            || (mods == .command && (event.keyCode == 36 || event.keyCode == 76)) {
            onToggleFullScreen?()
            return
        }

        // Cmd+T: always-on-top PiP window
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "t" {
            onToggleAlwaysOnTop?()
            return
        }

        // Pass other Cmd shortcuts up to macOS menu bar
        if mods.contains(.command) {
            super.keyDown(with: event)
            return
        }

        switch event.keyCode {
        case 125: // Down Arrow -> Next Episode
            session?.sendSmoothSwipe(fromYRatio: 0.78, toYRatio: 0.22)
        case 126: // Up Arrow -> Previous Episode
            session?.sendSmoothSwipe(fromYRatio: 0.24, toYRatio: 0.78)
        case 49: // Space -> Play / Pause
            session?.sendTapCenter()
        case 53: // Esc -> Exit macOS FullScreen or Android Back
            session?.sendBack()
        case 51: // Delete / Backspace
            session?.sendKeycode(67) // KEYCODE_DEL
        case 36, 76: // Return / Enter
            session?.sendKeycode(66) // KEYCODE_ENTER
        default:
            // Direct typing (numbers for phone/SMS login, letters for search)
            if let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                session?.sendText(chars)
            }
        }
    }
}
