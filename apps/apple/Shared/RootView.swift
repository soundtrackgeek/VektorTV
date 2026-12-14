import SwiftUI

private enum WorkspaceTab: String, CaseIterable {
    case watch = "Watch"
    case guide = "TV Guide"
    case countries = "Countries"
    case favorites = "Favorites"
}

struct RootView: View {
    @Bindable var library: LibraryStore
    @Bindable var playback: PlaybackStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var tab = WorkspaceTab.watch
    @State private var settingsPresented = false
    @State private var scheduleChannel: Channel?
    @State private var guideChannel: Channel?
    @State private var programmeSearchPresented = false
    #if os(tvOS)
    // The workspace uses tab selection rather than NavigationStack destinations.
    // Keep its back history explicitly, including the filters that define a screen.
    private struct WorkspaceLocation: Equatable {
        let tab: WorkspaceTab
        let section: LibrarySection
        let search: String
        let group: String?
        let countryCode: String?
        let selectedCountryCode: String?
        let guideChannel: Channel?
    }
    @State private var backHistory: [WorkspaceLocation] = []
    @State private var selectedCountryCode: String?
    @State private var isRestoringHistory = false

    private func pushHistory(_ location: WorkspaceLocation) {
        if backHistory.last == location { return }
        backHistory.append(location)
        if backHistory.count > 30 { backHistory.removeFirst(backHistory.count - 30) }
    }
    #endif

    private func navigate(to destination: WorkspaceTab, prepare: () -> Void = {}) {
        #if os(tvOS)
        if destination != tab {
            pushHistory(WorkspaceLocation(tab: tab, section: library.section,
                search: library.search, group: library.group, countryCode: library.countryCode,
                selectedCountryCode: selectedCountryCode, guideChannel: guideChannel))
        }
        #endif
        prepare()
        tab = destination
    }

    #if os(tvOS)
    private func goBack() {
        // Focus can still be in the workspace while a presentation animates in.
        if playback.isPresented { playback.isPresented = false; return }
        if settingsPresented { settingsPresented = false; return }
        if programmeSearchPresented { programmeSearchPresented = false; return }
        if scheduleChannel != nil { scheduleChannel = nil; return }
        // Header focus is outside CountryBrowser's local exit handler.
        if tab == .countries, selectedCountryCode != nil {
            selectedCountryCode = nil
            return
        }
        // At the root, a short Menu press stays in the app. The TV/Home button
        // still provides the system's normal way to leave VektorTV.
        guard let previous = backHistory.popLast() else { return }
        isRestoringHistory = true
        defer { isRestoringHistory = false }
        let filtersChanged = library.section != previous.section || library.search != previous.search
            || library.group != previous.group || library.countryCode != previous.countryCode
        if filtersChanged { library.channels = [] }
        library.section = previous.section
        library.search = previous.search
        library.group = previous.group
        library.countryCode = previous.countryCode
        selectedCountryCode = previous.selectedCountryCode
        guideChannel = previous.guideChannel
        tab = previous.tab
    }
    #endif

    private func openCountry(_ country: Country, group: String?) {
        navigate(to: .watch) { library.openCountry(country, group: group) }
    }

    private var queryKey: String {
        "\(library.search)|\(library.group ?? "")|\(library.section.rawValue)|\(library.countryCode ?? "")|\(library.hasAccount)|\(library.countrySelection)"
    }

