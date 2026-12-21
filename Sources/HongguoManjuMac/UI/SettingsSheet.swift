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
                Text("无损画质与全屏").tag(0)
                Text("账户与更新").tag(1)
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
        .frame(width: 490, height: 480)
    }

    private var playbackTab: some View {
        Form {
            Section("macOS 原生全屏（零四面黑框）") {
                Toggle("点击剧内「全屏观看」自动切入 macOS 原生全屏", isOn: $controller.config.autoFullScreenOnLandscape)
                Toggle("横屏全屏自动裁切左右留白至真 16:9 满宽（推荐）", isOn: $controller.config.autoCropLandscapeTo169)
                Toggle("全屏时彻底无黑边铺满 16:10 屏幕（快捷键 ⌘E）", isOn: $controller.config.fillEntireScreenInFullScreen)
                Toggle("默认窗口置顶（摸鱼小窗）", isOn: $controller.config.alwaysOnTop)
                Toggle("开启立体声音频", isOn: $controller.config.enableAudio)
            }

            Section("Direct Metal 零压缩显存画质（无 H.264 模糊）") {
                Picker("无损渲染分辨率", selection: $controller.config.resolution) {
                    ForEach(RuntimeConfig.ResolutionPreset.allCases) { r in
                        Text(r.title).tag(r)
                    }
                }
                Text("画面通过 M 芯片共享显存（MMAP RGBA8888）零压缩直出至 Apple Metal，彻底无视频压缩模糊。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("应用分辨率并重启内核（保留登录态）") {
                    controller.saveConfig()
                    dismiss()
                    Task { await controller.restartKernelAndStream() }
                }
            }

            Section("快捷键速查") {
                LabeledContent("触控板双指上下滑") { Text("1:1 跟手切集 / 滚动").foregroundStyle(.secondary) }
                LabeledContent("↑ / ↓ / 空格") { Text("上一集 / 下一集 / 暂停").foregroundStyle(.secondary) }
                LabeledContent("Esc / 右键") { Text("智能返回（永不退回安卓桌面）").foregroundStyle(.secondary) }
                LabeledContent("⌃⌘F / ⌘E") { Text("macOS 原生全屏 / 零黑边铺满").foregroundStyle(.secondary) }
                LabeledContent("⌘T / ⌘V") { Text("置顶小窗 / 粘贴验证码").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }

    private var updateAndEnvTab: some View {
        Form {
            Section("账户登录持久化（退出软件绝不掉登录）") {
                Text("退出软件时自动同步落盘 /data 持久化镜像，账号登录态、收藏与观看进度永久保留。")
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

            Section("M 芯片算力配额") {
                Picker("CPU 性能核数", selection: $controller.config.cpuCores) {
                    Text("6 核（推荐）").tag(6)
                    Text("8 核（满血性能）").tag(8)
                    Text("4 核（省电）").tag(4)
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
