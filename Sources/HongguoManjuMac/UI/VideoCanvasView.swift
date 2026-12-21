import AppKit
import AVFoundation
import SwiftUI

/// Native macOS Metal video canvas hosting `AVSampleBufferDisplayLayer` directly inside the main `NSWindow`.
/// Supports Retina HiDPI rendering, exact coordinate mapping for both Aspect-Fit and Edge-to-Edge Fill modes,
/// silky MacBook trackpad 2-finger swiping, keyboard shortcuts, and direct clipboard paste.
struct VideoCanvasView: NSViewRepresentable {
    let session: ScrcpyNativeSession
    let videoSize: CGSize
    let fillMode: Bool
    let onToggleFullScreen: () -> Void
    let onToggleAlwaysOnTop: () -> Void
    let onToggleFillMode: () -> Void
    let onPointerActivity: () -> Void

    func makeNSView(context: Context) -> VideoCanvasNSView {
        let view = VideoCanvasNSView()
        view.session = session
        view.videoSize = videoSize
        view.fillMode = fillMode
        view.onToggleFullScreen = onToggleFullScreen
        view.onToggleAlwaysOnTop = onToggleAlwaysOnTop
        view.onToggleFillMode = onToggleFillMode
        view.onPointerActivity = onPointerActivity
        session.attach(displayLayer: view.displayLayer)
        return view
    }

    func updateNSView(_ nsView: VideoCanvasNSView, context: Context) {
        nsView.session = session
        nsView.videoSize = videoSize
        nsView.fillMode = fillMode
        nsView.onToggleFullScreen = onToggleFullScreen
        nsView.onToggleAlwaysOnTop = onToggleAlwaysOnTop
        nsView.onToggleFillMode = onToggleFillMode
        nsView.onPointerActivity = onPointerActivity
        nsView.applyGravityAndScale()
        session.attach(displayLayer: nsView.displayLayer)
        nsView.needsLayout = true
    }
}

final class VideoCanvasNSView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()

    weak var session: ScrcpyNativeSession?
    var videoSize: CGSize = CGSize(width: 1080, height: 1920)
    var fillMode: Bool = false
    var onToggleFullScreen: (() -> Void)?
    var onToggleAlwaysOnTop: (() -> Void)?
    var onToggleFillMode: (() -> Void)?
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
        applyGravityAndScale()
    }

    func applyGravityAndScale() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.videoGravity = fillMode ? .resizeAspectFill : .resizeAspect
        if let scale = window?.backingScaleFactor {
            displayLayer.contentsScale = scale
            layer?.contentsScale = scale
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
        applyGravityAndScale()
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

    // MARK: - Exact Coordinate Mapping (Supports both Aspect-Fit & Edge-to-Edge Aspect-Fill!)

    private func renderedVideoRect() -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let videoAspect = videoSize.width / videoSize.height
        let viewAspect = bounds.width / bounds.height

        if fillMode {
            // resizeAspectFill: scales up to cover 100% of bounds, cropping overflow symmetrically
            if viewAspect > videoAspect {
                let w = bounds.width
                let h = w / videoAspect
                return CGRect(x: 0, y: (bounds.height - h) / 2, width: w, height: h)
            } else {
                let h = bounds.height
                let w = h * videoAspect
                return CGRect(x: (bounds.width - w) / 2, y: 0, width: w, height: h)
            }
        } else {
            // resizeAspect: fits completely inside bounds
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
    }

    private func androidPoint(from windowPoint: NSPoint) -> (x: Int, y: Int)? {
        let local = convert(windowPoint, from: nil)
        let rect = renderedVideoRect()
        guard rect.width > 1, rect.height > 1 else { return nil }

        let normX = (local.x - rect.minX) / rect.width
        let normY = 1.0 - ((local.y - rect.minY) / rect.height)
        guard normX >= -0.02, normX <= 1.02, normY >= -0.02, normY <= 1.02 else { return nil }

        let screen = session?.currentScreenSize() ?? (width: Int(videoSize.width), height: Int(videoSize.height))
        let ax = Int(max(0, min(1, normX)) * CGFloat(screen.width))
        let ay = Int(max(0, min(1, normY)) * CGFloat(screen.height))
        return (ax, ay)
    }

    // MARK: - Direct Mouse Touch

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
        session?.sendBack()
    }

    // MARK: - Silky MacBook Trackpad 2-Finger Swipe

    override func scrollWheel(with event: NSEvent) {
        guard let session else { return }
        if !event.momentumPhase.isEmpty { return }

        if event.hasPreciseScrollingDeltas {
            let screen = session.currentScreenSize()
            let scaleY: CGFloat = 3.0
            let scaleX: CGFloat = 2.6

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

    // MARK: - Keyboard Shortcuts & Text / Paste

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
                session?.sendPasteClipboard(str)
            }
            return
        }

        if (mods == [.command, .control] && event.charactersIgnoringModifiers?.lowercased() == "f")
            || (mods == .command && (event.keyCode == 36 || event.keyCode == 76)) {
            onToggleFullScreen?()
            return
        }

        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "t" {
            onToggleAlwaysOnTop?()
            return
        }

        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "e" {
            onToggleFillMode?()
            return
        }

        if mods.contains(.command) {
            super.keyDown(with: event)
            return
        }

        switch event.keyCode {
        case 125: session?.sendSmoothSwipe(fromYRatio: 0.78, toYRatio: 0.22)
        case 126: session?.sendSmoothSwipe(fromYRatio: 0.24, toYRatio: 0.78)
        case 49: session?.sendTapCenter()
        case 53: session?.sendBack()
        case 51: session?.sendKeycode(67)
        case 36, 76: session?.sendKeycode(66)
        default:
            if let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                session?.sendText(chars)
            }
        }
    }
}
