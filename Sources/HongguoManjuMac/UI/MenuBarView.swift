import SwiftUI

struct MenuBarView: View {
    @ObservedObject var controller: HongguoController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("红果漫剧 macOS 专版")
                .font(.headline)
            if let ver = controller.installedVersion {
                Text("红果 v\(ver)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            Button("显示红果窗口（0.1 秒唤醒）") {
                controller.wakeFromStandby()
            }
            Button("老板键：静音秒藏 (⌥⌘H)") {
                controller.enterStandby()
            }
            Button(controller.isWindowFullScreen ? "退出 macOS 全屏" : "进入 macOS 原生全屏") {
                controller.toggleNativeFullScreen()
            }
            Button(controller.config.alwaysOnTop ? "取消置顶小窗" : "开启置顶小窗") {
                controller.toggleAlwaysOnTop()
            }
            Divider()
            Button(controller.availableUpdateVersion.map { "发现官网新版 v\($0) · 点击升级" } ?? "从官网检查红果新版") {
                Task { await controller.checkAndUpdateFromOfficialSite() }
            }
            Button("重新连接显存画面") {
                Task { await controller.reconnectMedia() }
            }
            Divider()
            Button("退出红果漫剧") {
                NSApp.terminate(nil)
            }
        }
        .padding(8)
    }
}
