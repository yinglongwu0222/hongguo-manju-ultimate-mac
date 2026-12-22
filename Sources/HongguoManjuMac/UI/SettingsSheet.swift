import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsSheet: View {
    private enum Page: String, CaseIterable {
        case playback = "播放", window = "窗口", management = "管理", diagnostics = "诊断"
    }

    @ObservedObject var controller: HongguoController
    @Environment(\.dismiss) private var dismiss
    @State private var page: Page = .playback
    @State private var savedConfig: RuntimeConfig?
    @State private var copied = false
    @State private var resourceSummary: String?
    @State private var videoSummary: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("红果漫剧设置").font(.title3.weight(.semibold))
                Spacer()
                Button("完成", action: finish)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Picker("设置分类", selection: $page) {
                ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            Divider()
            Group {
                switch page {
                case .playback: playbackTab
                case .window: windowTab
                case .management: managementTab
                case .diagnostics: diagnosticsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .tint(.mint)
        .frame(width: 500, height: min(536, max(380, (NSScreen.main?.visibleFrame.height ?? 700) - 90)))
        .onAppear { savedConfig = controller.config }
        .onChange(of: page) { _, _ in saveChanges() }
        .onChange(of: controller.config.enableAudio) { _, _ in saveChanges() }
        .onExitCommand(perform: finish)
        .onDisappear(perform: saveChanges)
    }

    private func saveChanges() {
        guard savedConfig != controller.config else { return }
        controller.saveConfig()
        savedConfig = controller.config
    }

    private func finish() {
        saveChanges()
        dismiss()
    }

    private func heading(_ title: String, _ symbol: String) -> some View {
        Label {
            Text(title).fontWeight(.semibold)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.mint)
        }
    }

    private func percentSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Slider(value: value, in: range, step: 0.05, onEditingChanged: { editing in
                if !editing { saveChanges() }
            })
            .accessibilityLabel(title)
            Text(verbatim: "\(Int((value.wrappedValue * 100).rounded()))%")
                .monospacedDigit()
                .frame(width: 48, alignment: .trailing)
        }
    }

    private var playbackTab: some View {
        Form {
            Section {
                Toggle("自适应锐化", isOn: $controller.config.enableCasSharpening)
                percentSlider("锐化强度", value: $controller.config.casStrength, range: 0.1...1)
                    .disabled(!controller.config.enableCasSharpening)
                VStack(alignment: .leading, spacing: 5) {
                    LabeledContent("选择剧内 1080P") { Text("⇧⌘1").monospacedDigit() }
                    Text("进入剧内「全屏观看」，轻点画面显示控制栏，按 ⇧⌘1 或点 HD。可选清晰度由剧集提供。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                heading("画面", "rectangle.on.rectangle")
            }

            Section {
                Toggle("启用音频通道", isOn: $controller.config.enableAudio)
                if controller.config.enableAudio {
                    Toggle(isOn: Binding(
                        get: { controller.isMuted },
                        set: { if $0 != controller.isMuted { controller.toggleMute() } }
                    )) {
                        HStack(spacing: 8) {
                            Text("临时静音")
                            Text("⇧⌘M").foregroundStyle(.secondary)
                        }
                    }
                    percentSlider("相对音量", value: $controller.config.volumeBoost, range: 0.5...1.8)
                        .onChange(of: controller.config.volumeBoost) { _, gain in
                            controller.audioClient.setVolumeGain(controller.isMuted ? 0 : gain)
                        }
                    Button("恢复默认音量并校准") {
                        controller.config.volumeBoost = 1
                        saveChanges()
                        Task { await controller.calibrateMaxVolume() }
                    }
                    .disabled(!controller.state.isStreaming)
                }
            } header: {
                heading("声音 · 48 kHz 立体声", "waveform")
            } footer: {
                Text(controller.config.enableAudio
                     ? "临时静音保留音频连接。100% 为默认音量，不改变 Mac 系统音量。"
                     : "音频通道已关闭。重新启用后可用 ⇧⌘M 快速静音。")
            }
        }
    }

    private var windowTab: some View {
        Form {
            Section {
                Toggle("横屏播放时自动进入全屏", isOn: $controller.config.autoFullScreenOnLandscape)
                Picker("横屏画面比例", selection: $controller.config.landscapeDisplayMode) {
                    ForEach(RuntimeConfig.LandscapeDisplayMode.allCases) { Text($0.title).tag($0) }
                }
                Picker("隐藏或最小化后", selection: $controller.config.backgroundPolicy) {
                    ForEach(RuntimeConfig.BackgroundPolicy.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: controller.config.backgroundPolicy) { _, _ in saveChanges() }
                if controller.config.backgroundPolicy != .play {
                    Toggle("窗口完全被遮住 5 秒后也待机", isOn: $controller.config.pauseWhenCovered)
                        .onChange(of: controller.config.pauseWhenCovered) { _, _ in saveChanges() }
                }
                Toggle("窗口置顶", isOn: $controller.config.alwaysOnTop)
                    .onChange(of: controller.config.alwaysOnTop) { _, _ in saveChanges() }
            } header: {
                heading("窗口与全屏", "macwindow")
            } footer: {
                Text("待机会暂停播放。释放内存后，再打开窗口会重新启动红果，可能回到首页。")
            }

            Section {
                Picker("关闭窗口时", selection: $controller.config.keepAliveInDockOnClose) {
                    Text("退出红果漫剧").tag(false)
                    Text("暂停并待机").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .onChange(of: controller.config.keepAliveInDockOnClose) { _, _ in saveChanges() }
            } header: {
                heading("点红色关闭按钮或按 ⌘W", "xmark.circle")
            } footer: {
                Text(controller.config.keepAliveInDockOnClose
                     ? "待机时仍占用内存。点程序坞图标继续播放，按 ⌘Q 完全退出。"
                     : "退出会关闭模拟器并释放内存。想稍后继续，可按 ⇧⌘H 暂停并待机。")
            }

            Section {
                Grid(horizontalSpacing: 30, verticalSpacing: 10) {
                    shortcutRow("全屏", "⌃⌘F", "画面比例", "⌘E")
                    shortcutRow("窗口置顶", "⌘T", "暂停并待机", "⇧⌘H")
                    shortcutRow("临时静音", "⇧⌘M", "剧内 1080P", "⇧⌘1")
                    shortcutRow("上一集 / 下一集", "↑ / ↓", "播放 / 暂停", "空格")
                    shortcutRow("横屏快退 / 快进", "← / →", "返回", "Esc / 右键")
                    shortcutRow("关闭窗口", "⌘W", "退出", "⌘Q")
                }
                .padding(.vertical, 4)
            } header: {
                heading("快捷键", "keyboard")
            } footer: {
                Text("触控板双指滑动可滚动或切集，输入框支持直接使用 Mac 原生中文输入法。键盘和耳机的媒体键也能控制播放。")
            }
        }
    }

    private func shortcutRow(_ first: String, _ firstKey: String, _ second: String, _ secondKey: String) -> some View {
        GridRow {
            LabeledContent(first) { Text(firstKey) }
            LabeledContent(second) { Text(secondKey) }
        }
        .font(.callout)
    }

    private var managementTab: some View {
        Form {
            Section {
                Picker("画布分辨率", selection: $controller.config.resolution) {
                    ForEach(RuntimeConfig.ResolutionPreset.allCases) { Text($0.title).tag($0) }
                }
                Picker("处理器", selection: $controller.config.cpuCores) {
                    ForEach(Set([2, 4, 6, 8, controller.config.cpuCores]).sorted(), id: \.self) { count in
                        Text("\(count) 核").tag(count)
                    }
                }
                Picker("内存", selection: $controller.config.ramMB) {
                    ForEach(Set([2560, 3072, 4096, 6144, 8192, controller.config.ramMB]).sorted(), id: \.self) { mb in
                        Text(mb == 2560 ? "2.5 GB（推荐）" : mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                    }
                }
                LabeledContent("Android 预编译") {
                    Text(controller.compilationStatus)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("使用推荐配置") { controller.config.useRecommendedResources() }
                    Spacer()
                    Button("应用并重启模拟器") {
                        finish()
                        Task { await controller.restartKernelAndStream() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .disabled(!controller.state.isStreaming || controller.isCheckingUpdate)
            } header: {
                heading("画布与性能", "cpu")
            } footer: {
                Text("推荐 900 × 1800、2 核、2.5 GB。内存值仅指分配给 Android 的容量。重启模拟器后生效，剧集清晰度可在播放器内选择。")
            }

            Section {
                LabeledContent("当前版本") {
                    Text(controller.installedVersion.map { "v\($0)" } ?? "正在读取…")
                }
                HStack {
                    Button(controller.isCheckingUpdate ? "正在检查…" : "从官网检查并升级") {
                        finish()
                        Task { await controller.checkAndUpdateFromOfficialSite() }
                    }
                    Button("导入本地 APK…", action: chooseLocalAPK)
                }
                .disabled(!controller.canUpdate)
            } header: {
                heading("红果 Android 应用", "arrow.down.app")
            }

            Section {
                Button("备份账户与观看记录") {
                    finish()
                    Task { await controller.backupUserAccountData() }
                }
            } header: {
                heading("本地备份", "externaldrive")
            } footer: {
                Text("备份可能包含登录凭据和个人记录，请妥善保管。")
            }
        }
    }

    private var diagnosticsTab: some View {
        VStack(spacing: 12) {
            HStack {
                heading("播放状态", "waveform.path.ecg")
                Spacer()
                Button(action: copySummary) {
                    Label(copied ? "已复制" : "复制诊断摘要", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)
                .help("只复制版本与播放统计到这台 Mac，不含日志或账户信息。")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copied = false }
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                ForEach(diagnostics, id: \.self) { line in Text(verbatim: line) }
            }
            .font(.callout.monospacedDigit())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .task(id: controller.isInStandby) {
                resourceSummary = nil
                videoSummary = nil
                guard !controller.isInStandby else { return }
                var previous = controller.playbackResources()
                var frames = controller.metalRenderer.stats().presented
                var time = ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    let current = controller.playbackResources()
                    let now = ProcessInfo.processInfo.systemUptime
                    let count = controller.metalRenderer.stats().presented
                    if let previous, let current, let cpu = current.cpuPercent(since: previous) {
                        resourceSummary = String(format: "客户端与模拟器合计 · CPU %.1f%% · 内存 %.2f GiB",
                                                 cpu, Double(current.footprint) / 1_073_741_824)
                    } else { resourceSummary = nil }
                    videoSummary = count >= frames && now > time
                        ? String(format: "绘制 %.1f 帧/秒", Double(count - frames) / (now - time)) : nil
                    frames = count
                    time = now
                    previous = current
                }
            }

            HStack {
                heading("运行日志", "list.bullet.rectangle")
                Text("\(controller.logs.count) 条").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("清空") { controller.logs.removeAll() }
                    .buttonStyle(.link)
                    .disabled(controller.logs.isEmpty)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(controller.logs.enumerated().reversed()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                if controller.logs.isEmpty { Text("暂无日志").foregroundStyle(.secondary) }
            }
            Text("摘要只复制到本机剪贴板，不含日志或账户信息。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
    }

    private var diagnostics: [String] {
        let video = controller.metalRenderer.stats()
        var lines = [String]()
        if let resourceSummary { lines.append(resourceSummary) }
        let rate = videoSummary.map { " · " + $0 } ?? ""
        lines.append("画布 \(video.width) × \(video.height)\(rate)")
        lines.append("已呈现 \(video.presented) · 过滤重复 \(video.unchanged) · 替换或跳过 \(video.dropped)")
        if let source = controller.audioClient.source, let audio = controller.audioClient.stats() {
            lines.append("\(source.rawValue)   ·   缓冲 \(audio.available / 48) ms   ·   欠载 \(audio.underruns)   ·   重同步 \(audio.resyncs)")
        } else {
            lines.append(controller.config.enableAudio ? "音频尚未连接" : "音频通道已关闭")
        }
        return lines
    }

    private func copySummary() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let lines = ["红果漫剧 Mac \(version)", "Android 应用 \(controller.installedVersion ?? "未连接")"] + diagnostics
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        copied = board.setString(lines.joined(separator: "\n"), forType: .string)
    }

    private func chooseLocalAPK() {
        let panel = NSOpenPanel()
        panel.title = "选择红果漫剧官方 APK"
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            finish()
            Task { await controller.importAndInstallLocalAPK(url) }
        }
    }
}
