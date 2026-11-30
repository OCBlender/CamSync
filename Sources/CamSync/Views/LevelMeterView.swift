import SwiftUI
import CamSyncCore

/// Live horizontal audio level meter displaying smoothed peak bar (green -> yellow -> red)
/// and a subtle peak-hold marker. Observes `LevelMeterModel` directly so high-frequency
/// updates never re-render parent Settings/Onboarding views.
struct LevelMeterView: View {
    @ObservedObject var model: LevelMeterModel
    let channelLabels: [String]

    private let minDB: Float = -60.0
    private let maxDB: Float = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(0..<channelLabels.count, id: \.self) { idx in
                let peak = idx < model.displayPeakDB.count ? model.displayPeakDB[idx] : -96.0
                let hold = idx < model.peakHoldDB.count ? model.peakHoldDB[idx] : -96.0
                HStack(spacing: 8) {
                    Text(channelLabels[idx])
                        .font(.caption.monospaced())
                        .frame(width: 90, alignment: .leading)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        let peakFrac = normalized(peak)
                        let holdFrac = normalized(hold)

                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.primary.opacity(0.1))

                            // Full-width broadcast gradient (-60..-18 green, -18..-6 yellow, -6..0 red),
                            // masked to current peak width so low signals stay green.
                            RoundedRectangle(cornerRadius: 3)
                                .fill(
                                    LinearGradient(
                                        stops: [
                                            .init(color: .green, location: 0.0),
                                            .init(color: .green, location: 0.70),   // -18 dB
                                            .init(color: .yellow, location: 0.88),  // -7 dB
                                            .init(color: .red, location: 0.96),     // -2.4 dB
                                            .init(color: .red, location: 1.0)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .mask(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 3)
                                        .frame(width: max(0, w * CGFloat(peakFrac)))
                                }

                            // Peak-hold marker (shows recent max for ~0.9 s)
                            if holdFrac > 0.01 {
                                Rectangle()
                                    .fill(hold >= -0.5 ? Color.red : Color.primary.opacity(0.65))
                                    .frame(width: 2)
                                    .offset(x: min(w - 2, max(0, w * CGFloat(holdFrac) - 1)))
                            }
                        }
                    }
                    .frame(height: 12)

                    Text(peak <= -90 ? "-∞ dB" : String(format: "%5.1f dB", peak))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(hold >= -0.5 ? .red : .secondary)
                        .frame(width: 60, alignment: .trailing)
                }
            }

            if model.isClipping {
                HStack {
                    Spacer()
                    Text(L10n.tr("status.clip_warning"))
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.85))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func normalized(_ db: Float) -> Float {
        if db <= minDB { return 0 }
        if db >= maxDB { return 1 }
        return (db - minDB) / (maxDB - minDB)
    }
}
