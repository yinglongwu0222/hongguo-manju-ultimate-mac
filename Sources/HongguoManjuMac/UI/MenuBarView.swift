import SwiftUI

struct MenuBarView: View {
    @ObservedObject var controller: HongguoController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("红果漫剧 macOS 专版")
                .font(.headline)
            Text(controller.phase.label)
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            if controller.phase == .running {
                Button("打开 / 切回红果窗口") {
                    Task { await controller.relaunchHongguoInsideKernel() }
                }
                Button("下一集") {
                    Task { await controller.nextEpisode() }
                }
                Button("上一集") {
                    Task { await controller.previousEpisode() }
                }
                Button("暂停 / 播放") {
                    Task { await controller.togglePlayPause() }
                }
                Divider()
                Button(controller.config.orientation == .landscape ? "切换为竖屏" : "切换为横屏") {
                    Task { await controller.toggleOrientation() }
                }
                Button(controller.config.alwaysOnTop ? "取消置顶小窗" : "开启置顶小窗") {
                    controller.toggleAlwaysOnTop()
                }
                Divider()
                Button("安全关闭后台内核") {
                    Task { await controller.stopAll() }
                }
            } else {
                Button("一键启动红果漫剧") {
                    Task { await controller.startHongguo() }
                }
                .disabled(controller.phase.isBusy)
            }

            Divider()
            Button("显示主控台") {
                NSApp.activate(ignoringOtherApps: true)
                for win in NSApp.windows where win.canBecomeMain {
                    win.makeKeyAndOrderFront(nil)
                }
            }
            Button("退出红果漫剧") {
                NSApp.terminate(nil)
            }
        }
        .padding(8)
    }
}
