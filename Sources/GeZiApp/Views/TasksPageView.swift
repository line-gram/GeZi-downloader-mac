import AppKit
import GeZiCore
import SwiftUI
import UniformTypeIdentifiers

public struct TasksPageView: View {
    @ObservedObject var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    private var filteredTasks: [LiveDownloadTask] {
        switch appState.taskFilter {
        case .all: return appState.tasks
        case .active: return appState.tasks.filter { $0.status.isActiveOrPending || $0.status == .paused }
        case .failed: return appState.tasks.filter { $0.status.isFailureOrSkipped }
        case .completed: return appState.tasks.filter { $0.status == .completed }
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            filterAndActionsBar
            Divider().overlay(GeZiTheme.border)
            taskListSection
            if appState.showLogDrawer {
                Divider().overlay(GeZiTheme.border)
                logPanel
            }
        }
        .background(GeZiTheme.appBg)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("任务")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Text("右键任务行可单独暂停 / 恢复 / 取消 / 删除并移除 · 文件需下载部分才可播放")
                    .font(.system(size: 12))
                    .foregroundStyle(GeZiTheme.textSecondary)
            }
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    appState.showLogDrawer.toggle()
                }
            } label: {
                Label("运行日志", systemImage: "terminal")
                    .font(.system(size: 12))
                    .foregroundStyle(appState.showLogDrawer ? GeZiTheme.primary : GeZiTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(appState.showLogDrawer ? GeZiTheme.primaryLight : GeZiTheme.surface)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(GeZiTheme.border, lineWidth: 1))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    private var filterAndActionsBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(TaskFilterTab.allCases, id: \.self) { tab in
                    let active = appState.taskFilter == tab
                    Button {
                        appState.taskFilter = tab
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 12, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? GeZiTheme.textPrimary : GeZiTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(active ? GeZiTheme.surface : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(GeZiTheme.surfaceSunken)
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(GeZiTheme.border, lineWidth: 1))
            )

            Spacer()

            if !appState.pendingResumes.isEmpty {
                Button {
                    appState.showResumeBatchSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(GeZiTheme.warning).frame(width: 6, height: 6)
                        Text("未完成 (\(appState.pendingResumes.count))")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(GeZiTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(GeZiTheme.warningLight)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(GeZiTheme.warning.opacity(0.4), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
            }

            Button("清空已完成") {
                appState.clearCompletedTasks()
            }
            .buttonStyle(ToolbarSecondaryButtonStyle())

            Button {
                appState.showDownloadHistorySheet = true
            } label: {
                Label("下载历史", systemImage: "clock")
            }
            .buttonStyle(ToolbarSecondaryButtonStyle())

            Button {
                try? FileManager.default.createDirectory(atPath: appState.settings.downloadDirectory, withIntermediateDirectories: true)
                NSWorkspace.shared.open(URL(fileURLWithPath: appState.settings.downloadDirectory))
            } label: {
                Label("打开下载目录", systemImage: "folder")
            }
            .buttonStyle(ToolbarSecondaryButtonStyle())
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 10)
    }

    private var taskListSection: some View {
        Group {
            if filteredTasks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 30))
                        .foregroundStyle(GeZiTheme.textTertiary)
                    Text("暂无下载任务")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(GeZiTheme.textSecondary)
                    Text("在「下载」页解析链接并选择文件后，任务会出现在这里")
                        .font(.system(size: 12))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(GeZiTheme.surface)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredTasks) { task in
                            TaskRowView(appState: appState, task: task)
                            Divider().overlay(GeZiTheme.border.opacity(0.6))
                        }
                    }
                }
                .background(GeZiTheme.surface)
            }
        }
    }

    private var logPanel: some View {
        let includeVerbose = appState.settings.logVerbosity == .verbose
        let entries = LogStore.shared.snapshot(includeVerbose: includeVerbose)
        let _ = appState.logRefreshTick

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("运行日志")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Text("下载 / 解析 / 报错都会打在这里")
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.textTertiary)

                Spacer()

                Picker("", selection: $appState.settings.logVerbosity) {
                    ForEach(LogVerbosity.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 120)

                Button("导出诊断包") {
                    exportDiagnostics()
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(entries.suffix(120)) { entry in
                        Text("[\(entry.level)] [\(entry.category)] \(entry.message)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(entry.level == "ERROR" ? GeZiTheme.danger : (entry.level == "WARN" ? GeZiTheme.warning : GeZiTheme.textSecondary))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(GeZiTheme.surfaceSunken))
            .frame(height: 140)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(GeZiTheme.surface)
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "GeZi-Diagnostics.zip"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try LogStore.shared.exportDiagnosticsPack(settings: appState.settings, accounts: appState.accounts, destinationURL: url)
                appState.showToast("诊断包已导出（已深度脱敏）", tone: .success)
            } catch {
                appState.showToast("导出诊断包失败：\(error.localizedDescription)", tone: .error)
            }
        }
    }
}

