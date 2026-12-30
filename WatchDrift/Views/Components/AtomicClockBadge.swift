import SwiftUI

/// 顶部实时跳动的网络原子钟（NTP）授时状态胶囊
struct AtomicClockBadge: View {
    @Environment(NTPClockService.self) private var ntpClock
    var compact: Bool = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let atomicDate = ntpClock.now()
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: statusDotColor.opacity(0.7), radius: 4)

                Text(HorologyTheme.formatAtomicTimeWithTenths(atomicDate))
                    .font(.system(compact ? .caption : .footnote, design: .monospaced).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)

                if !compact {
                    Text(statusShortText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(HorologyTheme.elevatedBackground.opacity(0.92))
                    .overlay(
                        Capsule()
                            .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                    )
            )
        }
    }

    private var statusDotColor: Color {
        switch ntpClock.syncState {
        case .synced:
            return HorologyTheme.lumeGreen
        case .syncing:
            return HorologyTheme.champagneGold
        case .idle, .fallbackLocal:
            return HorologyTheme.amberWarning
        }
    }

    private var statusShortText: String {
        switch ntpClock.syncState {
        case .synced(_, let offset, _, _):
            return String(format: "原子钟 %+.2fs", offset)
        case .syncing:
            return "校准中..."
        case .idle, .fallbackLocal:
            return "本地时钟"
        }
    }
}