    var body: some View {
        Group {
            if !library.startupComplete {
                ProgressView("Opening VektorTV…")
            } else if !library.hasAccount {
                NavigationStack { SettingsView(library: library, playback: playback) }
            } else {
                GeometryReader { geometry in
                    #if os(tvOS)
                    workspace(wide: true)
                    #else
                    workspace(wide: geometry.size.width >= 800 && !dynamicTypeSize.isAccessibilitySize)
                    #endif
                }
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .task(id: queryKey) {
            guard library.hasAccount else { return }
            if !library.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            await library.reload()
        }
        .sheet(isPresented: $settingsPresented) {
            NavigationStack {
                SettingsView(library: library, playback: playback)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { settingsPresented = false }
                                #if os(tvOS)
                                .onExitCommand { settingsPresented = false }
                                #endif
                        }
                    }
                    #if os(tvOS)
                    .onExitCommand { settingsPresented = false }
                    #endif
            }
        }
        .sheet(isPresented: $programmeSearchPresented) {
            NavigationStack {
                ProgrammeSearchView(library: library) { channel in
                    programmeSearchPresented = false
                    navigate(to: .watch)
                    Task { await playback.play(channel, library: library) }
                }
                #if os(tvOS)
                .onExitCommand { programmeSearchPresented = false }
                #endif
            }
        }
        .sheet(item: $scheduleChannel) { channel in
            NavigationStack {
                ScheduleView(channel: channel, library: library, playback: playback)
                    #if os(tvOS)
                    .onExitCommand { scheduleChannel = nil }
                    #endif
            }
        }
        .fullScreenCover(isPresented: $playback.isPresented) {
            FullScreenPlayer(playback: playback, library: library)
        }
        .onChange(of: library.section) { oldSection, section in
            #if os(tvOS)
            guard !isRestoringHistory else { return }
            if tab == .favorites && section != .favorites {
                pushHistory(WorkspaceLocation(tab: .favorites, section: oldSection,
                    search: library.search, group: library.group, countryCode: library.countryCode,
                    selectedCountryCode: selectedCountryCode, guideChannel: guideChannel))
                tab = .watch
            } else if tab == .watch && section == .favorites {
                pushHistory(WorkspaceLocation(tab: .watch, section: oldSection,
                    search: library.search, group: library.group, countryCode: library.countryCode,
                    selectedCountryCode: selectedCountryCode, guideChannel: guideChannel))
                tab = .favorites
            }
            #else
            if tab == .favorites && section != .favorites { tab = .watch }
            else if tab == .watch && section == .favorites { tab = .favorites }
            #endif
        }
        .onChange(of: library.hasAccount) { _, connected in
            if !connected {
                settingsPresented = false; guideChannel = nil
                #if os(tvOS)
                backHistory = []; selectedCountryCode = nil
                #endif
            }
        }
    }

    private func workspace(wide: Bool) -> some View {
        NavigationStack {
            VStack(spacing: 0) {
                header(wide: wide)
                Rectangle().fill(Theme.line).frame(height: 1)
                if let message = library.message {
                    StatusBanner(message: message) { library.message = nil }
                }
                if tab == .guide && library.isLoadingGuide {
                    ProgressView("Updating the programme guide…")
                        .font(Theme.detailFont).padding(8)
                }
                if let message = library.guideMessage {
                    StatusBanner(message: "Guide: \(message)") { library.guideMessage = nil }
                }
                if tab == .guide {
                    HStack {
                        Text("Explore channel schedules or search every guide.")
                            .font(Theme.detailFont).foregroundStyle(Theme.muted)
                        Spacer()
                        Button { programmeSearchPresented = true } label: {
                            Label("Search programmes", systemImage: "magnifyingglass")
                        }.buttonStyle(CinemaButtonStyle()).font(Theme.detailFont)
                    }.padding(.horizontal, Theme.pageInset).padding(.vertical, 8)
                }
                if tab == .countries {
                    #if os(tvOS)
                    CountryBrowser(library: library, selectedCode: $selectedCountryCode, open: openCountry)
                    #else
                    CountryBrowser(library: library, open: openCountry)
                    #endif
                } else if wide {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            channelBrowser(wide: true)
                                .frame(width: min(480, max(290, geometry.size.width * 0.29)))
                            Rectangle().fill(Theme.line).frame(width: 1)
                            if tab == .guide {
                                if let channel = guideChannel {
                                    ScheduleContent(channel: channel, library: library, playback: playback, onWatch: { navigate(to: .watch) })
                                        .id(channel.id)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                } else {
                                    ContentUnavailableView("What's on next", systemImage: "calendar",
                                        description: Text("Choose a channel to explore its programme schedule."))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            } else {
                                ViewingRoom(library: library, playback: playback, compact: false,
                                    availableHeight: geometry.size.height, schedule: { scheduleChannel = $0 })
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                                    #if os(tvOS)
                                    .focusSection()
                                    #endif
                            }
                        }
                        #if os(tvOS)
                        .focusSection()
                        .padding(.top, 18)
                        #endif
                    }
                } else {
                    channelBrowser(wide: false)
                }
                if tab != .watch && tab != .favorites, playback.channel != nil {
                    NowPlayingBar(playback: playback) { navigate(to: .watch) }
                }
            }
            .background(Theme.background)
            .toolbar(.hidden, for: .navigationBar)
            #if os(tvOS)
            .onExitCommand(perform: goBack)
            .onPlayPauseCommand {
                if playback.channel != nil && playback.error == nil {
                    playback.togglePause()
                }
            }
            #endif
        }
    }

    private func channelBrowser(wide: Bool) -> some View {
        ChannelBrowser(library: library, playback: playback, guide: tab == .guide,
            wide: wide, queryKey: queryKey,
            showCountries: { navigate(to: .countries) },
            selectedGuideID: guideChannel?.id,
            schedule: { channel in
                if wide && tab == .guide { guideChannel = channel }
                else { scheduleChannel = channel }
            })
    }

    private func header(wide: Bool) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 20) {
                HStack(spacing: 3) {
                    Text("VEKTOR").foregroundStyle(Theme.text)
                    Text("TV").foregroundStyle(Theme.accent)
                }
                .font(Theme.brandFont).tracking(4)
                .accessibilityElement(children: .ignore).accessibilityLabel("VektorTV")
                Spacer(minLength: 10)
                if wide { navigationTabs }
                Spacer(minLength: 10)
                Button { settingsPresented = true } label: {
                    Image(systemName: "gearshape").font(Theme.controlFont).frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(CinemaButtonStyle())
                .accessibilityLabel("Settings")
            }
            if !wide { ScrollView(.horizontal) { navigationTabs }.scrollIndicators(.hidden) }
        }
        .padding(.horizontal, Theme.pageInset)
        .padding(.vertical, Theme.headerInset)
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private var navigationTabs: some View {
        HStack(spacing: 4) {
            ForEach(WorkspaceTab.allCases, id: \.self) { item in
                Button {
                    navigate(to: item) {
                        if item == .favorites { library.openFavorites() }
                        else if item == .watch && library.section == .favorites { library.section = .live }
                        #if os(tvOS)
                        if item == .countries { selectedCountryCode = nil }
                        #endif
                    }
                } label: {
                    Text(item.rawValue)
                        .font(Theme.controlFont)
                        .foregroundStyle(tab == item ? Theme.text : Theme.muted)
                        .padding(.horizontal, 6).padding(.vertical, 12)
                        .overlay(alignment: .bottom) {
                            Capsule().fill(tab == item ? Theme.accent : .clear).frame(height: 3)
                                .padding(.horizontal, 16)
                        }
                }
                .buttonStyle(CinemaButtonStyle(horizontalInset: 2))
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
        }
    }
}