private struct TaskRowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var task: LiveDownloadTask

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(task.panKind.shortName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(GeZiTheme.panAccentColor(task.panKind))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(GeZiTheme.panAccentColor(task.panKind).opacity(0.12)))

                Text(task.filename)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(GeZiTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                statusLabel

                HStack(spacing: 6) {
                    if task.status == .downloading {
                        Button("暂停") { appState.pauseTask(task) }
                            .buttonStyle(ToolbarSecondaryButtonStyle())
                    } else if task.status == .paused || task.status == .failed || task.status == .skipped {
                        Button("继续") { appState.resumeTask(task) }
                            .buttonStyle(ToolbarSecondaryButtonStyle())
                    }

                    Button("播放") {
                        let isPartial = task.status != .completed
                        let path = isPartial ? task.partFilePath : task.destinationPath
                        if let err = PlayerService.openMedia(
                            path: path,
                            preference: appState.settings.playerPreference,
                            isPartial: isPartial,
                            isHdd: appState.detectedMediaKind == .hdd
                        ) {
                            appState.showToast(err, tone: .warning)
                        }
                    }
                    .buttonStyle(ToolbarSecondaryButtonStyle())

                    Button("定位") {
                        let target = task.status == .completed ? task.destinationPath : task.partFilePath
                        let url = URL(fileURLWithPath: target)
                        if FileManager.default.fileExists(atPath: url.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            NSWorkspace.shared.open(URL(fileURLWithPath: task.destinationDirectory))
                        }
                    }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
                }
            }

            ProgressView(value: task.progressRatio)
                .progressViewStyle(.linear)
                .tint(task.status == .failed ? GeZiTheme.danger : (task.status == .completed ? GeZiTheme.success : GeZiTheme.primary))

            if task.status == .downloading && !task.lanes.isEmpty {
                LaneStripView(lanes: task.lanes)
            }

            HStack {
                Text("\(DownloadSizing.formatBytes(task.downloadedBytes)) / \(task.totalBytes > 0 ? DownloadSizing.formatBytes(task.totalBytes) : "未知")")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(GeZiTheme.textSecondary)

                if let err = task.errorMessage, task.status == .failed {
                    Text("· \(err)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(GeZiTheme.danger)
                        .lineLimit(1)
                }

                Spacer()

                if task.status == .downloading {
                    Text("\(task.activeConnections) 路 · \(DownloadSizing.formatSpeed(task.speedBytesPerSec)) · 剩余 \(task.etaSeconds.map { DownloadSizing.formatDuration($0) } ?? "--")")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(GeZiTheme.textSecondary)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 11)
        .contextMenu {
            if task.status == .downloading {
                Button("暂停") { appState.pauseTask(task) }
            } else if task.status == .paused || task.status == .failed {
                Button("继续下载") { appState.resumeTask(task) }
            }
            Button("播放文件") {
                let isPartial = task.status != .completed
                let path = isPartial ? task.partFilePath : task.destinationPath
                if let err = PlayerService.openMedia(
                    path: path,
                    preference: appState.settings.playerPreference,
                    isPartial: isPartial,
                    isHdd: appState.detectedMediaKind == .hdd
                ) {
                    appState.showToast(err, tone: .warning)
                }
            }
            Button("定位文件") {
                let target = task.status == .completed ? task.destinationPath : task.partFilePath
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target)])
            }
            Divider()
            Button("取消并清理临时文件") { appState.cancelTask(task) }
            Button("删除并移除", role: .destructive) { appState.deleteLocalAndRemove(task) }
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch task.status {
        case .queued:
            Text("排队中").font(.system(size: 11.5)).foregroundStyle(GeZiTheme.textSecondary)
        case .downloading:
            Text(String(format: "%.1f%%", task.progressRatio * 100)).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(GeZiTheme.primary)
        case .paused:
            Text("已暂停").font(.system(size: 11.5)).foregroundStyle(GeZiTheme.warning)
        case .completed:
            Text("已完成").font(.system(size: 11.5, weight: .medium)).foregroundStyle(GeZiTheme.success)
        case .failed:
            Text("失败").font(.system(size: 11.5, weight: .medium)).foregroundStyle(GeZiTheme.danger)
        case .canceled:
            Text("已取消").font(.system(size: 11.5)).foregroundStyle(GeZiTheme.textTertiary)
        case .skipped:
            Text("已跳过").font(.system(size: 11.5)).foregroundStyle(GeZiTheme.warning)
        }
    }
}

public struct ToolbarSecondaryButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(GeZiTheme.textPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? GeZiTheme.surfaceSunken : GeZiTheme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(GeZiTheme.border, lineWidth: 1))
            )
    }
}
