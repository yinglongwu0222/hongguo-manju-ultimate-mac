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
                Text("画质与体验").tag(0)
                Text("红果更新与环境").tag(1)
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
        .frame(width: 480, height: 480)
    }

    private var playbackTab: some View {
        Form {
            Section("macOS 全屏与窗口") {
                Toggle("点击「全屏观看」自动进入 macOS 原生全屏", isOn: $controller.config.autoFullScreenOnLandscape)
                Toggle("全屏时无黑边铺满整块屏幕（裁切适配 16:10）", isOn: $controller.config.fillEntireScreenInFullScreen)
                Toggle("默认窗口置顶（摸鱼小窗）", isOn: $controller.config.alwaysOnTop)
                Toggle("开启音频输出", isOn: $controller.config.enableAudio)
            }

            Section("画面清晰度（1080P 原画零缩水）") {
                Picker("虚拟画布比例", selection: $controller.config.resolution) {
                    ForEach(RuntimeConfig.ResolutionPreset.allCases) { r in
                        Text(r.title).tag(r)
                    }
                }
                Picker("视频流输出", selection: $controller.config.streamQuality) {
                    ForEach(RuntimeConfig.StreamQuality.allCases) { q in
                        Text(q.title).tag(q)
                    }
                }
                Picker("码率", selection: $controller.config.videoBitrateMbps) {
                    Text("16 Mbps（高清）").tag(16)
                    Text("24 Mbps（极清原画推荐）").tag(24)
                    Text("32 Mbps（无损感）").tag(32)
                }
                Button("应用画质并刷新画面") {
                    controller.saveConfig()
                    dismiss()
                    Task { await controller.reconnectStream() }
                }
            }

            Section("快捷键速查") {
                LabeledContent("触控板双指上下滑") { Text("跟手切集 / 滚动").foregroundStyle(.secondary) }
                LabeledContent("↑ / ↓ 方向键") { Text("上一集 / 下一集").foregroundStyle(.secondary) }
                LabeledContent("空格 / Esc / 右键") { Text("暂停播放 / 返回").foregroundStyle(.secondary) }
                LabeledContent("⌃⌘F / ⌘E") { Text("原生全屏 / 无黑边铺满").foregroundStyle(.secondary) }
                LabeledContent("⌘T / ⌘V") { Text("置顶小窗 / 粘贴验证码").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }

    private var updateAndEnvTab: some View {
        Form {
            Section("红果漫剧官方 APK 更新（保留登录与追剧数据）") {
                LabeledContent("当前版本") {
                    Text(controller.installedVersion.map { "v\($0)" } ?? "读取中...")
                }
                HStack {
                    Button(controller.isCheckingUpdate ? "正在检查..." : "从官网检查并一键升级") {
                        dismiss()
                        Task { await controller.checkAndUpdateFromOfficialSite() }
                    }
                    .disabled(controller.isCheckingUpdate)

                    Button("导入本地 APK...") {
                        chooseLocalAPK()
                    }
                }
                Text("提示：也可直接把新的官方 .apk 文件拖进观剧窗口，自动覆盖升级。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("登录态持久化与数据安全") {
                Text("退出软件会自动同步磁盘并保存快照，登录状态、追剧记录与收藏永久保留。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("立即备份当前登录态与追剧数据") {
                    Task { await controller.backupUserAccountData() }
                }
            }

            Section("底层内核（纯净 AOSP 14 · 零弹窗）") {
                Picker("CPU 核数", selection: $controller.config.cpuCores) {
                    Text("6 核（流畅推流推荐）").tag(6)
                    Text("4 核（省电）").tag(4)
                }
                Picker("内存配额", selection: $controller.config.ramMB) {
                    Text("6 GB（零 Swap 推荐）").tag(6144)
                    Text("4 GB").tag(4096)
                }
                Button("冷重启内核使核数/内存生效") {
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