struct FullScreenPlayer: View {
    @Bindable var playback: PlaybackStore
    let library: LibraryStore
    @State private var showOverlay = true
    @State private var overlayGeneration = 0

    private func revealOverlay() {
        withAnimation(.easeIn(duration: 0.15)) { showOverlay = true }
        overlayGeneration += 1
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if playback.usesFallbackSurface {
                FallbackPlayer(videoView: playback.fallbackSurface, onZap: { direction in
                    revealOverlay()
                    Task { await playback.zap(direction, library: library) }
                }).ignoresSafeArea().accessibilityIdentifier("full-screen-player")
                #if os(iOS)
                .contentShape(Rectangle())
                .onTapGesture { revealOverlay() }
                #endif
            } else {
                NativePlayer(player: playback.player, onExit: { playback.isPresented = false },
                    onZap: { await playback.zap($0, library: library) }).ignoresSafeArea()
            }
            if playback.isLoading {
                ProgressView("Connecting to live stream…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let error = playback.error {
                VStack(spacing: 24) {
                    ContentUnavailableView("Playback unavailable", systemImage: "exclamationmark.tv", description: Text(error))
                    Button("Retry channel") {
                        if let channel = playback.channel { Task { await playback.play(channel, library: library, keepingScope: true) } }
                    }.buttonStyle(CinemaButtonStyle(prominent: true))
                    HStack(spacing: 24) {
                        Button("Previous channel") { Task { await playback.zap(-1, library: library) } }
                        Button("Next channel") { Task { await playback.zap(1, library: library) } }
                    }.buttonStyle(CinemaButtonStyle())
                    Button("Back to channels") { playback.isPresented = false }
                        .buttonStyle(CinemaButtonStyle())
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.background)
            }
            #if os(iOS)
            Button { playback.isPresented = false } label: {
                Image(systemName: "xmark.circle.fill").font(.title).padding()
            }.accessibilityLabel("Close full screen")
            #endif
        }
        .overlay(alignment: .bottom) {
            if playback.usesFallbackSurface && playback.error == nil && showOverlay {
                HStack(spacing: 24) {
                    Button("Previous channel") { revealOverlay(); Task { await playback.zap(-1, library: library) } }
                    Button(playback.isPaused ? "Resume playback" : "Pause playback") { playback.togglePause(); revealOverlay() }
                        .disabled(playback.isLoading)
                    Button("Next channel") { revealOverlay(); Task { await playback.zap(1, library: library) } }
                    Button("Stop playback") { playback.stop() }
                }
                .buttonStyle(CinemaButtonStyle())
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).stroke(Theme.line, lineWidth: 1).allowsHitTesting(false) }
                .padding()
                .transition(.opacity)
            }
        }
        .overlay(alignment: .topLeading) {
            if showOverlay && playback.error == nil, let channel = playback.channel {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    channelBanner(channel, at: context.date)
                }
                .padding(Theme.pageInset)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .onChange(of: playback.channel?.id) { _, _ in revealOverlay() }
        .task(id: "\(playback.channel?.id ?? "")|\(overlayGeneration)|\(playback.isLoading)|\(playback.isPaused)|\(playback.error != nil)") {
            if playback.isLoading || playback.isPaused || playback.error != nil {
                showOverlay = true
                return
            }
            do { try await Task.sleep(for: .milliseconds(4500)) } catch { return }
            withAnimation(.easeOut(duration: 0.35)) { showOverlay = false }
        }
        #if os(tvOS)
        .onExitCommand { playback.isPresented = false }
        .onPlayPauseCommand { playback.togglePause(); revealOverlay() }
        .onMoveCommand { _ in
            if playback.usesFallbackSurface { revealOverlay() }
        }
        #endif
    }

    private func channelBanner(_ channel: Channel, at date: Date) -> some View {
        let now = playback.currentProgramme.flatMap { $0.contains(date) ? $0 : nil }
            ?? channel.now.flatMap { $0.contains(date) ? $0 : nil }
        let next = playback.nextProgramme.flatMap { $0.startsAt > date ? $0 : nil }
            ?? channel.next.flatMap { $0.startsAt > date ? $0 : nil }
        return HStack(alignment: .top, spacing: 14) {
            ChannelLogo(channel: channel)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(channel.name)
                        .font(Theme.channelFont).foregroundStyle(Theme.text).lineLimit(1)
                        .accessibilityIdentifier("playing-channel-name")
                    Text(playback.isLoading ? "CONNECTING" : playback.isPaused ? "PAUSED" : "LIVE")
                        .font(Theme.detailFont.weight(.semibold))
                        .foregroundStyle(playback.isPaused ? Theme.muted : Theme.accent)
                }
                if let now {
                    Text(now.title)
                        .font(Theme.detailFont.weight(.medium)).foregroundStyle(Theme.text).lineLimit(1)
                    HStack(spacing: 10) {
                        Text("\(now.startsAt.formatted(date: .omitted, time: .shortened))–\(now.endsAt.formatted(date: .omitted, time: .shortened)) · \(now.remainingMinutes(at: date)) min left")
                            .font(Theme.detailFont).foregroundStyle(Theme.muted)
                    }
                    ProgressView(value: now.progress(at: date))
                        .tint(Theme.accent)
                        .frame(maxWidth: 320)
                }
                if let next {
                    Text("Up next · \(next.startsAt.formatted(date: .omitted, time: .shortened)) \(next.title)")
                        .font(Theme.detailFont).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(Theme.line, lineWidth: 1) }
        .frame(maxWidth: 640, alignment: .leading)
    }
}

struct NowPlayingBar: View {
    @Bindable var playback: PlaybackStore
    let returnToWatch: () -> Void
    var body: some View {
        HStack(spacing: 16) {
            Button(action: returnToWatch) {
                Label(playback.channel?.name ?? "Live TV", systemImage: "speaker.wave.2")
                    .lineLimit(1)
            }.buttonStyle(CinemaButtonStyle())
            Spacer()
            Button { playback.isPresented = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .buttonStyle(CinemaButtonStyle()).accessibilityLabel("Full screen")
            Button { playback.stop() } label: { Image(systemName: "stop.fill") }
                .buttonStyle(CinemaButtonStyle()).accessibilityLabel("Stop playback")
        }.font(Theme.detailFont).padding(Theme.contentInset).background(Theme.surface)
    }
}
