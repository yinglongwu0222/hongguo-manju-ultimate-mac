import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// THE single native macOS window for 红果漫剧.
/// - Opens straight into Hongguo Manju (zero launcher clicks, zero second window!)
/// - True native macOS Full Screen (green button / ⌃⌘F / auto-triggered when tapping「全屏观看」inside Hongguo!)
/// - Whisper-thin Apple TV style hover controls that vanish completely while watching
struct TheaterWindowView: View {
    @ObservedObject var controller: HongguoController
    @State private var showSettings = false
    @State private var showHoverBar = false
    @State private var isDropTargeted = false
    @State private var hideBarTask: Task<Void, Never>?

    private let brandRed = Color(red: 0.97, green: 0.25, blue: 0.27)
    private let brandOrange = Color(red: 1.0, green: 0.44, blue: 0.25)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Always mounted so AVSampleBufferDisplayLayer receives frames immediately
            VideoCanvasView(
                session: controller.streamSession,
                videoSize: controller.videoSize,
                fillMode: controller.isWindowFullScreen && controller.config.fillEntireScreenInFullScreen,
                onToggleFullScreen: { controller.toggleNativeFullScreen() },
                onToggleAlwaysOnTop: { controller.toggleAlwaysOnTop() },
                onToggleFillMode: { controller.toggleVideoFillMode() },
                onPointerActivity: { revealHoverBarTemporarily() }
            )
            .ignoresSafeArea()
            .opacity(controller.state.isStreaming ? 1 : 0)
            .animation(.easeOut(duration: 0.25), value: controller.state.isStreaming)

            // Cinema splash shown ONLY for the few seconds during initial cold/warm wake
            if !controller.state.isStreaming {
                cinemaSplashOverlay
                    .transition(.opacity)
            }

            // Whisper-thin native Apple TV style hover top controls (auto-hides while watching)
            if controller.state.isStreaming {
                VStack {
                    hoverControlBar
                        .opacity(showHoverBar ? 1 : 0)
                        .animation(.easeInOut(duration: 0.2), value: showHoverBar)
                    Spacer()
                }
            }

            // Subtle translucent toast notification
            if let toast = controller.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                        .padding(.bottom, 22)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Drag-and-drop APK overlay
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(brandRed, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(.black.opacity(0.65))
                    .overlay {
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 44))
                                .foregroundStyle(brandRed)
                            Text("松开鼠标，立即无损升级红果漫剧 APK")
                                .font(.headline)
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(12)
            }
        }
        .frame(minWidth: 360, idealWidth: 450, minHeight: 540, idealHeight: 800)
        .background(WindowAccessor { win in
            controller.attachMainWindow(win)
        })
        .onAppear {
            controller.startAutomaticallyIfNeeded()
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleAPKDrop(providers)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(controller: controller)
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Minimal Apple-Style Launch Splash

    private var cinemaSplashOverlay: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.06, blue: 0.08), Color(red: 0.11, green: 0.07, blue: 0.09)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            Circle()
                .fill(brandRed.opacity(0.22))
                .frame(width: 260, height: 260)
                .blur(radius: 90)

            VStack(spacing: 20) {
                if let iconImage = NSImage(contentsOf: RuntimeConfig.officialIconFile) {
                    Image(nsImage: iconImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 86, height: 86)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .shadow(color: Color(red: 0.05, green: 0.92, blue: 0.75).opacity(0.38), radius: 22, y: 10)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(LinearGradient(colors: [brandRed, brandOrange], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 82, height: 82)
                            .shadow(color: brandRed.opacity(0.45), radius: 24, y: 10)
                        Image(systemName: "play.fill")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: 3)
                    }
                }

                Text("红果漫剧")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)

                switch controller.state {
                case .launching(let text):
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(brandRed)
                        Text(text)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.68))
                            .multilineTextAlignment(.center)
                    }

                case .downloadingAPK(let progress, let text):
                    VStack(spacing: 10) {
                        ProgressView(value: progress)
                            .tint(brandRed)
                            .frame(width: 220)
                        Text(text)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                    }

                case .error(let msg):
                    VStack(spacing: 14) {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.red.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        HStack(spacing: 10) {
                            Button("重试进入") {
                                Task { await controller.launchTheater() }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(brandRed)

                            Button("检查设置") {
                                showSettings = true
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                case .streaming:
                    EmptyView()
                }
            }
            .padding(28)
        }
    }

    // MARK: - Auto-Hiding Hover Top Bar (Zero Clutter!)

    private var hoverControlBar: some View {
        HStack(spacing: 6) {
            Spacer()

            barIconButton(icon: "arrow.uturn.backward", help: "返回 (Esc / 右键)") {
                controller.goBack()
            }
            barIconButton(icon: "chevron.up", help: "上一集 (↑)") {
                controller.previousEpisode()
            }
            barIconButton(icon: "chevron.down", help: "下一集 (↓)") {
                controller.nextEpisode()
            }
            barIconButton(
                icon: controller.config.alwaysOnTop ? "pin.fill" : "pin",
                active: controller.config.alwaysOnTop,
                help: "置顶小窗 (⌘T)"
            ) {
                controller.toggleAlwaysOnTop()
            }
            if controller.isWindowFullScreen {
                barIconButton(
                    icon: controller.config.fillEntireScreenInFullScreen ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                    active: controller.config.fillEntireScreenInFullScreen,
                    help: "切换铺满全屏 / 16:9 原比例 (⌘E)"
                ) {
                    controller.toggleVideoFillMode()
                }
            }
            barIconButton(
                icon: controller.isWindowFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                help: "macOS 原生全屏 (⌃⌘F)"
            ) {
                controller.toggleNativeFullScreen()
            }
            barIconButton(icon: "slider.horizontal.3", help: "画质、更新与设置 (⌘,)") {
                showSettings = true
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, controller.isWindowFullScreen ? 14 : 8)
        .padding(.bottom, 10)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.62), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private func barIconButton(icon: String, active: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? brandRed : .white.opacity(0.9))
                .frame(width: 28, height: 28)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func revealHoverBarTemporarily() {
        if !showHoverBar {
            showHoverBar = true
        }
        hideBarTask?.cancel()
        hideBarTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !Task.isCancelled {
                showHoverBar = false
            }
        }
    }

    private func handleAPKDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                Task { @MainActor in await controller.importAndInstallLocalAPK(url) }
            } else if let url = item as? URL {
                Task { @MainActor in await controller.importAndInstallLocalAPK(url) }
            }
        }
        return true
    }
}

/// Captures the hosting AppKit `NSWindow` cleanly for native macOS Full Screen and floating window support.
private struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let win = view.window { onWindow(win) }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let win = nsView.window { onWindow(win) }
        }
    }
}
