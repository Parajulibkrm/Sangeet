import SwiftUI

struct VoiceSearchSheet: View {
    var prompt: String = "Listening…"
    let onCommit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var service = VoiceSearchService()

    var body: some View {
        VStack(spacing: 20) {
            self.content
            Spacer()
            self.actionBar
        }
        .padding(24)
        .frame(width: 380, height: 260)
        .onAppear {
            self.service.startListening()
        }
        .onDisappear {
            self.service.stop()
        }
        .onChange(of: self.service.state) { _, newState in
            if case let .finished(transcript) = newState {
                self.onCommit(transcript)
                self.dismiss()
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch self.service.state {
        case .idle, .requestingPermission:
            VStack(spacing: 16) {
                self.microphoneBadge
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Requesting microphone & speech access…")
                        .foregroundStyle(.secondary)
                }
            }
        case let .listening(transcript):
            VStack(spacing: 16) {
                self.microphoneBadge
                if transcript.isEmpty {
                    Text(self.prompt)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                } else {
                    Text(transcript)
                        .font(.title3.weight(.medium))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case let .finished(transcript):
            VStack(spacing: 16) {
                self.microphoneBadge
                Text(transcript)
                    .font(.title3.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        case .noSpeech:
            VStack(spacing: 12) {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text("Didn't catch that")
                    .font(.headline)
                Text("Try speaking closer to your microphone.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        case let .error(message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var microphoneBadge: some View {
        let isListening: Bool = {
            if case .listening = self.service.state { return true }
            return false
        }()
        return ZStack {
            if isListening {
                Circle()
                    .fill(PackageResourceLookup.brandAccent.opacity(0.08))
                    .frame(width: 72, height: 72)
                    .scaleEffect(1.0 + CGFloat(self.service.inputLevel) * 0.9)
                Circle()
                    .fill(PackageResourceLookup.brandAccent.opacity(0.15))
                    .frame(width: 72, height: 72)
                    .scaleEffect(1.0 + CGFloat(self.service.inputLevel) * 0.45)
            }
            Circle()
                .fill(PackageResourceLookup.brandAccent)
                .frame(width: 64, height: 64)
                .overlay {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                }
        }
        .animation(.easeOut(duration: 0.12), value: self.service.inputLevel)
    }

    // MARK: - Action bar

    @ViewBuilder
    private var actionBar: some View {
        switch self.service.state {
        case let .listening(transcript):
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Search") {
                    self.service.commitCurrentTranscript()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(transcript.isEmpty)
            }
        case .noSpeech, .error:
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Try Again") {
                    self.service.startListening()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        case .idle, .requestingPermission, .finished:
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }
}
