import SwiftUI
import CamSyncCore

/// Live horizontal audio level meter displaying peak & RMS dBFS for 1 or 2 channels.
struct LevelMeterView: View {
    let snapshot: MeterSnapshot
    let channelLabels: [String]
    let isClipping: Bool

    private let minDB: Float = -60.0
    private let maxDB: Float = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(0..<channelLabels.count, id: \.self) { idx in
                let peak = idx < snapshot.peakDB.count ? snapshot.peakDB[idx] : -96.0
                let rms = idx < snapshot.rmsDB.count ? snapshot.rmsDB[idx] : -96.0
                HStack(spacing: 8) {
                    Text(channelLabels[idx])
                        .font(.caption.monospaced())
                        .frame(width: 90, alignment: .leading)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        let rmsFrac = normalized(rms)
                        let peakFrac = normalized(peak)

                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.primary.opacity(0.1))

                            // RMS bar with gradient
                            RoundedRectangle(cornerRadius: 3)
                                .fill(
                                    LinearGradient(
                                        stops: [
                                            .init(color: .green, location: 0.0),
                                            .init(color: .green, location: 0.65),
                                            .init(color: .yellow, location: 0.85),
                                            .init(color: .red, location: 1.0)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(0, w * CGFloat(rmsFrac)))

                            // Peak marker
                            if peakFrac > 0.01 {
                                Rectangle()
                                    .fill(peak >= -0.5 ? Color.red : Color.primary.opacity(0.85))
                                    .frame(width: 2)
                                    .offset(x: min(w - 2, max(0, w * CGFloat(peakFrac) - 1)))
                            }
                        }
                    }
                    .frame(height: 12)

                    Text(peak <= -90 ? "-∞ dB" : String(format: "%5.1f dB", peak))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(peak >= -0.5 ? .red : .secondary)
                        .frame(width: 60, alignment: .trailing)
                }
            }

            if isClipping {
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
