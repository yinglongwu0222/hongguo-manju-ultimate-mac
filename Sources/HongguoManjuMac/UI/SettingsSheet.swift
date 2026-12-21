import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var controller: HongguoController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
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

            Form {
                Section("展示模式") {
                    Picker("画面输出方式", selection: $controller.config.displayMode) {
                        ForEach(RuntimeConfig.DisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Text(controller.config.displayMode.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("纯净窗口默认置顶（摸鱼小窗）", isOn: $controller.config.alwaysOnTop)
                    Toggle("无标题栏极简无边框模式", isOn: $controller.config.borderlessWindow)
                    Toggle("转发安卓音频到 Mac 扬声器", isOn: $controller.config.enableAudio)
                }

                Section("画质与性能（M 芯片调优）") {
                    Picker("虚拟屏幕分辨率", selection: $controller.config.resolution) {
                        ForEach(RuntimeConfig.ResolutionPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    Picker("帧率上限", selection: $controller.config.maxFPS) {
                        Text("60 FPS（推荐）").tag(60)
                        Text("30 FPS（更省电）").tag(30)
                    }
                    Picker("画面码率", selection: $controller.config.videoBitrateMbps) {
                        Text("8 Mbps（轻量）").tag(8)
                        Text("16 Mbps（高清推荐）").tag(16)
                        Text("24 Mbps（极致清晰）").tag(24)
                    }
                    Picker("CPU 核心数", selection: $controller.config.cpuCores) {
                        Text("4 核（推荐）").tag(4)
                        Text("6 核（高性能）").tag(6)
                        Text("2 核（低占用）").tag(2)
                    }
                    Picker("内存分配", selection: $controller.config.ramMB) {
                        Text("4 GB（推荐）").tag(4096)
                        Text("6 GB").tag(6144)
                        Text("3 GB").tag(3072)
                    }
                    Picker("GPU 加速模式", selection: $controller.config.gpuMode) {
                        Text("Host Metal 原生加速（推荐）").tag("host")
                        Text("自动（兼容性备选）").tag("auto")
                    }
                }

                Section("目录与数据位置（与客户端分离，更新不丢数据）") {
                    LabeledContent("Android SDK") {
                        Text(controller.envStatus.sdkRoot).font(.caption.monospaced()).lineLimit(1)
                    }
                    LabeledContent("虚拟设备数据") {
                        Text(RuntimeConfig.avdDirectory.path).font(.caption.monospaced()).lineLimit(1)
                    }
                    LabeledContent("APK 缓存") {
                        Text(RuntimeConfig.apkCacheDirectory.path).font(.caption.monospaced()).lineLimit(1)
                    }
                }
            }
            .formStyle(.grouped)

            Text("注：分辨率、CPU、内存和展示模式修改后，会在下次重启内核时生效；纯净窗口置顶与无边框会即时生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 500, height: 560)
    }
}
