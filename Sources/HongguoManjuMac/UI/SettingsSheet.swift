import SwiftUI
import UniformTypeIdentifiers

struct SettingsSheet: View {
    @ObservedObject var controller: HongguoController
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("红果漫剧 · 设置")
                    .font(.title3.bold())
                Spacer()
                Button("完成") {
                    controller.saveConfig()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Picker("", selection: $selectedTab) {
                Text("画质与音量").tag(0)
                Text("账户与性能").tag(1)
                Text("运行日志").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)

            Divider()

            if selectedTab == 0 {
                playbackTab
            } else if selectedTab == 1 {
                updateAndEnvTab
            } else {
                logsTab
            }
        }
        .frame(width: 500, height: 520)
    }

    private var playbackTab: some View {
        Form {
            Section("画面细节") {
                Text("想看更清晰的正片？进入剧内「全屏观看」，轻点画面显示控制栏，按 ⇧⌘1 选择 1080P（如有）。")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                Toggle("自适应锐化", isOn: $controller.config.enableCasSharpening)
                if controller.config.enableCasSharpening {
                    HStack {
                        Text("锐化强度")
                        Slider(value: $controller.config.casStrength, in: 0.1...1.0, step: 0.05)
                        Text(controller.config.casStrength.formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                            .frame(width: 46, alignment: .trailing)
                    }
                }
            }

            Section("立体声 · 48 kHz") {
                Toggle("播放声音", isOn: $controller.config.enableAudio)
                    .onChange(of: controller.config.enableAudio) { _, _ in controller.saveConfig() }
                HStack {
                    Text("相对音量")
                    Slider(value: $controller.config.volumeBoost, in: 0.5...1.8, step: 0.05) {
                        Text("相对音量")
                    }
                    .onChange(of: controller.config.volumeBoost) { _, newVal in
                        controller.audioClient.setVolumeGain(newVal)
                    }
                    Text("\(Int(controller.config.volumeBoost * 100))%")
                        .monospacedDigit()
                        .frame(width: 46, alignment: .trailing)
                }
                Text("100% 为默认音量。拖动滑块可实时调整，不会更改 Mac 系统音量。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("恢复默认音量并校准") {
                    controller.config.volumeBoost = 1.0
                    controller.saveConfig()
                    Task { await controller.calibrateMaxVolume() }
                }
            }

            Section("macOS 原生全屏与窗口") {
                Toggle("点击剧内「全屏观看」自动切入 macOS 原生全屏", isOn: $controller.config.autoFullScreenOnLandscape)
                Picker("横屏全屏画面比例（⌘E 随时切换）", selection: $controller.config.landscapeDisplayMode) {
                    ForEach(RuntimeConfig.LandscapeDisplayMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                Toggle("默认窗口置顶（摸鱼小窗）", isOn: $controller.config.alwaysOnTop)
                Toggle("关闭窗口时暂停并待机，点击程序坞图标恢复", isOn: $controller.config.keepAliveInDockOnClose)
            }

            Section("画布分辨率") {
                Picker("Android 画布", selection: $controller.config.resolution) {
                    ForEach(RuntimeConfig.ResolutionPreset.allCases) { r in
                        Text(r.title).tag(r)
                    }
                }
                Text("画布决定界面分辨率。片源清晰度要在剧内选择，部分剧集最高为 720P。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("应用分辨率并重启内核（保留登录态）") {
                    controller.saveConfig()
                    dismiss()
                    Task { await controller.restartKernelAndStream() }
                }
            }

            Section("快捷键与硬件媒体键") {
                LabeledContent("触控板双指滑 / 轻拂") { Text("滚动或切集").foregroundStyle(.secondary) }
                LabeledContent("↑ / ↓ / 空格 / ⏯ 媒体键") { Text("上下集 / 暂停播放（支持 AirPods）").foregroundStyle(.secondary) }
                LabeledContent("横屏 ← / →") { Text("快退 / 快进").foregroundStyle(.secondary) }
                LabeledContent("Esc / 右键") { Text("返回或收起弹窗").foregroundStyle(.secondary) }
                LabeledContent("⌃⌘F / ⌘E") { Text("macOS 原生全屏（自动隐藏指针）/ 铺满").foregroundStyle(.secondary) }
                LabeledContent("⌘T / ⌥⌘H / ⌘Q") { Text("置顶小窗 / 老板键秒藏 / 保存并退出").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }

    private var updateAndEnvTab: some View {
        Form {
            Section("账户与观看记录") {
                Text("按 ⌘Q 退出时会同步本地数据。备份包含敏感账户信息，请妥善保管。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("立即备份当前登录态与追剧数据") {
                    Task { await controller.backupUserAccountData() }
                }
            }

            Section("红果漫剧官方 APK 更新") {
                LabeledContent("当前版本") {
                    Text(controller.installedVersion.map { "v\($0)" } ?? "读取中...")
                }
                HStack {
                    Button(controller.isCheckingUpdate ? "正在检查..." : "从官网检查并一键升级") {
                        dismiss()
                        Task { await controller.checkAndUpdateFromOfficialSite() }
                    }
                    .disabled(controller.isCheckingUpdate)
                    Button("导入本地 APK...") { chooseLocalAPK() }
                }
            }

            Section("模拟器资源") {
                Picker("虚拟 CPU 核数", selection: $controller.config.cpuCores) {
                    Text("8 核").tag(8)
                    Text("6 核（均衡）").tag(6)
                    Text("4 核（轻载省电）").tag(4)
                }
                Picker("内存配额", selection: $controller.config.ramMB) {
                    Text("6 GB（推荐）").tag(6144)
                    Text("8 GB").tag(8192)
                }
                Button("重启内核使算力配额生效") {
                    controller.saveConfig()
                    dismiss()
                    Task { await controller.restartKernelAndStream() }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var logsTab: some View {
        VStack(spacing: 8) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let video = controller.metalRenderer.stats()
                let audio = controller.audioClient.stats()
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: "画布 \(video.width) × \(video.height)   ·   已呈现 \(video.presented)   ·   替换或跳过 \(video.dropped)")
                    if let audio, let source = controller.audioClient.source {
                        Text(verbatim: "\(source.rawValue)   ·   缓冲 \(audio.available / 48) ms   ·   欠载 \(audio.underruns)   ·   重同步 \(audio.resyncs)")
                    } else {
                        Text(controller.config.enableAudio ? "音频尚未连接" : "声音已关闭")
                    }
                }
                .font(.caption.monospacedDigit())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            HStack {
                Text("共 \(controller.logs.count) 条日志").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("清空") { controller.logs.removeAll() }.buttonStyle(.link)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(controller.logs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
            }
        }
        .padding(.bottom, 12)
    }

    private func chooseLocalAPK() {
        let panel = NSOpenPanel()
        panel.title = "选择红果漫剧官方 APK"
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            dismiss()
            Task { await controller.importAndInstallLocalAPK(url) }
        }
    }
}
