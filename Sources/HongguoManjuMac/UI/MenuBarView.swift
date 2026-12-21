import SwiftUI

struct MenuBarView: View {
    @ObservedObject var controller: HongguoController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("红果漫剧 · M 芯片专版")
                .font(.headline)
            Text(controller.phase.label)
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            if controller.phase == .running {
                Button("切回红果剧场") {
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
                Button(controller.config.showFloatingHUD ? "隐藏悬浮玻璃控制条" : "显示悬浮玻璃控制条") {
                    controller.config.showFloatingHUD.toggle()
                    controller.saveConfig()
                }
                Divider()
                Button("安全关闭红果剧场") {
                    Task { await controller.stopAll() }
                }
            } else {
                Button("进入红果剧场") {
                    Task { await controller.startHongguo() }
                }
                .disabled(controller.phase.isBusy)
            }

            Divider()
            Button("显示主控台") {
                controller.showMainWindow()
            }
            Button("退出红果漫剧") {
                NSApp.terminate(nil)
            }
        }
        .padding(8)
    }
}
