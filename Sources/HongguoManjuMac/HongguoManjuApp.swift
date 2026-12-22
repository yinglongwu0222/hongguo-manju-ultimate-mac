import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var controller: HongguoController?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let controller else { return true }
        if controller.config.keepAliveInDockOnClose {
            Task { @MainActor in
                controller.enterStandby()
            }
            return false
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let controller {
            Task { @MainActor in
                controller.wakeFromStandby()
            }
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.synchronousShutdownForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let controller else { return true }
        return !controller.config.keepAliveInDockOnClose
    }
}

@main
struct HongguoManjuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = HongguoController()

    var body: some Scene {
        Window("红果漫剧", id: "theater") {
            TheaterWindowView(controller: controller, windowDelegate: appDelegate)
                .onAppear {
                    appDelegate.controller = controller
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 430, height: 860)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("红果漫剧设置…") {
                    controller.wakeFromStandby()
                    controller.showSettings = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("观剧控制") {
                Button("下一集") { controller.nextEpisode() }
                Button("上一集") { controller.previousEpisode() }
                Button("暂停 / 播放") { controller.togglePlayPause() }
                Button("返回") { controller.handleSmartBack() }
                Divider()
                Button("macOS 原生全屏") { controller.toggleNativeFullScreen() }
                    .keyboardShortcut("f", modifiers: [.command, .control])
                Button("选择剧内 1080P") { controller.selectHD() }
                    .keyboardShortcut("1", modifiers: [.command, .shift])
                Button("全屏铺满 / 原比例") { controller.toggleVideoFillMode() }
                    .keyboardShortcut("e", modifiers: [.command])
                Button("置顶小窗") { controller.toggleAlwaysOnTop() }
                    .keyboardShortcut("t", modifiers: [.command])
                Button("老板键：静音秒藏") { controller.enterStandby() }
                    .keyboardShortcut("h", modifiers: [.command, .option])
                Button("强制旋转屏幕") { controller.toggleRotate() }
                    .keyboardShortcut("r", modifiers: [.command])
                Divider()
                Button("校准 Android 媒体音量") {
                    Task { await controller.calibrateMaxVolume() }
                }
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
