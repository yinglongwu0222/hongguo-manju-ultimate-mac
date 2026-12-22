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
    @State private var pointerInBar = false
    @State private var lastPointerTime: TimeInterval = 0
    @State private var splashIcon: NSImage?
    @State private var imeMarkedText = ""
    @State private var imeAnchorPoint: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                isTextInputActive: controller.isTextInputActive,
                onSmartBack: { controller.handleSmartBack() },
                onToggleFullScreen: { controller.toggleNativeFullScreen() },
                onToggleAlwaysOnTop: { controller.toggleAlwaysOnTop() },
                onToggleFillMode: { controller.toggleVideoFillMode() },
                onPointerActivity: { revealHoverBarTemporarily() },
                onUserInteraction: { controller.scheduleInteractionStateCheck() },
                onMarkedTextChanged: { text, point in
                    imeMarkedText = text
                    imeAnchorPoint = point
                }
            )
            .ignoresSafeArea()
            .allowsHitTesting(controller.state.isStreaming)

            if !controller.state.isStreaming {
                cinemaSplashOverlay
                    .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: reduceMotion ? 0 : 0.14))))
            }

            if controller.state.isStreaming {
                VStack {
                    HStack {
                        Spacer()
                        hoverControlBar
                            .onHover { inside in
                                pointerInBar = inside
                                if inside { hideBarTask?.cancel(); hideBarTask = nil }
                                else if showHoverBar { revealHoverBarTemporarily() }
                            }
                            .opacity(showHoverBar ? 1 : 0)
                            .allowsHitTesting(showHoverBar)
                            .animation(.easeOut(duration: reduceMotion ? 0 : 0.14), value: showHoverBar)
                        if controller.isLandscapeVideo {
                            Spacer()
                        }
                    }
                    Spacer()
                }
            }

            if controller.state.isStreaming && !imeMarkedText.isEmpty {
                GeometryReader { proxy in
                    let raw = imeAnchorPoint ?? CGPoint(x: proxy.size.width / 2, y: proxy.size.height * 0.16)
                    let clampedX = max(84, min(proxy.size.width - 84, raw.x))
                    let clampedY = max(44, min(proxy.size.height - 64, raw.y - 26))
                    Text(imeMarkedText)
                        .font(.system(size: 14, weight: .medium))
                        .underline(true, color: brandMint)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(brandMint.opacity(0.55), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        .position(x: clampedX, y: clampedY)
                }
                .allowsHitTesting(false)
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
                .allowsHitTesting(false)
                .transition(.opacity)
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
                            Text("松开以更新红果漫剧")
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
            if splashIcon == nil {
                splashIcon = NSImage(contentsOf: RuntimeConfig.officialIconFile) ?? NSApp.applicationIconImage
            }
            controller.startAutomaticallyIfNeeded()
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleAPKDrop(providers)
        }
        .sheet(isPresented: $controller.showSettings) {
            SettingsSheet(controller: controller)
        }
        .onChange(of: controller.showSettings) { _, visible in
            if visible { resetControls() }
        }
        .onChange(of: controller.isInStandby) { _, standby in
            if standby { resetControls() }
        }
        .onChange(of: controller.isWindowFullScreen) { _, full in
            if full { revealHoverBarTemporarily() } else { resetControls() }
        }
        .onDisappear { resetControls() }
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
                if let iconImage = splashIcon {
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
                        ScrollView { Text(msg)
                            .font(.caption)
                            .foregroundStyle(.red.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28).textSelection(.enabled) }.frame(maxHeight: 128)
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
        HStack(spacing: 2) {
            barButton("arrow.uturn.backward", "返回", "Esc", action: controller.handleSmartBack)
            barButton("chevron.up", "上一集", "↑", action: controller.previousEpisode)
            barButton("chevron.down", "下一集", "↓", action: controller.nextEpisode)
            separator
            if controller.config.enableAudio {
                barButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                          controller.isMuted ? "取消静音" : "静音", "⇧⌘M",
                          active: controller.isMuted, action: controller.toggleMute)
            }
            if controller.isLandscapeVideo {
                Button(action: controller.selectHD) {
                    Text("HD").font(.system(size: 12, weight: .heavy, design: .rounded))
                }
                .buttonStyle(TheaterButtonStyle(active: false))
                .accessibilityLabel("选择剧内 1080P")
                .help("显示剧内控制栏后，点击或按 ⇧⌘1 选择 1080P")
                barButton("aspectratio", "切换横屏画面比例", "⌘E",
                          active: controller.config.landscapeDisplayMode != .fitFull,
                          action: controller.toggleVideoFillMode)
            }
            if !controller.isWindowFullScreen {
                barButton(controller.config.alwaysOnTop ? "pin.fill" : "pin",
                          controller.config.alwaysOnTop ? "取消置顶" : "窗口置顶", "⌘T",
                          active: controller.config.alwaysOnTop, action: controller.toggleAlwaysOnTop)
            }
            separator
            barButton("slider.horizontal.3", "设置", "⌘,", badge: controller.availableUpdateVersion != nil) {
                controller.showSettings = true
            }
            barButton(controller.isWindowFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      controller.isWindowFullScreen ? "退出全屏" : "进入全屏", "⌃⌘F",
                      action: controller.toggleNativeFullScreen)
            if controller.isWindowFullScreen {
                barButton("xmark", "退出红果漫剧", "⌘Q") { NSApp.terminate(nil) }
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(.black.opacity(0.73), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.19), lineWidth: 0.7))
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
        .padding(.horizontal, 10)
        .padding(.top, controller.isWindowFullScreen ? 12 : 7)
    }

    private var separator: some View {
        Rectangle().fill(.white.opacity(0.22)).frame(width: 1, height: 15).padding(.horizontal, 4)
    }

    private func barButton(_ icon: String, _ label: String, _ key: String, active: Bool = false,
                           badge: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .overlay(alignment: .topTrailing) {
                    if badge { Circle().fill(brandMint).frame(width: 6, height: 6).offset(x: 4, y: -3) }
                }
        }
        .buttonStyle(TheaterButtonStyle(active: active))
        .help("\(label)  \(key)")
        .accessibilityLabel(label)
    }

    private func resetControls() {
        hideBarTask?.cancel()
        hideBarTask = nil
        showHoverBar = false
        pointerInBar = false
        imeMarkedText = ""
        imeAnchorPoint = nil
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    private func revealHoverBarTemporarily() {
        guard controller.state.isStreaming, !controller.showSettings, !controller.isInStandby else { return }
        // Mouse movements can arrive faster than the display refreshes. Keep a
        // single timeout and don't rebuild the whole view for every movement.
        let now = ProcessInfo.processInfo.systemUptime
        if showHoverBar && now - lastPointerTime < 0.15 && hideBarTask != nil { return }
        lastPointerTime = now
        showHoverBar = true
        guard hideBarTask == nil, !pointerInBar else { return }
        hideBarTask = Task { @MainActor in
            while !Task.isCancelled {
                let left = 2.0 - (ProcessInfo.processInfo.systemUptime - lastPointerTime)
                if left <= 0 { break }
                try? await Task.sleep(for: .seconds(left))
            }
            guard !Task.isCancelled else { return }
            hideBarTask = nil
            guard !pointerInBar else { return }
            showHoverBar = false
            if controller.isWindowFullScreen && controller.mainWindow?.isKeyWindow == true &&
               !controller.showSettings && NSApp.isActive {
                NSCursor.setHiddenUntilMouseMoves(true)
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

private struct TheaterButtonStyle: ButtonStyle {
    let active: Bool
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 30, height: 30)
            .foregroundStyle(active ? Color.mint : Color.white)
            .background(.white.opacity(configuration.isPressed ? 0.28 : hover ? 0.15 : 0), in: Circle())
            .contentShape(Circle())
            .onHover { hover = $0 }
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
