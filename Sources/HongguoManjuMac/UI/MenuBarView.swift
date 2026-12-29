import SwiftUI

struct MenuBarView: View {
    @ObservedObject var controller: HongguoController

    var body: some View {
        Button(controller.isInStandby ? "恢复播放" : "显示红果漫剧") {
            controller.wakeFromStandby()
        }
        if !controller.isInStandby {
            Button("暂停并待机") { controller.enterStandby() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Divider()
            Button(controller.isMuted ? "取消静音" : "静音") { controller.toggleMute() }
                .disabled(!controller.config.enableAudio)
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button(controller.isWindowFullScreen ? "退出全屏" : "进入全屏") {
                controller.toggleNativeFullScreen()
            }
            Button(controller.config.alwaysOnTop ? "取消置顶" : "窗口置顶") {
                controller.toggleAlwaysOnTop()
            }
            .disabled(controller.isWindowFullScreen)
            Divider()
            Button("重新连接画面与声音") {
                Task { await controller.reconnectMedia() }
            }
            .disabled(!controller.state.isStreaming)
            Button(controller.availableUpdateVersion.map { "更新红果至 v\($0)" } ?? "检查红果更新…") {
                Task { await controller.checkAndUpdateFromOfficialSite() }
            }
            .disabled(!controller.canUpdate)
        }
        Button(controller.availableMacClientRelease.map { "下载 Mac 客户端 v\($0.version)…" } ?? "检查 Mac 客户端更新…") {
            if controller.availableMacClientRelease != nil {
                controller.openMacClientDownloadPage()
            } else {
                Task { await controller.checkMacClientUpdate(userInitiated: true) }
            }
        }
        .disabled(controller.macClientUpdateStatus == .checking)
        Button("设置…") {
            controller.wakeFromStandby()
            controller.showSettings = true
        }
        Divider()
        Button("退出红果漫剧") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
