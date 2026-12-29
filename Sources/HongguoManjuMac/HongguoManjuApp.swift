import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var controller: HongguoController?
    private var waitingForShutdown = false

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let controller else { return true }
        if controller.config.keepAliveInDockOnClose {
            controller.enterStandby()
        } else {
            // A MenuBarExtra can keep the process alive after the last window.
            // Send a real quit request for both the close button and ⌘W.
            NSApp.terminate(nil)
        }
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !waitingForShutdown else { return false }
        controller?.wakeFromStandby()
        return true
    }

    func applicationDidUnhide(_ notification: Notification) {
        controller?.resumeStandbyIfNeeded()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !waitingForShutdown else { return .terminateLater }
        guard let shutdown = controller?.beginShutdownForTermination() else { return .terminateNow }
        waitingForShutdown = true
        shutdown.whenFinished { [weak self] in
            self?.waitingForShutdown = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Also cover a system shutdown that skipped the deferred quit callback.
        controller?.beginShutdownForTermination()?.waitIfNeeded()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Standby has no closed windows. If SwiftUI already closed the window,
        // never leave an unreachable menu-only process behind.
        true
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
            CommandGroup(after: .appInfo) {
                Button(controller.availableMacClientRelease.map { "下载 Mac 客户端 v\($0.version)…" } ?? "检查 Mac 客户端更新…") {
                    if controller.availableMacClientRelease != nil {
                        controller.openMacClientDownloadPage()
                    } else {
                        Task { await controller.checkMacClientUpdate(userInitiated: true) }
                    }
                }
                .disabled(controller.macClientUpdateStatus == .checking)
            }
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
                Button(controller.isMuted ? "取消静音" : "静音") { controller.toggleMute() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(!controller.config.enableAudio)
                Button("暂停 / 播放") { controller.togglePlayPause() }
                Button("返回") { controller.handleSmartBack() }
                Divider()
                Button("macOS 原生全屏") { controller.toggleNativeFullScreen() }
                    .keyboardShortcut("f", modifiers: [.command, .control])
                Button("选择剧内 1080P") { controller.selectHD() }
                    .keyboardShortcut("1", modifiers: [.command, .shift])
                Button("切换横屏画面比例") { controller.toggleVideoFillMode() }
                    .keyboardShortcut("e", modifiers: [.command])
                Button("置顶小窗") { controller.toggleAlwaysOnTop() }
                    .keyboardShortcut("t", modifiers: [.command])
                Button("暂停并待机") { controller.enterStandby() }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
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
                .disabled(!controller.canUpdate)
            }
        }

        MenuBarExtra("红果漫剧", systemImage: "play.tv.fill") {
            MenuBarView(controller: controller)
        }
    }
}
