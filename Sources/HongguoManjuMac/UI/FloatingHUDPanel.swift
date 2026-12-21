import AppKit
import SwiftUI

/// Non-activating translucent macOS glass floating control bar for 红果漫剧.
/// Floats above windows without stealing keyboard/mouse focus from the drama playback window.
@MainActor
final class FloatingHUDController {
    private var panel: NSPanel?

    func show(controller: HongguoController, onOpenSettings: @escaping () -> Void) {
        if let existing = panel {
            existing.orderFrontRegardless()
            return
        }

        let contentView = FloatingHUDView(controller: controller, onOpenSettings: onOpenSettings)
        let hosting = NSHostingView(rootView: contentView)
        hosting.frame = NSRect(x: 0, y: 0, width: 390, height: 52)

        let hud = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 52),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = true
        hud.level = .floating
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hud.isMovableByWindowBackground = true
        hud.hidesOnDeactivate = false
        hud.contentView = hosting

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let x = visible.midX - hud.frame.width / 2
            let y = visible.minY + 28
            hud.setFrameOrigin(NSPoint(x: x, y: y))
        }

        hud.orderFrontRegardless()
        self.panel = hud
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct FloatingHUDView: View {
    @ObservedObject var controller: HongguoController
    let onOpenSettings: () -> Void

    private let brandRed = Color(red: 0.97, green: 0.27, blue: 0.28)

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(brandRed)
                    .frame(width: 8, height: 8)
                Text("红果")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)

            Divider().frame(height: 18)

            hudButton(icon: "chevron.up", help: "上一集 (⌘↑)") {
                Task { await controller.previousEpisode() }
            }
            hudButton(icon: "playpause.fill", help: "暂停/播放 (⌘P)") {
                Task { await controller.togglePlayPause() }
            }
            hudButton(icon: "chevron.down", help: "下一集 (⌘↓)") {
                Task { await controller.nextEpisode() }
            }
            hudButton(icon: "arrow.uturn.backward", help: "返回 (⌘[)") {
                Task { await controller.goBack() }
            }

            Divider().frame(height: 18)

            hudButton(
                icon: controller.config.orientation == .landscape ? "iphone" : "rectangle.landscape.rotate",
                help: "切换竖屏 / 横屏 (⌘R)"
            ) {
                Task { await controller.toggleOrientation() }
            }

            if controller.config.displayMode == .pureWindow {
                hudButton(
                    icon: controller.config.alwaysOnTop ? "pin.fill" : "pin",
                    active: controller.config.alwaysOnTop,
                    help: "置顶小窗 (⌘T)"
                ) {
                    controller.toggleAlwaysOnTop()
                }
            }

            hudButton(icon: "slider.horizontal.3", help: "打开主控台与设置") {
                onOpenSettings()
            }

            hudButton(icon: "power", tint: .red, help: "安全关闭红果漫剧") {
                Task { await controller.stopAll() }
            }
            .padding(.trailing, 6)
        }
        .frame(height: 46)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(.white.opacity(0.22), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        .padding(3)
    }

    private func hudButton(
        icon: String,
        active: Bool = false,
        tint: Color? = nil,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint ?? (active ? brandRed : .primary))
                .frame(width: 30, height: 30)
                .background(active ? brandRed.opacity(0.16) : .clear, in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
