import Combine
import SwiftUI

/// Sidebar bottom Tips card matching v2.4.5:
/// 13 tips, 12s auto-rotation, pause on hover, next arrow, active capsule progress pill, intentionally no close button.
public struct TipsCardView: View {
    private static let tips: [String] = [
        "提取码左边有「识别二维码」，可把分享二维码图片转成链接",
        "按住 Shift 可多选文件",
        "文件上点右键可免转存下载（夸克 / UC）",
        "「获取直链」可导出 aria2c / curl 命令，交给别的下载器",
        "设置页「播放器」检测到 VLC 后，就能边下边看",
        "机械盘上下载时，并发会自动降到推荐值",
        "开启「链接池」可对大文件预取多条直链、分摊连接",
        "收藏的链接下次点一下就能重新解析",
        "下载历史里右键可删除任务，并顺手清理云盘转存副本",
        "「最小化到托盘」后下载不会中断",
        "四家网盘的并发数可以分别设置",
        "开启严格校验后，下载完成会做全量哈希比对",
        "直链失效时会自动换链，不用手动重试"
    ]

    @State private var index: Int = Int.random(in: 0..<tips.count)
    @State private var isHovering = false
    @State private var isPressingNext = false
    @State private var tickCounter = 0

    private let timer = Timer.publish(every: 12, on: .main, in: .common).autoconnect()

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(GeZiTheme.warning)
                Text("小贴士")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textSecondary)
                Spacer()
                Button {
                    advanceTip()
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isHovering ? GeZiTheme.textPrimary : GeZiTheme.textTertiary.opacity(0.6))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in isPressingNext = true }
                        .onEnded { _ in isPressingNext = false }
                )
                .help("下一条小贴士")
            }

            Text(Self.tips[index])
                .font(.system(size: 11.5))
                .foregroundStyle(GeZiTheme.textSecondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .id(index)
                .transition(.opacity)

            HStack(spacing: 4) {
                ForEach(0..<Self.tips.count, id: \.self) { i in
                    Capsule()
                        .fill(i == index ? GeZiTheme.primary : GeZiTheme.textTertiary.opacity(0.45))
                        .frame(width: i == index ? (isPressingNext ? 18 : 14) : 4, height: 4)
                        .animation(.easeOut(duration: 0.18), value: index)
                        .animation(.easeOut(duration: 0.12), value: isPressingNext)
                }
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(GeZiTheme.surfaceAlt)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(GeZiTheme.border, lineWidth: 1)
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .onReceive(timer) { _ in
            guard !isHovering else { return }
            advanceTip()
        }
    }

    private func advanceTip() {
        withAnimation(.easeIn(duration: 0.22)) {
            index = (index + 1) % Self.tips.count
        }
    }
}
