import SwiftUI

struct MusicSettingsView: View {
    @State private var settings = SettingsManager.shared
    @State private var audioOutput = AudioOutputDeviceManager.shared
    @State private var isDiscordSettingsPresented = false

    var body: some View {
        Form {
            Section(String(localized: "Now Playing")) {
                Toggle("Show Now Playing Notifications", isOn: self.$settings.showNowPlayingNotifications)
                    .help(String(localized: "Show a notification when a new track starts playing"))
                Picker(String(localized: "Now Playing Controls"), selection: self.$settings.mediaControlStyle) {
                    ForEach(SettingsManager.MediaControlStyle.allCases) { Text($0.displayName).tag($0) }
                }
                .help(String(localized: "Choose which buttons appear in the Now Playing widget in Control Center"))
                Toggle(String(localized: "Keep Mini Player on Top"), isOn: self.$settings.keepMiniPlayerOnTop)
                    .help(String(localized: "Keep the mini player visible above other windows"))
                Toggle("Remember Shuffle & Repeat", isOn: self.$settings.rememberPlaybackSettings)
                    .help(String(localized: "Save shuffle and repeat settings across app restarts"))
            }
            self.smartShuffleSection
            Section(String(localized: "Audio")) {
                Picker(
                    String(localized: "Audio Output Device"),
                    selection: Binding(
                        get: { self.audioOutput.selectedDeviceUID ?? "" },
                        set: { self.audioOutput.selectDevice(uid: $0.isEmpty ? nil : $0) }
                    )
                ) {
                    let defaultSuffix = self.audioOutput.systemDefaultDevice.map { " (\($0.name))" } ?? ""
                    Text(String(localized: "System Default") + defaultSuffix).tag("")
                    ForEach(self.audioOutput.devices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .help(String(localized: "Route Sangeet music and video playback to a specific audio output device."))
                Picker(String(localized: "Playback Audio Quality"), selection: self.$settings.playbackAudioQuality) {
                    ForEach(SettingsManager.PlaybackAudioQuality.allCases) { Text($0.displayName).tag($0) }
                }
                .help(String(localized: "Choose the preferred audio quality for YouTube Music playback"))
                Toggle(String(localized: "Loudness Normalization"), isOn: self.$settings.loudnessNormalizationEnabled)
                    .help(String(localized: "Automatically balance volume across tracks to a consistent -14 LUFS target."))
                Picker(String(localized: "Playback Speed"), selection: self.$settings.musicPlaybackRate) {
                    Text("0.5×").tag(0.5)
                    Text("0.75×").tag(0.75)
                    Text("1.0×").tag(1.0)
                    Text("1.25×").tag(1.25)
                    Text("1.5×").tag(1.5)
                    Text("2.0×").tag(2.0)
                }
                .help(String(localized: "Pitch-preserved playback speed"))
                Picker(String(localized: "Crossfade"), selection: self.$settings.crossfadeDuration) {
                    Text(String(localized: "Off")).tag(0.0)
                    Text("2s").tag(2.0)
                    Text("4s").tag(4.0)
                    Text("6s").tag(6.0)
                }
                .help(String(localized: "Fade the end of one track into the start of the next"))
                Toggle(String(localized: "Live Audio Spectrum"), isOn: self.$settings.showAudioSpectrum)
                    .help(String(localized: "Show the live spectrum in the equalizer while audio is playing"))
                Toggle("Auto-Pause on Headphone Disconnect", isOn: self.$settings.autoPauseOnHeadphoneDisconnect)
                    .help(String(localized: "Pause music and video automatically when Bluetooth or wired headphones disconnect."))
            }
            Section(String(localized: "Integrations")) {
                Toggle(String(localized: "Discord Rich Presence"), isOn: self.$settings.discordRPCEnabled)
                    .help("Share your currently playing track as a Listening status on Discord.")
                if self.settings.discordRPCEnabled {
                    Button("Customize Discord Presence…") {
                        self.isDiscordSettingsPresented = true
                    }
                    .controlSize(.small)
                    .sheet(isPresented: self.$isDiscordSettingsPresented) {
                        DiscordSettingsView()
                    }
                }
                Toggle(String(localized: "Global Media Hotkeys"), isOn: self.$settings.globalHotkeysEnabled)
                    .help("Control playback from any app using ⌃⌥Space, ⌃⌥→, ⌃⌥←, ⌃⌥L, and ⌃⌥M.")
                Toggle("Song Recognition Menu Bar", isOn: self.$settings.showRecognitionMenuBar)
                    .help(String(localized: "Show a menu bar icon to identify and collect nearby songs anytime."))
                Picker("Recognition Audio Source", selection: self.$settings.recognitionAudioSource) {
                    ForEach(SongRecognitionService.CaptureSource.allCases) { source in
                        Text(source.longDisplayName).tag(source)
                    }
                }
                Toggle("Auto-Play Identified Songs", isOn: self.$settings.recognitionAutoPlay)
                    .help(String(localized: "Automatically play a song in Sangeet as soon as it is identified."))
                HStack {
                    Text("AudD API Token", comment: "Settings label for optional AudD song recognition token")
                    Spacer()
                    SecureField("Optional (uses built-in trial)", text: self.$settings.auddAPIToken)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 210)
                }
                .help(String(localized: "Optional token from audd.io for unlimited cloud song recognition fallback when Shazam doesn't match."))
            }
            Section(String(localized: "SponsorBlock")) {
                Toggle(String(localized: "Skip Non-Music & Sponsor Segments"), isOn: self.$settings.sponsorBlockEnabled)
                    .help(String(localized: "Automatically skip non-music, sponsor, intro, and outro segments during playback"))
                if self.settings.sponsorBlockEnabled {
                    ForEach(SponsorBlockCategory.allCases) { category in
                        Toggle(category.displayName, isOn: Binding(
                            get: { self.settings.sponsorBlockCategories.contains(category) },
                            set: { enabled in
                                if enabled {
                                    self.settings.sponsorBlockCategories.insert(category)
                                } else {
                                    self.settings.sponsorBlockCategories.remove(category)
                                }
                            }
                        ))
                    }
                }
            }
            Section(String(localized: "Lyrics")) {
                Toggle("Enable Synced Lyrics", isOn: self.$settings.syncedLyricsEnabled)
                    .help(String(localized: "Fetch and display real-time synced lyrics when available"))
                Toggle("Romanize Lyrics", isOn: self.$settings.romanizationEnabled)
                    .help(String(localized: "Show romanized text (romaji, pinyin, etc.) below non-Latin lyrics"))
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 400, minHeight: 300)
        .localizedNavigationTitle("Music")
    }

    private var smartShuffleSection: some View {
        Section(String(localized: "Smart Shuffle")) {
            Toggle("Enable Smart Shuffle", isOn: self.$settings.smartShuffleEnabled)
                .help(String(localized: "Adds a third 'smart' state to the shuffle button that interleaves recommended tracks into your queue"))
            if self.settings.smartShuffleEnabled {
                self.numberField("Insert a suggestion every", unit: "songs", value: self.$settings.smartShuffleSuggestEveryN)
                    .help(String(localized: "How far apart suggestions are placed (every N of your playlist's songs)"))
                self.numberField("Suggestions per insertion", unit: nil, value: self.$settings.smartShuffleBurst)
                    .help(String(localized: "How many recommended tracks to drop in at each insertion point"))
                self.numberField("Keep suggestions queued ahead", unit: "tracks", value: self.$settings.smartShuffleSuggestionsAhead)
                    .help(String(localized: "How many recommendations to keep ready ahead of the current track"))
            }
        }
    }

    private func numberField(_ label: LocalizedStringKey, unit: LocalizedStringKey?, value: Binding<Int>) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField("", value: value, format: .number)
                .labelsHidden()
                .frame(width: 48)
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text(label))
            if let unit {
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }
}
