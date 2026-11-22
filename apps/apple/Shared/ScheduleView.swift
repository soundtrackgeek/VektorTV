import SwiftUI

struct ScheduleView: View {
    let channel: Channel
    let library: LibraryStore
    let playback: PlaybackStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScheduleContent(channel: channel, library: library, playback: playback, onWatch: { dismiss() })
            .navigationTitle("Programme guide")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        #if os(tvOS)
                        .onExitCommand { dismiss() }
                        #endif
                }
            }
    }
}

struct ScheduleContent: View {
    let channel: Channel
    let library: LibraryStore
    let playback: PlaybackStore
    var onWatch: () -> Void = {}
    @State private var programmes: [Programme] = []
    @State private var loading = true
    @State private var message: String?
    @State private var attempt = 0
    private func watch() {
        onWatch()
        Task {
            await playback.play(channel, library: library)
            if playback.channel?.id == channel.id { playback.isPresented = true }
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 16) {
                    ChannelLogo(channel: channel)
                    Text(channel.name).font(Theme.sectionFont)
                }
                Button(action: watch) { Label("Watch live", systemImage: "play.fill") }
                    .buttonStyle(CinemaButtonStyle(prominent: true))
                if loading { ProgressView("Loading schedule…") }
                if let message {
                    Text(message).foregroundStyle(.orange).font(Theme.detailFont)
                    Button("Retry programme guide") { attempt += 1 }.buttonStyle(CinemaButtonStyle())
                }
                if !loading && programmes.isEmpty && message == nil {
                    Text("No programme information is available for this channel.")
                        .font(Theme.bodyFont).foregroundStyle(Theme.muted)
                }
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    let now = context.date
                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(programmes) { programme in
                            let live = programme.contains(now)
                            Button(action: watch) {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 10) {
                                        if live {
                                            Text("ON NOW")
                                                .font(Theme.detailFont.weight(.semibold))
                                                .foregroundStyle(Theme.background)
                                                .padding(.horizontal, 8).padding(.vertical, 3)
                                                .background(Theme.accent, in: Capsule())
                                        }
                                        Text("\(programme.startsAt.formatted(date: .abbreviated, time: .shortened)) – \(programme.endsAt.formatted(date: .omitted, time: .shortened))")
                                            .font(Theme.detailFont).foregroundStyle(Theme.accent)
                                        if live {
                                            Text("· \(programme.remainingMinutes(at: now)) min left")
                                                .font(Theme.detailFont).foregroundStyle(Theme.muted)
                                        }
                                    }
                                    Text(programme.title).font(Theme.channelFont)
                                    if live {
                                        ProgressView(value: programme.progress(at: now)).tint(Theme.accent)
                                            .accessibilityLabel("Programme elapsed")
                                    }
                                    if !programme.description.isEmpty {
                                        Text(programme.description).font(Theme.detailFont).foregroundStyle(Theme.muted)
                                    }
                                    Rectangle().fill(Theme.line).frame(height: 1).padding(.top, 10)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(CinemaButtonStyle())
                            .accessibilityLabel("\(live ? "On now: " : "")\(programme.title). Watch \(channel.name) live")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(Theme.pageInset)
        }
        .background(Theme.background)
        .task(id: "\(channel.id)|\(attempt)|\(library.guideRevision)") {
            loading = true
            message = nil
            do {
                var values: [Programme] = try await library.call(CoreRequest(command: "schedule", id: channel.id))
                if values.isEmpty {
                    let _: Int = try await library.call(CoreRequest(command: "shortGuide", id: channel.id))
                    values = try await library.call(CoreRequest(command: "schedule", id: channel.id))
                }
                guard !Task.isCancelled else { return }
                programmes = values.filter { $0.endsAt > .now }
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
    }
}
