import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Single native macOS theater window backed by Apple Metal (`MTKView`).
struct TheaterWindowView: View {
    @ObservedObject var controller: HongguoController
    var windowDelegate: NSWindowDelegate? = nil
    @State private var showHoverBar = false
    @State private var isDropTargeted = false
    @State private var hideBarTask: Task<Void, Never>?

    private let brandMint = Color(red: 0.05, green: 0.92, blue: 0.75)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            MetalVideoCanvasView(
                renderer: controller.metalRenderer,
                videoClient: controller.videoClient,
                controlClient: controller.controlClient,
                androidRotation: controller.androidRotation,
                fillMode: controller.isWindowFullScreen && controller.config.landscapeDisplayMode == .fillScreen,
                autoCropLandscape: controller.config.landscapeDisplayMode != .fitFull,
                sharpenStrength: controller.config.enableCasSharpening ? Float(controller.config.casStrength) : 0,
                onSmartBack: { controller.handleSmartBack() },
                onToggleFullScreen: { controller.toggleNativeFullScreen() },
                onToggleAlwaysOnTop: { controller.toggleAlwaysOnTop() },
                onToggleFillMode: { controller.toggleVideoFillMode() },
                onPointerActivity: { revealHoverBarTemporarily() },
                onUserInteraction: { controller.scheduleInteractionStateCheck() }
            )
            .ignoresSafeArea()
            .opacity(controller.state.isStreaming ? 1 : 0)
            .animation(.easeOut(duration: 0.22), value: controller.state.isStreaming)

            if !controller.state.isStreaming {
                cinemaSplashOverlay
                    .transition(.opacity)
            }

            if controller.state.isStreaming {
                VStack {
                    HStack {
                        Spacer()
                        hoverControlBar
                            .opacity(showHoverBar ? 1 : 0)
                            .allowsHitTesting(showHoverBar)
                            .animation(.easeInOut(duration: 0.18), value: showHoverBar)
                        if controller.isLandscapeVideo {
                            Spacer()
                        }
                    }
                    Spacer()
                }
            }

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

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(brandMint, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(.black.opacity(0.65))
                    .overlay {
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 44))
                                .foregroundStyle(brandMint)
                            Text("松开鼠标，无损升级红果漫剧 APK（保留登录态）")
                                .font(.headline)
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(12)
            }
        }
        .frame(minWidth: 360, idealWidth: controller.isLandscapeVideo ? 1000 : 430,
               minHeight: controller.isLandscapeVideo ? 220 : 540,
               idealHeight: controller.isLandscapeVideo ? 500 : 860)
        .background(WindowAccessor { win in
            controller.attachMainWindow(win, delegate: windowDelegate)
        })
        .onAppear {
            controller.startAutomaticallyIfNeeded()
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleAPKDrop(providers)
        }
        .sheet(isPresented: $controller.showSettings) {
            SettingsSheet(controller: controller)
        }
        .preferredColorScheme(.dark)
    }

    private var cinemaSplashOverlay: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.07, blue: 0.08), Color(red: 0.06, green: 0.11, blue: 0.11)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            Circle()
                .fill(brandMint.opacity(0.18))
                .frame(width: 280, height: 280)
                .blur(radius: 90)

            VStack(spacing: 20) {
                if let iconImage = NSImage(contentsOf: RuntimeConfig.officialIconFile) {
                    Image(nsImage: iconImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 88, height: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .shadow(color: brandMint.opacity(0.35), radius: 24, y: 10)
                }

                Text("红果漫剧")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)

                switch controller.state {
                case .launching(let text):
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(brandMint)
                        Text(text)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.72))
                            .multilineTextAlignment(.center)
                    }

                case .downloadingAPK(let progress, let text):
                    VStack(spacing: 10) {
                        ProgressView(value: progress)
                            .tint(brandMint)
                            .frame(width: 220)
                        Text(text)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                    }

                case .error(let msg):
                    VStack(spacing: 14) {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.red.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        HStack(spacing: 10) {
                            Button("重试进入") { Task { await controller.launchTheater() } }
                                .buttonStyle(.borderedProminent)
                                .tint(brandMint)
                            Button("检查设置") { controller.showSettings = true }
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

    private var hoverControlBar: some View {
        HStack(spacing: 6) {
            barIconButton(icon: "arrow.uturn.backward", help: "智能返回 (Esc / 右键)") {
                controller.handleSmartBack()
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
            if controller.isLandscapeVideo {
                Button(action: controller.selectHD) {
                    Text("HD")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .frame(width: 28, height: 28)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选择剧内 1080P")
                .help("显示剧内控制栏后，点击或按 ⇧⌘1 选择 1080P")
            }
            if controller.isWindowFullScreen {
                barIconButton(
                    icon: controller.config.landscapeDisplayMode == .fitFull ? "aspectratio" : "rectangle.expand.vertical",
                    active: controller.config.landscapeDisplayMode != .fitFull,
                    help: "切换全屏画面比例：完整 / 16:9 / 铺满 (⌘E)"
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
            barIconButton(
                icon: "slider.horizontal.3",
                badge: controller.availableUpdateVersion != nil,
                help: controller.availableUpdateVersion.map { "发现红果新版 v\($0) · 画质与设置" } ?? "画质、音量与账户设置"
            ) {
                controller.showSettings = true
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.45), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        .padding(.horizontal, 12)
        .padding(.top, controller.isWindowFullScreen ? 14 : 8)
    }

    private func barIconButton(icon: String, active: Bool = false, badge: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(active ? brandMint : .white.opacity(0.9))
                    .frame(width: 28, height: 28)
                    .background(.ultraThinMaterial, in: Circle())
                if badge {
                    Circle()
                        .fill(brandMint)
                        .frame(width: 7, height: 7)
                        .offset(x: -1, y: 1)
                }
            }
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func revealHoverBarTemporarily() {
        if !showHoverBar { showHoverBar = true }
        hideBarTask?.cancel()
        hideBarTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled {
                showHoverBar = false
                // Auto-hide Mac mouse cursor in Full Screen cinema mode (reappears immediately on mouse move)
                if controller.isWindowFullScreen {
                    NSCursor.setHiddenUntilMouseMoves(true)
                }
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
