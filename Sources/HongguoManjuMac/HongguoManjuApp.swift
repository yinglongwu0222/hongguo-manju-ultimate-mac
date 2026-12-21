import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: HongguoController?

    func applicationWillTerminate(_ notification: Notification) {
        controller?.synchronousShutdownForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct HongguoManjuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = HongguoController()

    var body: some Scene {
        WindowGroup("红果漫剧") {
            MainView(controller: controller)
                .onAppear {
                    appDelegate.controller = controller
                }
        }
        .windowResizability(.contentSize)
        .commands {
            CommandMenu("红果控制") {
                Button("启动 / 切回红果漫剧") {
                    Task {
                        if controller.phase == .running {
                            await controller.relaunchHongguoInsideKernel()
                        } else {
                            await controller.startHongguo()
                        }
                    }
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Divider()

                Button("上一集") {
                    Task { await controller.previousEpisode() }
                }
                .keyboardShortcut(.upArrow, modifiers: [.command])

                Button("下一集") {
                    Task { await controller.nextEpisode() }
                }
                .keyboardShortcut(.downArrow, modifiers: [.command])

                Button("暂停 / 播放") {
                    Task { await controller.togglePlayPause() }
                }
                .keyboardShortcut("p", modifiers: [.command])

                Button("返回上一页") {
                    Task { await controller.goBack() }
                }
                .keyboardShortcut("[", modifiers: [.command])

                Divider()

                Button("切换竖屏 / 横屏") {
                    Task { await controller.toggleOrientation() }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("切换置顶小窗") {
                    controller.toggleAlwaysOnTop()
                }
                .keyboardShortcut("t", modifiers: [.command])

                Divider()

                Button("检查官网红果更新") {
                    Task { await controller.checkOfficialAPKUpdate() }
                }
                .keyboardShortcut("u", modifiers: [.command])
            }
        }

        MenuBarExtra("红果漫剧", systemImage: "play.tv.fill") {
            MenuBarView(controller: controller)
        }
    }
}
