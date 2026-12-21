import SwiftUI
import UniformTypeIdentifiers

/// Clean Apple-cinema style main window — zero cluttered Android developer telemetry on the surface.
/// Technical environment & logs live neatly inside Settings.
struct MainView: View {
    @ObservedObject var controller: HongguoController
    @State private var showSettings = false
    @State private var isDropTargeted = false

    private let brandRed = Color(red: 0.97, green: 0.25, blue: 0.27)
    private let brandOrange = Color(red: 1.0, green: 0.45, blue: 0.25)
    private let brandMint = Color(red: 0.20, green: 0.90, blue: 0.68)

    var body: some View {
        ZStack {
            // Subtle Apple cinema backdrop
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.08, blue: 0.10),
                    Color(red: 0.12, green: 0.09, blue: 0.11)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            Circle()
                .fill(brandRed.opacity(0.18))
                .frame(width: 280, height: 280)
                .blur(radius: 80)
                .offset(x: -140, y: -150)

            Circle()
                .fill(brandMint.opacity(0.12))
                .frame(width: 240, height: 240)
                .blur(radius: 75)
                .offset(x: 150, y: 140)

            VStack(spacing: 22) {
                topBar
                cinemaHero
                primaryCTA
                quickBottomStrip
            }
            .padding(26)
        }
        .frame(width: 440, height: 470)
        .preferredColorScheme(.dark)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleAPKDrop(providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(brandRed, style: StrokeStyle(lineWidth: 2.5, dash: [7]))
                    .background(brandRed.opacity(0.12))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 38))
                                .foregroundStyle(brandRed)
                            Text("松手即可无损升级红果漫剧 APK")
                                .font(.headline)
                        }
                    }
                    .padding(12)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(controller: controller)
        }
    }

    private var topBar: some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text(controller.phase.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.white.opacity(0.08), in: Capsule())

            Spacer()

            Button {
                showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .help("设置、流畅度调优与环境诊断")
        }
    }

    private var cinemaHero: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [brandRed, brandOrange],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 84, height: 84)
                    .shadow(color: brandRed.opacity(0.45), radius: 22, y: 10)

                Image(systemName: "play.fill")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(x: 3)
            }

            VStack(spacing: 6) {
                Text("红果漫剧")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)

                HStack(spacing: 8) {
                    badge("Apple Silicon")
                    badge("\(controller.config.refreshRateHz)Hz Metal")
                    if let ver = controller.installedVersion {
                        badge("v\(ver)", tint: brandMint)
                    }
                }
            }

            Text(controller.statusNote)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.68))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(minHeight: 36)

            if case .downloadingAPK(let progress) = controller.phase {
                ProgressView(value: progress)
                    .tint(brandRed)
                    .padding(.horizontal, 24)
            } else if controller.phase.isBusy {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(brandRed)
                    .padding(.horizontal, 24)
            }
        }
    }

    private var primaryCTA: some View {
        VStack(spacing: 10) {
            if controller.phase == .running {
                HStack(spacing: 10) {
                    Button {
                        Task { await controller.relaunchHongguoInsideKernel() }
                    } label: {
                        Label("切回红果剧场", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(brandRed)

                    Button {
                        Task { await controller.stopAll() }
                    } label: {
                        Image(systemName: "power")
                            .font(.headline)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white.opacity(0.75))
                    .help("保存快照并安全关闭")
                }
            } else {
                Button {
                    Task { await controller.startHongguo() }
                } label: {
                    Label("进入红果剧场", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(brandRed)
                .disabled(controller.phase.isBusy)
            }
        }
    }

    private var quickBottomStrip: some View {
        HStack(spacing: 10) {
            Button {
                Task { await controller.updateFromOfficialSite() }
            } label: {
                Label("官网同步新版", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.bordered)
            .tint(.white.opacity(0.7))
            .disabled(controller.phase.isBusy)

            Button {
                chooseLocalAPK()
            } label: {
                Label("导入 APK", systemImage: "square.and.arrow.down")
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.bordered)
            .tint(.white.opacity(0.7))
            .disabled(controller.phase.isBusy)

            Button {
                showSettings = true
            } label: {
                Label("画质与刷新率", systemImage: "sparkles")
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.bordered)
            .tint(.white.opacity(0.7))
        }
    }

    private func badge(_ text: String, tint: Color = .white) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(tint.opacity(0.9))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private var statusDotColor: Color {
        switch controller.phase {
        case .running: return brandMint
        case .error: return .red
        case .idle: return .white.opacity(0.45)
        default: return .orange
        }
    }

    private func chooseLocalAPK() {
        let panel = NSOpenPanel()
        panel.title = "选择红果漫剧官方 APK"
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
                Task { @MainActor in await controller.importAndInstallLocalAPK(url) }
            } else if let url = item as? URL {
                Task { @MainActor in await controller.importAndInstallLocalAPK(url) }
            }
        }
        return true
    }
}
