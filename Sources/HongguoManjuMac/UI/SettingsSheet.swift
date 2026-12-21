import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var controller: HongguoController
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("红果漫剧专版设置")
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
                Text("流畅度与画面").tag(0)
                Text("环境与更新").tag(1)
                Text("运行日志").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)

            Divider()

            Group {
                if selectedTab == 0 {
                    performanceTab
                } else if selectedTab == 1 {
                    environmentTab
                } else {
                    logsTab
                }
            }
        }
        .frame(width: 520, height: 540)
    }

    private var performanceTab: some View {
        Form {
            Section("渲染管线（决定丝滑度的核心）") {
                Picker("画面输出模式", selection: $controller.config.displayMode) {
                    ForEach(RuntimeConfig.DisplayMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Text(controller.config.displayMode.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("刷新率 (VSync)", selection: $controller.config.refreshRateHz) {
                    Text("60 Hz 稳帧丝滑（推荐）").tag(60)
                    Text("90 Hz 尝试高刷").tag(90)
                }

                Picker("虚拟画布分辨率", selection: $controller.config.resolution) {
                    ForEach(RuntimeConfig.ResolutionPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
            }

            Section("M 芯片硬件资源分配") {
                Picker("CPU 性能核心", selection: $controller.config.cpuCores) {
                    Text("4 核（低中断开销推荐）").tag(4)
                    Text("6 核（多任务高并发）").tag(6)
                }
                Picker("内存配额", selection: $controller.config.ramMB) {
                    Text("6 GB（零 Swap 抖动推荐）").tag(6144)
                    Text("4 GB（轻量）").tag(4096)
                }
                Text("内核已切换至纯净 AOSP Android 14（原生 GLES 3.0 Metal、零 Google 弹窗、无打孔边框）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("macOS 原生交互") {
                Toggle("观剧时显示 macOS 磨砂玻璃悬浮控制条", isOn: $controller.config.showFloatingHUD)
                Toggle("进入剧场后自动隐藏主控台窗口", isOn: $controller.config.autoHideMainWindowWhenRunning)
                if controller.config.displayMode == .pureWindow {
                    Toggle("悬浮小窗默认置顶", isOn: $controller.config.alwaysOnTop)
                    Toggle("无标题栏无边框模式", isOn: $controller.config.borderlessWindow)
                }
            }

            if controller.phase == .running {
                Section {
                    Button("立即冷重启内核使新性能参数生效") {
                        controller.saveConfig()
                        dismiss()
                        Task { await controller.restartWithCurrentPerformanceConfig() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var environmentTab: some View {
        Form {
            Section("红果漫剧 APK 版本") {
                LabeledContent("当前已安装") {
                    Text(controller.installedVersion.map { "v\($0)" } ?? "未检测（启动后读取）")
                }
                HStack {
                    Button(controller.isCheckingUpdate ? "正在查询官网..." : "检查官网最新版") {
                        Task { await controller.checkOfficialAPKUpdate() }
                    }
                    .disabled(controller.isCheckingUpdate)
                    Button("一键从官网覆盖升级") {
                        dismiss()
                        Task { await controller.updateFromOfficialSite() }
                    }
                    .disabled(controller.phase.isBusy)
                }
            }

            Section("Apple Silicon 底层依赖自检") {
                envLine("Apple Silicon ARM64", ok: controller.envStatus.isAppleSilicon)
                envLine("OpenJDK 17", ok: controller.envStatus.javaHome != nil)
                envLine("Google ARM64 Emulator & ADB", ok: controller.envStatus.emulatorPath != nil && controller.envStatus.adbPath != nil)
                envLine("Pure AOSP Android 14 ARM64 镜像", ok: controller.envStatus.hasARM64Image)
                envLine("红果专用虚拟设备", ok: controller.envStatus.hasAVD)
                envLine("scrcpy 悬浮窗组件", ok: controller.envStatus.scrcpyPath != nil)

                if !controller.envStatus.missingSummary.isEmpty {
                    Button("一键补全缺失环境") {
                        dismiss()
                        Task { await controller.bootstrapEnvironment() }
                    }
                }
            }

            Section("独立数据目录（升级 App 不丢数据）") {
                LabeledContent("Android SDK") { Text(controller.envStatus.sdkRoot).font(.caption.monospaced()).lineLimit(1) }
                LabeledContent("虚拟设备") { Text(RuntimeConfig.avdDirectory.path).font(.caption.monospaced()).lineLimit(1) }
                LabeledContent("APK 缓存") { Text(RuntimeConfig.apkCacheDirectory.path).font(.caption.monospaced()).lineLimit(1) }
            }
        }
        .formStyle(.grouped)
    }

    private var logsTab: some View {
        VStack(spacing: 8) {
            HStack {
                Text("共 \(controller.logs.count) 条日志")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if controller.phase == .running {
                    Text(String(format: "CPU %.0f%% · RAM %d MB", controller.cpuPercent, controller.ramMB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("清空") { controller.logs.removeAll() }
                    .buttonStyle(.link)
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

    private func envLine(_ title: String, ok: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
        }
    }
}
