import GeZiDownloadEngine
import SwiftUI

public struct LaneStripView: View {
    public let lanes: [LaneTelemetry]

    public init(lanes: [LaneTelemetry]) {
        self.lanes = lanes
    }

    public var body: some View {
        if lanes.isEmpty {
            EmptyView()
        } else {
            HStack(spacing: 2) {
                ForEach(lanes) { lane in
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(GeZiTheme.surfaceSunken)
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(lane.isActive ? GeZiTheme.primary : GeZiTheme.success.opacity(0.75))
                                .frame(width: max(0, geo.size.width * CGFloat(lane.progress)))
                        }
                    }
                    .frame(height: 4)
                }
            }
            .frame(height: 4)
        }
    }
}
