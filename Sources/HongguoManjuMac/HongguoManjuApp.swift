import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: HongguoController?

    func applicationWillTerminate(_ notification: Notification) {
        controller?.synchronousShutdownForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct HongguoManjuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = HongguoController()

    var body: some Scene {
        WindowGroup("红果漫剧") {
            TheaterWindowView(controller: controller)
                .onAppear {
                    appDelegate.controller = controller
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 430, height: 860)
        .commands {
            CommandMenu("观剧控制") {
                Button("下一集") { controller.nextEpisode() }
                Button("上一集") { controller.previousEpisode() }
                Button("暂停 / 播放") { controller.togglePlayPause() }
                Button("返回") { controller.handleSmartBack() }
                Divider()
                Button("macOS 原生全屏") { controller.toggleNativeFullScreen() }
                    .keyboardShortcut("f", modifiers: [.command, .control])
                Button("全屏铺满 / 原比例") { controller.toggleVideoFillMode() }
                    .keyboardShortcut("e", modifiers: [.command])
                Button("置顶小窗") { controller.toggleAlwaysOnTop() }
                    .keyboardShortcut("t", modifiers: [.command])
                Button("强制旋转屏幕") { controller.toggleRotate() }
                    .keyboardShortcut("r", modifiers: [.command])
                Divider()
                Button("从官网检查更新红果") {
                    Task { await controller.checkAndUpdateFromOfficialSite() }
                }
                .keyboardShortcut("u", modifiers: [.command])
            }
        }

        MenuBarExtra("红果漫剧", systemImage: "play.tv.fill") {
            MenuBarView(controller: controller)
        }
    }
}
