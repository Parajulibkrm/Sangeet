import SwiftUI

/// Live 16-band spectrum fed by `AudioSpectrumState`. Begins observing
/// on appear so the tap only runs its FFT while this view is visible.
struct AudioSpectrumView: View {
    var isActive: Bool = true

    @State private var isObservingSpectrum = false
    @State private var isSpectrumVisible = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !self.isActive)) { timeline in
            let bands = AudioSpectrumState.shared.readBands()
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0 ..< AudioSpectrumState.bandCount, id: \.self) { index in
                    let magnitude = bands.indices.contains(index) ? bands[index] : 0
                    Capsule()
                        .fill(LinearGradient(colors: [.accentColor.opacity(0.55), .accentColor], startPoint: .bottom, endPoint: .top))
                        .frame(maxHeight: .infinity)
                        .scaleEffect(y: max(CGFloat(magnitude), 0.04), anchor: .bottom)
                        .opacity(self.isActive ? 1 : 0.4)
                }
            }
            .frame(minHeight: 4)
            .animation(.easeOut(duration: 0.08), value: timeline.date)
        }
        .onAppear {
            self.isSpectrumVisible = true
            self.syncSpectrumObservation(visible: true)
        }
        .onDisappear {
            self.isSpectrumVisible = false
            self.syncSpectrumObservation(visible: false)
        }
        .onChange(of: self.isActive) { _, _ in
            self.syncSpectrumObservation(visible: self.isSpectrumVisible)
        }
        .accessibilityHidden(true)
    }

    private func syncSpectrumObservation(visible: Bool) {
        let shouldObserve = visible && self.isActive
        if shouldObserve, !self.isObservingSpectrum {
            AudioSpectrumState.shared.beginObserving()
            self.isObservingSpectrum = true
        } else if !shouldObserve, self.isObservingSpectrum {
            AudioSpectrumState.shared.endObserving()
            self.isObservingSpectrum = false
        }
    }
}
