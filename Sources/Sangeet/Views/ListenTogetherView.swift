import AppKit
import SwiftUI

struct ListenTogetherView: View {
    @Environment(PlayerService.self) private var playerService
    @State private var jam = ListenTogetherService.shared
    @State private var navigationPath = NavigationPath()
    @State private var joinCodeInput = ""
    @State private var isRelayExpanded = false
    @State private var copiedBadge: String?
    @State private var hoveredQueueEntryID: UUID?

    var body: some View {
        NavigationStack(path: self.$navigationPath) {
            ZStack(alignment: .top) {
                if self.jam.isActive, let artworkURL = self.playerService.currentTrack?.thumbnailURL {
                    self.ambientHeaderGlow(url: artworkURL)
                }
                ScrollView {
                    if self.jam.isActive {
                        self.activeRoom
                    } else {
                        self.lobby
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .localizedNavigationTitle("Listen Together")
            .playerBarMusicNavigation(path: self.$navigationPath)
        }
        .playerBarMusicNavigation(path: self.$navigationPath)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlayerBar()
                .playerBarMusicNavigation(path: self.$navigationPath)
        }
        .popsNavigationStackOnSidebarReselect(path: self.$navigationPath, for: .listenTogether)
        .navigationSwipeBack(path: self.$navigationPath)
        .onAppear {
            self.syncPendingJoinCode()
        }
        .onChange(of: self.jam.pendingJoinCode) { _, _ in
            self.syncPendingJoinCode()
        }
        .task(id: self.copiedBadge) {
            guard self.copiedBadge != nil else { return }
            try? await Task.sleep(for: .seconds(1.6))
            self.copiedBadge = nil
        }
    }

    private func ambientHeaderGlow(url: URL) -> some View {
        CachedAsyncImage(url: url, targetSize: CGSize(width: 240, height: 240)) { image in
            image.resizable()
        } placeholder: {
            Color.clear
        }
        .aspectRatio(contentMode: .fill)
        .frame(height: 240)
        .frame(maxWidth: .infinity)
        .blur(radius: 72)
        .opacity(0.16)
        .mask {
            LinearGradient(
                colors: [.black, .black.opacity(0.4), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
        .ignoresSafeArea(edges: .top)
    }

    // MARK: - Lobby

    private var lobby: some View {
        VStack(alignment: .leading, spacing: 28) {
            self.lobbyHeader
            self.startSection
            self.joinSection
            self.relayFooter
        }
        .frame(maxWidth: 660, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.top, 32)
        .padding(.bottom, 40)
    }

    private var lobbyHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.wave.2.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text(String(localized: "Synced Playback"))
                    .font(.system(size: 11, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(0.6)
            }
            .foregroundStyle(PackageResourceLookup.brandAccent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(PackageResourceLookup.brandAccent.opacity(0.14), in: Capsule())

            Text(String(localized: "Listen Together"))
                .font(.system(size: 32, weight: .bold))
                .tracking(-0.4)

            Text(String(localized: "Start a room and friends hear exactly what you play, in sync. Works seamlessly with Sangeet, ytm-rs, and Morphe Music."))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var startSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Start a Room"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Your Name"))
                            .font(.system(size: 14, weight: .medium))
                        Text(String(localized: "Shown to other listeners in the room"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    TextField(String(localized: "Display name"), text: self.$jam.displayName)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .frame(width: 210)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)

                Divider()
                    .opacity(0.35)
                    .padding(.leading, 18)

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Host a Room"))
                            .font(.system(size: 14, weight: .medium))
                        Text(String(localized: "Get a 6-character code & invite link. You control playback."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        HapticService.toggle()
                        self.jam.startRoom()
                    } label: {
                        Label(String(localized: "Start"), systemImage: "person.2.wave.2.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .background(self.surfaceBackground)
        }
    }

    private var joinSection: some View {
        let isJoinValid = ListenTogetherConstants.normalizeCode(self.joinCodeInput) != nil
        return VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Join a Room"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "Type the 6-character code from the host, or paste an invite link."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    TextField(String(localized: "DMS-XCA or invite link"), text: self.$joinCodeInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14, design: .monospaced))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                        )
                        .onSubmit {
                            self.joinRoomFromInput()
                        }

                    Button {
                        HapticService.toggle()
                        self.joinRoomFromInput()
                    } label: {
                        Text(String(localized: "Join"))
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .disabled(!isJoinValid)
                }

                if let errorMessage = self.jam.errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 12))
                        Text(errorMessage)
                            .font(.system(size: 12))
                    }
                    .foregroundStyle(.red)
                }
            }
            .padding(18)
            .background(self.surfaceBackground)
        }
    }

    private var relayFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    self.isRelayExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(self.isRelayExpanded ? 90 : 0))
                    Text(String(localized: "Relay Server"))
                        .font(.system(size: 12, weight: .medium))
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(self.relayHostDisplay)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if self.isRelayExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField(String(localized: "wss://..."), text: self.$jam.serverURL)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        Button(String(localized: "Reset")) {
                            self.jam.resetServerURL()
                        }
                        .controlSize(.small)
                    }
                    Text(String(localized: "Audio streams directly from YouTube on each listener's device. Only lightweight sync metadata passes through the relay."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .background(self.surfaceBackground)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var relayHostDisplay: String {
        URL(string: self.jam.serverURL)?.host ?? self.jam.serverURL
    }

    // MARK: - Active room

    private var activeRoom: some View {
        VStack(alignment: .leading, spacing: 24) {
            self.activeHeroBar

            if let noticeMessage = self.jam.noticeMessage {
                self.banner(message: noticeMessage, color: PackageResourceLookup.brandAccent) {
                    self.jam.clearNotice()
                }
            }
            if let errorMessage = self.jam.errorMessage {
                self.banner(message: errorMessage, color: .red) {
                    self.jam.clearError()
                }
            }

            self.listenersStrip
            self.controlsSurface
            self.queueSection
        }
        .frame(maxWidth: 780, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.top, 24)
        .padding(.bottom, 36)
    }

    private var activeHeroBar: some View {
        let formattedCode = self.jam.roomCode.map(ListenTogetherConstants.formatCode) ?? "------"
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 12) {
                self.statusBadge
                Text(String(localized: "\(self.jam.members.count) of \(ListenTogetherConstants.maxMembers) listening"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    HapticService.toggle()
                    self.jam.leaveRoom()
                } label: {
                    Label(
                        self.jam.isHost ? String(localized: "End Room") : String(localized: "Leave"),
                        systemImage: self.jam.isHost ? "xmark.circle.fill" : "rectangle.portrait.and.arrow.right"
                    )
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(alignment: .center, spacing: 16) {
                Button {
                    self.copyRoomCode()
                } label: {
                    HStack(spacing: 10) {
                        Text(formattedCode)
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                            .tracking(1.5)
                        Image(systemName: self.copiedBadge == "code" ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(self.copiedBadge == "code" ? Color.green : Color.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help(String(localized: "Click to copy room code"))
                .disabled(self.jam.roomCode == nil)

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        HapticService.toggle()
                        self.copyRoomCode()
                    } label: {
                        Label(
                            self.copiedBadge == "code" ? String(localized: "Copied Code") : String(localized: "Copy Code"),
                            systemImage: self.copiedBadge == "code" ? "checkmark" : "number"
                        )
                        .font(.system(size: 12.5, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(self.jam.roomCode == nil)

                    Button {
                        HapticService.toggle()
                        self.copyInviteLink()
                    } label: {
                        Label(
                            self.copiedBadge == "link" ? String(localized: "Link Copied!") : String(localized: "Share Invite Link"),
                            systemImage: self.copiedBadge == "link" ? "checkmark" : "link"
                        )
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .disabled(self.jam.shareURL == nil)
                }
            }
        }
        .padding(20)
        .background(self.surfaceBackground)
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(self.statusColor)
                .frame(width: 7, height: 7)
            Text(self.statusText)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(self.statusColor)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(self.statusColor.opacity(0.14), in: Capsule())
    }

    private var statusText: String {
        switch self.jam.phase {
        case .connecting:
            String(localized: "Connecting…")
        case .reconnecting:
            String(localized: "Reconnecting…")
        default:
            self.jam.isHost ? String(localized: "Hosting") : String(localized: "Listening")
        }
    }

    private var statusColor: Color {
        switch self.jam.phase {
        case .connecting, .reconnecting:
            .orange
        default:
            self.jam.isHost ? .green : PackageResourceLookup.brandAccent
        }
    }

    // MARK: - Listeners strip (never truncates names)

    private var listenersStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Listeners"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            if self.jam.members.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(String(localized: "Waiting for listeners…"))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(self.jam.members, id: \.id) { member in
                            self.listenerPill(member)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func listenerPill(_ member: JamMember) -> some View {
        let isHost = member.id == self.jam.hostID
        let isYou = member.id == self.jam.youID
        let initial = member.name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"

        return HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(isHost ? Color.orange.opacity(0.22) : PackageResourceLookup.brandAccent.opacity(0.2))
                    .frame(width: 24, height: 24)
                if isHost {
                    Image(systemName: "crown.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                } else {
                    Text(initial)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(PackageResourceLookup.brandAccent)
                }
            }

            Text(member.name)
                .font(.system(size: 13, weight: .medium))
                .fixedSize(horizontal: true, vertical: false)

            if isYou {
                Text(String(localized: "You"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PackageResourceLookup.brandAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(PackageResourceLookup.brandAccent.opacity(0.15), in: Capsule())
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 12)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.055), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    // MARK: - Controls

    @ViewBuilder
    private var controlsSurface: some View {
        if self.jam.isHost {
            self.hostControls
        } else if self.jam.isGuest {
            self.guestControls
        }
    }

    private var hostControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Permissions & Queue"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                self.switchRow(
                    title: String(localized: "Guest playback controls"),
                    subtitle: String(localized: "Allow listeners to play, pause, skip, and seek"),
                    isOn: Binding(
                        get: { self.jam.guestsCanControl },
                        set: { self.jam.setGuestPermissions(control: $0, queue: self.jam.guestsCanQueue) }
                    )
                )

                Divider()
                    .opacity(0.35)
                    .padding(.leading, 16)

                self.switchRow(
                    title: String(localized: "Guest queue additions"),
                    subtitle: String(localized: "Allow listeners to add up to \(ListenTogetherConstants.guestWaitingCap) songs at a time"),
                    isOn: Binding(
                        get: { self.jam.guestsCanQueue },
                        set: { self.jam.setGuestPermissions(control: self.jam.guestsCanControl, queue: $0) }
                    )
                )

                Divider()
                    .opacity(0.35)
                    .padding(.leading, 16)

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Queue order"))
                            .font(.system(size: 13.5, weight: .medium))
                        Text(self.jam.queueOrder == .added
                            ? String(localized: "Play queued songs in the order they were added")
                            : String(localized: "Rotate fairly between listeners one song at a time"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker(
                        String(localized: "Queue Order"),
                        selection: Binding(
                            get: { self.jam.queueOrder },
                            set: { self.jam.setQueueOrder($0) }
                        )
                    ) {
                        Text(JamQueueOrder.added.displayName).tag(JamQueueOrder.added)
                        Text(JamQueueOrder.byListener.displayName).tag(JamQueueOrder.byListener)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(self.surfaceBackground)
        }
    }

    private func switchRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private var guestControls: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                self.permissionPill(
                    icon: "playpause.fill",
                    text: self.jam.guestsCanControl ? String(localized: "Playback On") : String(localized: "Host-Only Playback"),
                    isOn: self.jam.guestsCanControl
                )
                self.permissionPill(
                    icon: "text.badge.plus",
                    text: self.jam.guestsCanQueue ? String(localized: "Can Add Songs") : String(localized: "Adding Off"),
                    isOn: self.jam.guestsCanQueue
                )
            }

            Spacer()

            if self.jam.guestsCanControl {
                HStack(spacing: 4) {
                    Button {
                        self.jam.requestPrevious()
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 12))
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Previous Song"))

                    Button {
                        self.jam.requestTogglePlayPause()
                    } label: {
                        Image(systemName: self.playerService.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13))
                            .frame(width: 32, height: 32)
                            .background(PackageResourceLookup.brandAccent, in: Circle())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help(self.playerService.isPlaying ? String(localized: "Pause") : String(localized: "Play"))

                    Button {
                        self.jam.requestSkip()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 12))
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Next Song"))
                }
            }

            Button {
                HapticService.toggle()
                self.jam.resyncNow()
            } label: {
                Label(String(localized: "Resync"), systemImage: "arrow.clockwise")
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Jump to the host's current position"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(self.surfaceBackground)
    }

    private func permissionPill(icon: String, text: String, isOn: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5))
            Text(text)
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(isOn ? PackageResourceLookup.brandAccent : Color.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background((isOn ? PackageResourceLookup.brandAccent : Color.secondary).opacity(0.12), in: Capsule())
    }

    // MARK: - Borderless Room Queue

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(String(localized: "Room Queue"))
                    .font(.system(size: 15, weight: .semibold))
                if !self.playerService.queueEntries.isEmpty {
                    Text("\(self.playerService.queueEntries.count)")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Spacer()
            }

            if self.playerService.queueEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text(String(localized: "Play any song or album to share it with the room"))
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .background(self.surfaceBackground)
            } else {
                LazyVStack(spacing: 2) {
                    ForEach(Array(self.playerService.queueEntries.enumerated()), id: \.element.id) { index, entry in
                        self.queueRow(entry: entry, index: index)
                    }
                }
            }
        }
    }

    private func queueRow(entry: QueueEntry, index: Int) -> some View {
        let isActive = entry.id == self.playerService.playingEntryID
        let isHovered = self.hoveredQueueEntryID == entry.id
        let canJump = self.jam.isHost || self.jam.guestsCanControl
        let addedBy = self.jam.queueAttribution[entry.id]?.by.flatMap { $0.isEmpty ? nil : $0 }

        return Button {
            if canJump {
                self.jam.requestJump(toQueueIndex: index)
            }
        } label: {
            HStack(spacing: 12) {
                SongThumbnailView(song: entry.song, size: 42, cornerRadius: 7)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.song.title)
                        .font(.system(size: 13.5, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? PackageResourceLookup.brandAccent : Color.primary)
                        .lineLimit(1)
                    Text(entry.song.artistsDisplay.isEmpty ? String(localized: "Unknown Artist") : entry.song.artistsDisplay)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 10)

                if let addedBy {
                    Text(addedBy)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(PackageResourceLookup.brandAccent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(PackageResourceLookup.brandAccent.opacity(0.13), in: Capsule())
                        .lineLimit(1)
                }

                if isActive {
                    Image(systemName: "waveform")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(PackageResourceLookup.brandAccent)
                }

                if entry.song.duration != nil {
                    Text(entry.song.durationDisplay)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .frame(minWidth: 36, alignment: .trailing)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isActive
                            ? PackageResourceLookup.brandAccent.opacity(0.13)
                            : (isHovered && canJump ? Color.primary.opacity(0.05) : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            self.hoveredQueueEntryID = hovering ? entry.id : (self.hoveredQueueEntryID == entry.id ? nil : self.hoveredQueueEntryID)
        }
    }

    // MARK: - Shared styling

    private var surfaceBackground: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.primary.opacity(0.045))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
    }

    private func banner(message: String, color: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: color == .red ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(color)
            Text(message)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(String(localized: "Dismiss"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Actions

    private func syncPendingJoinCode() {
        guard !self.jam.pendingJoinCode.isEmpty else { return }
        self.joinCodeInput = self.jam.pendingJoinCode
    }

    private func joinRoomFromInput() {
        guard let code = ListenTogetherConstants.normalizeCode(self.joinCodeInput) else { return }
        self.jam.joinRoom(code: code)
    }

    private func copyRoomCode() {
        guard let roomCode = self.jam.roomCode else { return }
        self.copyToPasteboard(ListenTogetherConstants.formatCode(roomCode))
        self.copiedBadge = "code"
    }

    private func copyInviteLink() {
        guard let shareURL = self.jam.shareURL else { return }
        self.copyToPasteboard(shareURL)
        self.copiedBadge = "link"
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}
