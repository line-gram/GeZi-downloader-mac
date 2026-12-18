import AppKit
import Combine
import GeZiCore
import SwiftUI

@MainActor
public final class MenuBarController: NSObject {
    public static let shared = MenuBarController()

    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []

    public func setup(appState: AppState) {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "鸽子下载")
            btn.imagePosition = .imageLeading
            btn.title = ""
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "显示主窗口", action: #selector(showMainWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "悬浮小窗", action: #selector(toggleMiniWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "全部暂停", action: #selector(pauseAll), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出鸽子下载", action: #selector(quitApp), keyEquivalent: "q"))
        for m in menu.items { m.target = self }
        item.menu = menu
        self.statusItem = item

        Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self, weak appState] _ in
                guard let self, let appState, let btn = self.statusItem?.button else { return }
                let count = appState.activeDownloadCount
                if count > 0 {
                    btn.title = " \(DownloadSizing.formatSpeed(appState.totalSpeedBytesPerSec))"
                } else {
                    btn.title = ""
                }
            }
            .store(in: &cancellables)
    }

    @objc private func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = NSApp.windows.first(where: { $0.identifier?.rawValue == "GeZiMainWindow" })
            ?? NSApp.windows.first(where: { !($0 is NSPanel) && $0.identifier?.rawValue != "GeZiWebLoginWindow" }) {
            win.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func toggleMiniWindow() {
        MiniFloatingWindowController.shared.toggle(appState: AppState.shared)
    }

    @objc private func pauseAll() {
        AppState.shared.pauseAllTasks()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

@MainActor
public final class MiniFloatingWindowController {
    public static let shared = MiniFloatingWindowController()
    private var panel: NSPanel?

    public func toggle(appState: AppState) {
        if let panel, panel.isVisible {
            panel.orderOut(nil)
            return
        }
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 240, height: 84),
                styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
                backing: .buffered,
                defer: false
            )
            p.isReleasedWhenClosed = false
            p.title = "鸽子悬浮窗"
            p.isFloatingPanel = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = NSHostingView(rootView: MiniFloatingView(appState: appState))
            if let screen = NSScreen.main {
                let frame = screen.visibleFrame
                p.setFrameOrigin(NSPoint(x: frame.maxX - 260, y: frame.minY + 40))
            }
            self.panel = p
        }
        panel?.orderFront(nil)
    }
}

private struct MiniFloatingView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(GeZiTheme.primary)
                Text(appState.activeDownloadCount > 0 ? "正在下载 \(appState.activeDownloadCount) 个任务" : "空闲中")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
            }
            Text(DownloadSizing.formatSpeed(appState.totalSpeedBytesPerSec))
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundStyle(GeZiTheme.primary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(GeZiTheme.dialogBg)
    }
}
