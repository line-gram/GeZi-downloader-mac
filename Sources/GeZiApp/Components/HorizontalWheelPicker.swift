import AVFoundation
import SwiftUI

/// Synthesizes a subtle mechanical "click" using a short decaying low-pass noise pulse (matching v2.4.5's wheel sound).
@MainActor
public final class WheelClickSound {
    public static let shared = WheelClickSound()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var clickBuffer: AVAudioPCMBuffer?
    private var lastPlayed: TimeInterval = 0

    private init() {
        setupAudio()
    }

    private func setupAudio() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let frameCount: AVAudioFrameCount = 520 // ~11.8ms short pulse
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount
        if let channel = buffer.floatChannelData?[0] {
            var lp1: Float = 0
            var lp2: Float = 0
            let alpha: Float = 0.22
            for i in 0..<Int(frameCount) {
                let env = expf(-Float(i) / 95.0)
                let noise = Float.random(in: -1...1) * env * 0.24
                lp1 += alpha * (noise - lp1)
                lp2 += alpha * (lp1 - lp2)
                channel[i] = lp2
            }
        }
        clickBuffer = buffer

        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: format)
        try? eng.start()
        engine = eng
        player = node
    }

    public func playTick() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPlayed > 0.032 else { return }
        lastPlayed = now
        guard let eng = engine, let node = player, let buf = clickBuffer else { return }
        if !eng.isRunning {
            try? eng.start()
        }
        node.scheduleBuffer(buf, at: nil, options: .interrupts, completionHandler: nil)
        if !node.isPlaying {
            node.play()
        }
    }
}

public struct HorizontalWheelPicker: View {
    public let items: [Int]
    @Binding public var selection: Int

    @State private var dragOffset: CGFloat = 0
    @State private var lastHapticIndex: Int = -1
    @FocusState private var isFocused: Bool

    private let itemWidth: CGFloat = 76
    private let spacing: CGFloat = 8
    private var step: CGFloat { itemWidth + spacing }

    public init(items: [Int], selection: Binding<Int>) {
        self.items = items
        self._selection = selection
    }

    private var selectedIndex: Int {
        if let idx = items.firstIndex(of: selection) { return idx }
        // Nearest index
        guard !items.isEmpty else { return 0 }
        return items.enumerated().min(by: { abs($0.element - selection) < abs($1.element - selection) })?.offset ?? 0
    }

    public var body: some View {
        GeometryReader { geo in
            let centerX = geo.size.width / 2
            let currentOffset = -CGFloat(selectedIndex) * step + dragOffset

            ZStack {
                // Center highlight capsule
                RoundedRectangle(cornerRadius: 8)
                    .fill(GeZiTheme.primaryLight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(GeZiTheme.primary.opacity(0.6), lineWidth: 1.2)
                    )
                    .frame(width: itemWidth, height: 40)

                HStack(spacing: spacing) {
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, val in
                        let itemCenter = centerX + CGFloat(idx) * step + currentOffset
                        let dist = abs(itemCenter - centerX)
                        let norm = min(1.0, dist / (step * 2.5))
                        let scale = 1.0 - 0.28 * norm
                        let opacity = 1.0 - 0.65 * norm
                        let isSelected = idx == nearestIndex(for: currentOffset)

                        Text("\(val)")
                            .font(.system(size: 15, weight: isSelected ? .semibold : .regular, design: .rounded))
                            .foregroundStyle(isSelected ? GeZiTheme.primary : GeZiTheme.textSecondary)
                            .frame(width: itemWidth, height: 40)
                            .scaleEffect(scale)
                            .opacity(opacity)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectIndex(idx)
                            }
                    }
                }
                .position(x: centerX + (CGFloat(items.count - 1) * step) / 2 + currentOffset, y: geo.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        dragOffset = value.translation.width
                        let nearest = nearestIndex(for: -CGFloat(selectedIndex) * step + dragOffset)
                        if nearest != lastHapticIndex {
                            lastHapticIndex = nearest
                            WheelClickSound.shared.playTick()
                        }
                    }
                    .onEnded { value in
                        let predicted = -CGFloat(selectedIndex) * step + value.predictedEndTranslation.width * 0.45
                        let target = nearestIndex(for: predicted)
                        dragOffset = 0
                        selectIndex(target)
                    }
            )
            .focusable()
            .focused($isFocused)
            .onKeyPress(.leftArrow) {
                if selectedIndex > 0 { selectIndex(selectedIndex - 1) }
                return .handled
            }
            .onKeyPress(.rightArrow) {
                if selectedIndex < items.count - 1 { selectIndex(selectedIndex + 1) }
                return .handled
            }
            .onAppear {
                lastHapticIndex = selectedIndex
                isFocused = true
            }
        }
        .frame(height: 56)
    }

    private func nearestIndex(for offset: CGFloat) -> Int {
        guard !items.isEmpty else { return 0 }
        let raw = Int(round(-offset / step))
        return min(max(0, raw), items.count - 1)
    }

    private func selectIndex(_ idx: Int) {
        guard items.indices.contains(idx) else { return }
        if selection != items[idx] {
            WheelClickSound.shared.playTick()
        }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
            selection = items[idx]
            dragOffset = 0
            lastHapticIndex = idx
        }
    }
}
