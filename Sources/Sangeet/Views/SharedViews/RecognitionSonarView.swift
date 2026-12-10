import SwiftUI

/// Apple Shazam / Control Center-inspired listening orb with sonar ripples,
/// a level-driven equalizer, and an optional circular progress ring.
struct RecognitionSonarView: View {
    let isListening: Bool
    let isBusy: Bool
    let progress: Double
    let inputLevel: Float
    let levelHistory: [Float]
    let sourceSymbol: String
    var size: CGFloat = 76
    var onTap: (() -> Void)? = nil

    @State private var isHovered = false

    var body: some View {
        if let onTap {
            Button(action: onTap) {
                self.orb
                    .scaleEffect(self.isHovered ? 1.04 : 1.0)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                self.isHovered = hovering
            }
            .accessibilityHint(self.isListening ? "Stop listening" : "Identify a song")
        } else {
            self.orb
        }
    }

    private var orb: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !self.isListening && !self.isBusy)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                self.ambientGlow
                self.rippleRings(time: time)
                self.progressRing
                self.centerOrb(time: time)
            }
            .frame(width: self.outerSize, height: self.outerSize)
            .animation(.easeInOut(duration: 0.18), value: self.isHovered)
        }
    }

    private var outerSize: CGFloat {
        self.size * 1.95
    }

    private var ambientGlow: some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [
                        PackageResourceLookup.brandAccent.opacity(self.isListening ? 0.28 : 0.12),
                        PackageResourceLookup.brandAccent.opacity(0.0),
                    ],
                    center: .center,
                    startRadius: self.size * 0.35,
                    endRadius: self.size * 0.98,
                )
            )
            .frame(width: self.outerSize, height: self.outerSize)
            .opacity(self.isListening || self.isBusy ? 1.0 : 0.7)
    }

    private func rippleRings(time: TimeInterval) -> some View {
        let active = self.isListening || self.isBusy
        let boost = CGFloat(self.inputLevel) * 0.22
        return ZStack {
            ForEach(0 ..< 3, id: \.self) { index in
                let phase = self.ripplePhase(time: time, index: index)
                let scale = 1.0 + phase * (0.85 + boost)
                Circle()
                    .stroke(
                        PackageResourceLookup.brandAccent.opacity(active ? Double(0.45 * (1.0 - phase)) : 0.0),
                        lineWidth: 1.5,
                    )
                    .frame(width: self.size, height: self.size)
                    .scaleEffect(scale)
            }
        }
    }

    private func ripplePhase(time: TimeInterval, index: Int) -> CGFloat {
        let period = 2.4
        let offset = Double(index) / 3.0
        let raw = (time / period) + offset
        return CGFloat(raw.truncatingRemainder(dividingBy: 1.0))
    }

    private var progressRing: some View {
        let clamped = min(max(self.progress, 0.0), 1.0)
        return ZStack {
            if self.isListening {
                Circle()
                    .stroke(PackageResourceLookup.brandAccent.opacity(0.18), lineWidth: 3)
                    .frame(width: self.size + 12, height: self.size + 12)
                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        PackageResourceLookup.brandAccent,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round),
                    )
                    .frame(width: self.size + 12, height: self.size + 12)
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.25), value: clamped)
            }
        }
    }

    private func centerOrb(time: TimeInterval) -> some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        PackageResourceLookup.brandAccent,
                        PackageResourceLookup.brandAccent.opacity(0.82),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing,
                )
            )
            .frame(width: self.size, height: self.size)
            .overlay {
                Circle()
                    .stroke(Color.white.opacity(0.28), lineWidth: 1)
                    .padding(1)
            }
            .overlay {
                // Soft top specular highlight.
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.28), Color.white.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .center,
                        )
                    )
            }
            .shadow(color: PackageResourceLookup.brandAccent.opacity(0.35), radius: 14, y: 6)
            .overlay {
                self.orbContent(time: time)
            }
    }

    @ViewBuilder
    private func orbContent(time: TimeInterval) -> some View {
        if self.isListening {
            self.equalizerBars(time: time)
        } else if self.isBusy {
            self.busyIndicator(time: time)
        } else {
            Image(systemName: self.sourceSymbol)
                .font(.system(size: self.size * 0.36, weight: .semibold))
                .foregroundStyle(.white)
        }
    }

    private func equalizerBars(time: TimeInterval) -> some View {
        let levels = self.normalizedLevels
        let barWidth = max(3.0, self.size * 0.055)
        return HStack(spacing: barWidth * 0.9) {
            ForEach(0 ..< 5, id: \.self) { index in
                let level = CGFloat(levels[index])
                let jitter = CGFloat(sin(time * 6.0 + Double(index) * 1.7)) * 1.5
                let height = max(8.0, 8.0 + level * 24.0 + jitter)
                Capsule()
                    .fill(Color.white)
                    .frame(width: barWidth, height: height)
                    .animation(.easeOut(duration: 0.12), value: level)
            }
        }
        .frame(height: 34)
    }

    private var normalizedLevels: [Float] {
        var levels = Array(self.levelHistory.prefix(5))
        if levels.count < 5 {
            let fill = levels.last ?? self.inputLevel
            levels.append(contentsOf: Array(repeating: fill, count: 5 - levels.count))
        }
        return levels.map { min(max($0, 0.0), 1.0) }
    }

    private func busyIndicator(time: TimeInterval) -> some View {
        let diameter = self.size * 0.42
        return ZStack {
            Circle()
                .trim(from: 0, to: 0.28)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .frame(width: diameter, height: diameter)
                .rotationEffect(.degrees(time.truncatingRemainder(dividingBy: 1.0) * 360.0))
        }
    }
}
