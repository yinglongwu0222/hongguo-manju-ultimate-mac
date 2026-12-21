import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @ObservedObject var controller: HongguoController
    @State private var showSettings = false
    @State private var showLogs = false
    @State private var isDropTargeted = false

    private let brandRed = Color(red: 0.96, green: 0.25, blue: 0.26)
    private let brandMint = Color(red: 0.16, green: 0.85, blue: 0.65)

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            ScrollView {
                VStack(spacing: 16) {
                    heroActionCard
                    if controller.phase == .running {
                        remoteControlCard
                    }
                    updateAndAPKCard
                    environmentCard
                    if showLogs {
                        logDrawerCard
                    }
                }
                .padding(20)
            }
            Divider()
            footerBar
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 620, idealHeight: 680)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleAPKDrop(providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(brandRed, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(brandRed.opacity(0.08))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.system(size: 36))
                                .foregroundStyle(brandRed)
                            Text("松开鼠标，立即覆盖安装红果漫剧 APK")
                                .font(.headline)
                        }
                    }
                    .padding(10)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(controller: controller)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [brandRed, Color(red: 1.0, green: 0.45, blue: 0.28)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 44, height: 44)
                Image(systemName: "play.tv.fill")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("红果漫剧")
                        .font(.title2.bold())
                    Text("Apple Silicon 专版")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(brandRed.opacity(0.14), in: Capsule())
                        .foregroundStyle(brandRed)
                }
                Text("官方安卓内核 × M 芯片原生窗口展示 · 开源可维护")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showSettings = true
            } label: {
                Label("设置", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Hero Action Card

    private var heroActionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    Text(controller.phase.label)
                        .font(.headline)
                }

                Spacer()

                if controller.phase == .running {
                    HStack(spacing: 10) {
                        Label(String(format: "CPU %.0f%%", controller.cpuPercent), systemImage: "cpu")
                        Label("\(controller.ramMB) MB", systemImage: "memorychip")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }

            Text(controller.statusNote)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if case .downloadingAPK(let progress) = controller.phase {
                ProgressView(value: progress)
                    .tint(brandRed)
            } else if controller.phase.isBusy {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(brandRed)
            }

            HStack(spacing: 10) {
                if controller.phase == .running {
                    Button {
                        Task { await controller.relaunchHongguoInsideKernel() }
                    } label: {
                        Label(
                            controller.isDisplayWindowActive ? "切回红果漫剧" : "打开观看窗口",
                            systemImage: "play.fill"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(brandRed)
                    .controlSize(.large)

                    Button(role: .destructive) {
                        Task { await controller.stopAll() }
                    } label: {
                        Label("安全关闭", systemImage: "power")
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                } else {
                    Button {
                        Task { await controller.startHongguo() }
                    } label: {
                        Label("一键启动红果漫剧", systemImage: "play.circle.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(brandRed)
                    .controlSize(.large)
                    .disabled(controller.phase.isBusy)
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Dedicated Playback Remote

    private var remoteControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("红果刷剧快捷控制")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("支持菜单栏随时控制")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                remoteButton("上一集", icon: "chevron.up", shortcut: "⌘↑") {
                    Task { await controller.previousEpisode() }
                }
                remoteButton("暂停/播放", icon: "playpause.fill", shortcut: "⌘P") {
                    Task { await controller.togglePlayPause() }
                }
                remoteButton("下一集", icon: "chevron.down", shortcut: "⌘↓") {
                    Task { await controller.nextEpisode() }
                }
                remoteButton("返回", icon: "arrow.uturn.backward", shortcut: "⌘[") {
                    Task { await controller.goBack() }
                }
            }

            HStack(spacing: 10) {
                Picker("屏幕方向", selection: Binding(
                    get: { controller.config.orientation },
                    set: { mode in Task { await controller.setOrientation(mode) } }
                )) {
                    ForEach(RuntimeConfig.OrientationMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    controller.toggleAlwaysOnTop()
                } label: {
                    Label(
                        controller.config.alwaysOnTop ? "已置顶" : "置顶小窗",
                        systemImage: controller.config.alwaysOnTop ? "pin.fill" : "pin"
                    )
                }
                .buttonStyle(.bordered)
                .tint(controller.config.alwaysOnTop ? brandRed : nil)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func remoteButton(_ title: String, icon: String, shortcut: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.caption2)
                Text(shortcut)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
    }

    // MARK: - APK Update Card

    private var updateAndAPKCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("红果安卓内核更新（保留账号与追剧数据）", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let ver = controller.installedVersion {
                    Text("已安装 v\(ver)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(brandMint.opacity(0.2), in: Capsule())
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await controller.checkOfficialAPKUpdate() }
                } label: {
                    Label(
                        controller.isCheckingUpdate ? "正在查官网..." : "检查官网新版",
                        systemImage: "magnifyingglass"
                    )
                }
                .buttonStyle(.bordered)
                .disabled(controller.isCheckingUpdate || controller.phase.isBusy)

                Button {
                    Task { await controller.updateFromOfficialSite() }
                } label: {
                    Label("官网下载并升级", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(brandMint)
                .disabled(controller.phase.isBusy)

                Button {
                    chooseLocalAPK()
                } label: {
                    Label("导入本地 APK", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .disabled(controller.phase.isBusy)
            }

            if let latest = controller.latestOfficialRelease {
                Text("官网最新版本：v\(latest.parsedVersion ?? latest.filename)（直接从 yuyuedushu.com 官方分发链接拉取，也可直接把 .apk 拖进此窗口）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("也可直接将官方红果漫剧 .apk 文件拖拽到此窗口，自动执行覆盖安装与 ARM64 预编译。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Environment Health Card

    private var environmentCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("M 芯片底层环境自检", systemImage: "checkmark.shield.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("重新检测") {
                    controller.refreshEnvironment()
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                envRow("Apple Silicon ARM64", ok: controller.envStatus.isAppleSilicon)
                envRow("OpenJDK 17", ok: controller.envStatus.javaHome != nil)
                envRow("Google ARM64 引擎", ok: controller.envStatus.emulatorPath != nil && controller.envStatus.adbPath != nil)
                envRow("Android 14 ARM64 镜像", ok: controller.envStatus.hasARM64Image)
                envRow("红果专用虚拟设备", ok: controller.envStatus.hasAVD)
                envRow("Metal 画面桥接 (scrcpy)", ok: controller.envStatus.scrcpyPath != nil)
            }

            if !controller.envStatus.missingSummary.isEmpty {
                Button {
                    Task { await controller.bootstrapEnvironment() }
                } label: {
                    Label("一键补全缺失环境（\(controller.envStatus.missingSummary.count) 项）", systemImage: "wrench.and.screwdriver.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.phase.isBusy)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func envRow(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? .green : .orange)
                .font(.caption)
            Text(title)
                .font(.caption)
                .lineLimit(1)
            Spacer()
        }
    }

    // MARK: - Log Drawer

    private var logDrawerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("运行日志")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button("清空") {
                    controller.logs.removeAll()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(controller.logs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 130)
        }
        .padding(12)
        .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Text("包名：\(RuntimeConfig.androidPackageName) · 模式：\(controller.config.displayMode.title)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Button(showLogs ? "收起日志" : "查看日志") {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showLogs.toggle()
                }
            }
            .buttonStyle(.link)
            .font(.caption)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Helpers

    private var statusColor: Color {
        switch controller.phase {
        case .running: return .green
        case .error: return .red
        case .idle: return .secondary
        default: return .orange
        }
    }

    private func chooseLocalAPK() {
        let panel = NSOpenPanel()
        panel.title = "选择官方红果漫剧 APK 安装包"
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await controller.importAndInstallLocalAPK(url) }
        }
    }

    private func handleAPKDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                Task { @MainActor in
                    await controller.importAndInstallLocalAPK(url)
                }
            } else if let url = item as? URL {
                Task { @MainActor in
                    await controller.importAndInstallLocalAPK(url)
                }
            }
        }
        return true
    }
}
