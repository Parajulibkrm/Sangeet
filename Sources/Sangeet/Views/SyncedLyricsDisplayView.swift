import SwiftUI

struct SyncedLyricsDisplayView: View {
    let lyrics: SyncedLyrics
    let currentLineIndex: Int?
    let displayTimeMs: Int?
    var fontScale: Double = 1.0
    var textOpacity: Double = 1.0
    var verticalPadding: CGFloat = 150
    var horizontalPadding: CGFloat = 24
    var showsRomanization: Bool?
    let onSeek: (Int) -> Void

    @State private var currentLineId: UUID?

    private var effectiveDisplayTimeMs: Int {
        self.displayTimeMs ?? -1
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .center, spacing: max(12, 20 * self.fontScale)) {
                    Spacer().frame(height: self.verticalPadding)

                    ForEach(self.lyrics.lines.indices, id: \.self) { lineIndex in
                        let line = self.lyrics.lines[lineIndex]
                        let status = self.currentStatus(for: line, at: lineIndex)
                        SyncedLineView(
                            line: line,
                            status: status,
                            fontScale: self.fontScale,
                            textOpacity: self.textOpacity,
                            showsRomanization: self.showsRomanization,
                            onTap: { self.onSeek(line.timeInMs) }
                        )
                        .id(line.id)
                    }

                    Spacer().frame(height: self.verticalPadding)
                }
                .padding(.horizontal, self.horizontalPadding)
            }
            .scrollIndicators(.hidden)
            .onChange(of: self.currentLineIndex, initial: true) { _, newLineIndex in
                guard let newLineIndex,
                      self.lyrics.lines.indices.contains(newLineIndex)
                else { return }

                let newId = self.lyrics.lines[newLineIndex].id
                guard newId != self.currentLineId else { return }

                self.currentLineId = newId
                withAnimation(.spring(response: 0.8, dampingFraction: 0.8)) {
                    proxy.scrollTo(newId, anchor: .center)
                }
            }
        }
    }

    private func currentStatus(for line: SyncedLyricLine, at lineIndex: Int) -> SyncedLyrics.LineStatus {
        if let currentLineIndex, self.lyrics.lines.indices.contains(currentLineIndex) {
            if lineIndex < currentLineIndex {
                return .previous
            }
            if lineIndex > currentLineIndex {
                return .upcoming
            }
            return .current
        }

        return line.timeInMs <= self.effectiveDisplayTimeMs ? .previous : .upcoming
    }
}

struct SyncedLineView: View {
    let line: SyncedLyricLine
    let status: SyncedLyrics.LineStatus
    var fontScale: Double = 1.0
    var textOpacity: Double = 1.0
    var showsRomanization: Bool?
    let onTap: () -> Void

    private let animation = Animation.spring(response: 0.4, dampingFraction: 0.8)

    private var shouldShowRomanization: Bool {
        self.showsRomanization ?? SettingsManager.shared.romanizationEnabled
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(self.line.text.isEmpty ? "♪" : self.line.text)
                .font(.system(
                    size: (self.status == .current ? 26 : 20) * self.fontScale,
                    weight: self.status == .current ? .bold : .medium,
                    design: .default
                ))
                .foregroundStyle(self.status == .current ? .primary : (self.status == .previous ? .secondary : .tertiary))

            if self.shouldShowRomanization, let romaji = Romanizer.romanize(self.line.text) {
                Text(romaji)
                    .font(.system(
                        size: (self.status == .current ? 18 : 14) * self.fontScale,
                        weight: .regular,
                        design: .default
                    ))
                    .italic()
                    .foregroundStyle(self.status == .current ? .secondary : .tertiary)
                    .opacity(self.status == .current ? 0.8 : 0.5)
            }
        }
        .opacity((self.status == .current ? 1.0 : (self.status == .previous ? 0.6 : 0.4)) * self.textOpacity)
        .scaleEffect(self.status == .current ? 1.05 : 1.0)
        .blur(radius: self.status == .current ? 0 : 0.5)
        .animation(self.animation, value: self.status)
        .multilineTextAlignment(.center)
        .lineLimit(nil)
        .contentShape(Rectangle())
        .onTapGesture {
            self.onTap()
        }
        .padding(.vertical, 4)
    }
}
