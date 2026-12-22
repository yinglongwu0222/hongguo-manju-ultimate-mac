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
            Section("零电流声立体声音频引擎（自适应时钟同步 · 对齐主流视频响度）") {
                Toggle("开启零电流声立体声直出（连续环形缓冲）", isOn: $controller.config.enableAudio)
                HStack {
                    Text("相对响度")
                    Slider(value: $controller.config.volumeBoost, in: 0.5...1.8, step: 0.05) {
                        Text("相对响度")
                    }
                    .onChange(of: controller.config.volumeBoost) { _, newVal in
                        controller.audioClient.setVolumeGain(newVal)
                    }
                    Text("\(Int(controller.config.volumeBoost * 100))%")
                        .monospacedDigit()
                        .frame(width: 46, alignment: .trailing)
                }
                Text("100% 即与 YouTube / B 站同系统音量持平，滑动实时生效无需重启。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("一键校准至标准响度") {
                    controller.config.volumeBoost = 1.0
                    controller.saveConfig()
                    Task { await controller.calibrateMaxVolume() }
                }
            }

            Section("视网膜超清放大 + 动漫锐化（Catmull-Rom + CAS · 0% CPU）") {
                Toggle("开启视网膜超清放大与动漫锐化（推荐）", isOn: $controller.config.enableCasSharpening)
                    .onChange(of: controller.config.enableCasSharpening) { _, on in
                        controller.metalRenderer.sharpenStrength = on ? Float(controller.config.casStrength) : 0
                    }
                if controller.config.enableCasSharpening {
                    HStack {
                        Text("锐化强度")
                        Slider(value: $controller.config.casStrength, in: 0.1...1.0, step: 0.05) {
                            Text("锐化强度")
                        }
                        .onChange(of: controller.config.casStrength) { _, val in
                            controller.metalRenderer.sharpenStrength = Float(val)
                        }
                        Text("\(Int(controller.config.casStrength * 100))%")
                            .monospacedDigit()
                            .frame(width: 46, alignment: .trailing)
                    }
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
                Toggle("点红叉关闭窗口时后台静默待机（点击程序坞 0.1 秒秒开）", isOn: $controller.config.keepAliveInDockOnClose)
            }

            Section("无损渲染分辨率（已升级默认真 1080P / 可选 2K）") {
                Picker("无损渲染档位", selection: $controller.config.resolution) {
                    ForEach(RuntimeConfig.ResolutionPreset.allCases) { r in
                        Text(r.title).tag(r)
                    }
                }
                Text("统一内存零拷贝直出显卡，四档均为 18:9 比例，完整保留剧内「全屏观看」按钮；推荐真 1080P 或 2K 媲美手机清晰度。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("应用分辨率并重启内核（保留登录态）") {
                    controller.saveConfig()
                    dismiss()
                    Task { await controller.restartKernelAndStream() }
                }
            }

            Section("快捷键与硬件媒体键") {
                LabeledContent("触控板双指滑 / 轻拂") { Text("1:1 物理跟手 + 原生惯性切集").foregroundStyle(.secondary) }
                LabeledContent("↑ / ↓ / 空格 / ⏯ 媒体键") { Text("上下集 / 暂停播放（支持 AirPods）").foregroundStyle(.secondary) }
                LabeledContent("横屏 ← / →") { Text("快退 / 快进").foregroundStyle(.secondary) }
                LabeledContent("Esc / 右键") { Text("智能返回（永不退回安卓桌面）").foregroundStyle(.secondary) }
                LabeledContent("⌃⌘F / ⌘E") { Text("macOS 原生全屏（自动隐藏指针）/ 铺满").foregroundStyle(.secondary) }
                LabeledContent("⌘T / ⌥⌘H / ⌘Q") { Text("置顶小窗 / 老板键秒藏 / 保存并退出").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }

    private var updateAndEnvTab: some View {
        Form {
            Section("账户登录持久化（退出软件绝不掉登录）") {
                Text("按 ⌘Q 退出时自动执行 sync 落盘持久化 /data 镜像，下次打开 100% 保持登录状态与追剧进度。")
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

            Section("M 芯片满血算力配额（已禁用 App Nap 降频）") {
                Picker("CPU 性能核数", selection: $controller.config.cpuCores) {
                    Text("8 核（M Pro/Max 满血推荐）").tag(8)
                    Text("6 核（均衡）").tag(6)
                    Text("4 核（轻载省电）").tag(4)
                }
                Picker("内存配额", selection: $controller.config.ramMB) {
                    Text("6 GB（推荐）").tag(6144)
                    Text("8 GB（大内存满血）").tag(8192)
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
