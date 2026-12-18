import AppKit
import GeZiCore
import SwiftUI

@MainActor
public final class GeZiAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        MenuBarController.shared.setup(appState: AppState.shared)

        DispatchQueue.main.async {
            if let mainWindow = NSApp.windows.first(where: { !($0 is NSPanel) && $0.identifier?.rawValue != "GeZiWebLoginWindow" }) {
                mainWindow.identifier = NSUserInterfaceItemIdentifier("GeZiMainWindow")
                mainWindow.delegate = self
                mainWindow.title = "鸽子下载"
                mainWindow.setContentSize(NSSize(width: 1080, height: 720))
                mainWindow.center()
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            let win = NSApp.windows.first(where: { $0.identifier?.rawValue == "GeZiMainWindow" })
                ?? NSApp.windows.first(where: { !($0 is NSPanel) && $0.identifier?.rawValue != "GeZiWebLoginWindow" })
            win?.makeKeyAndOrderFront(nil)
        }
        return true
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        let state = AppState.shared
        let hasActive = state.activeDownloadCount > 0 || state.tasks.contains { $0.status == .queued }

        switch state.settings.closeBehavior {
        case .quit:
            NSApp.terminate(nil)
            return true
        case .minimizeToMenuBar:
            sender.orderOut(nil)
            return false
        case .ask:
            if hasActive {
                state.showClosePromptSheet = true
                return false
            }
            NSApp.terminate(nil)
            return true
        }
    }
}

@main
struct GeZiNativeApp: App {
    @NSApplicationDelegateAdaptor(GeZiAppDelegate.self) var appDelegate
    @StateObject private var appState = AppState.shared

    var body: some Scene {
        WindowGroup("鸽子下载") {
            MainWindowView(appState: appState)
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("下载") {
                Button("解析剪贴板链接") {
                    if let str = NSPasteboard.general.string(forType: .string) {
                        appState.shareUrlInput = str
                        appState.selectedTab = .download
                        Task { await appState.parseShareLink() }
                    }
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])

                Button("悬浮小窗") {
                    MiniFloatingWindowController.shared.toggle(appState: appState)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }
    }
}
