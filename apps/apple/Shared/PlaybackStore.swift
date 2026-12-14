import AVFoundation
import AVKit
import Observation
import SwiftUI
import VLCKit

/// Use monotonic time. Audio-only stations remain healthy until video appears.
struct LiveProgress {
    private var lastOutput: Duration = .zero
    private var hasVideo = false

    mutating func stalled(at now: Duration, video: Bool, audio: Bool = false, paused: Bool = false) -> Bool {
        hasVideo = hasVideo || video
        if paused || video || (audio && !hasVideo) { lastOutput = now }
        return now - lastOutput >= .seconds(12)
    }
}

struct LiveRetries {
    private var attempts: [Duration] = []

    mutating func allow(at now: Duration) -> Bool {
        attempts.removeAll { now - $0 >= .seconds(300) }
        guard attempts.count < 2 else { return false }
        attempts.append(now)
        return true
    }
}

@MainActor @Observable
final class PlaybackStore {
    let player = AVPlayer()
    var fallbackPlayer: VLCMediaPlayer?
    var usesFallbackSurface = false
    @ObservationIgnored let fallbackSurface = UIView()
    var channel: Channel?
    var currentProgramme: Programme?
    var nextProgramme: Programme?
    var isLoading = false
    var error: String?
    var isPresented = false
    var isPaused = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var programmeTask: Task<Void, Never>?
    @ObservationIgnored private var retries = LiveRetries()
    @ObservationIgnored private var recordedID: String?
    @ObservationIgnored private var browsingScope: ChannelQuery?
    @ObservationIgnored private var navigationGeneration = 0
    @ObservationIgnored private var navigationRequest = 0
    @ObservationIgnored private var navigationTask: Task<Channel?, Error>?

    init() {
        // VLCKit 4 defaults to synchronous decoder-thread callbacks. A pending
        // time notification can become the player's last owner during stop;
        // dealloc then re-enters VLC's already-held player lock and aborts.
        // Configure asynchronous main-queue delivery before creating any VLC
        // objects, also keeping its state/timer notifications on the UI thread.
        VLCLibrary.sharedEventsConfiguration = VLCEventsLegacyConfiguration()
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let paused = player.timeControlStatus == .paused
            Task { @MainActor [weak self] in
                guard let self, self.fallbackPlayer == nil, self.channel != nil else { return }
                self.isPaused = paused
            }
        }
    }

    func play(_ channel: Channel, library: LibraryStore, keepingScope: Bool = false) async {
        navigationGeneration += 1
        navigationTask?.cancel()
        navigationTask = nil
        if !keepingScope { browsingScope = library.channelQuery }
        await tune(channel, library: library)
    }

    /// Chain only the local neighbour lookups. Stream startup can be superseded,
    /// so every rapid swipe advances from the previous requested channel.
    func zap(_ direction: Int, library: LibraryStore) async -> Bool {
        guard let scope = browsingScope, let current = channel else { return false }
        let epoch = navigationGeneration
        navigationRequest += 1
        let request = navigationRequest
        let previous = navigationTask
        let lookup = Task { @MainActor () throws -> Channel? in
            let anchor = try await previous?.value ?? current
            guard epoch == navigationGeneration, !Task.isCancelled else { throw CancellationError() }
            let neighbour: ChannelNeighbour = try await library.call(CoreRequest(command: "adjacent", query: scope, id: anchor.id, direction: direction))
            return neighbour.channel
        }
        navigationTask = lookup
        do {
            guard let next = try await lookup.value, epoch == navigationGeneration else { return false }
            if request == navigationRequest { await tune(next, library: library, preservingSurface: true) }
            return epoch == navigationGeneration
        } catch {
            if epoch == navigationGeneration, request == navigationRequest {
                navigationTask = nil
                library.message = error.localizedDescription
            }
            return false
        }
    }

    private func tune(_ channel: Channel, library: LibraryStore, preservingSurface: Bool = false) async {
        let fullScreen = isPresented
        generation += 1
        clearPlayers(keepingNativeItem: preservingSurface)
        recordedID = nil
        retries = LiveRetries()
        error = nil
        isPaused = false
        isPresented = fullScreen
        let requestGeneration = generation
        self.channel = channel
        let now = Date.now
        currentProgramme = channel.now.flatMap { $0.contains(now) ? $0 : nil }
        nextProgramme = channel.next.flatMap { $0.startsAt > now ? $0 : nil }
        refreshProgrammes(for: channel, generation: requestGeneration, library: library)
        isLoading = true
        do {
            let source: PlaybackSource = try await library.call(CoreRequest(command: "stream", id: channel.id))
            guard requestGeneration == generation, !Task.isCancelled else { return }
            guard let url = URL(string: source.url), let fallbackURL = URL(string: source.fallbackUrl) else {
                throw AppFailure(message: "The provider returned an invalid stream address.")
            }
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
            let item = AVPlayerItem(url: url)
            item.externalMetadata = Self.externalMetadata(for: channel, programme: currentProgramme)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                let failed = item.status == .failed
                Task { @MainActor [weak self] in
                    guard let self, requestGeneration == self.generation, failed else { return }
                    self.startFallback(fallbackURL, generation: requestGeneration, channel: channel, library: library)
                }
            }
            player.replaceCurrentItem(with: item)
            player.play()
            monitorTask = Task { [weak self] in
                let start = ContinuousClock.now
                var progress = LiveProgress()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard let self, requestGeneration == self.generation, self.fallbackPlayer == nil else { return }
                    let time = item.currentTime()
                    let elapsed = start.duration(to: .now)
                    // Re-reading the same frame or advancing the audio clock is not video progress.
                    let fresh = output.hasNewPixelBuffer(forItemTime: time) &&
                        output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil
                    var suspended = self.player.timeControlStatus == .paused
                    #if os(iOS)
                    suspended = suspended || self.player.isExternalPlaybackActive
                    #endif
                    let stalled = progress.stalled(at: elapsed, video: fresh, paused: suspended)
                    if fresh && self.isLoading {
                        await self.didStart(channel, library: library)
                        guard !Task.isCancelled, requestGeneration == self.generation else { return }
                    }
                    let ended = item.duration.isNumeric && time >= item.duration
                    if self.isLoading ? elapsed >= .seconds(20) : (stalled || ended) {
                        self.startFallback(fallbackURL, generation: requestGeneration, channel: channel, library: library)
                        return
                    }
                }
            }
        } catch {
            guard requestGeneration == generation else { return }
            fail((error as? AppFailure)?.message ?? "Playback could not start. Check your audio output and try again.")
        }
    }

    private func startFallback(_ url: URL, generation requestGeneration: Int, channel: Channel, library: LibraryStore) {
        guard requestGeneration == generation, fallbackPlayer == nil, error == nil else { return }
        monitorTask?.cancel()
        itemObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        isLoading = true
        isPaused = false
        let fallback = VLCMediaPlayer(options: ["--quiet", "--no-video-title-show", "--network-caching=1200"])
        fallback.media = VLCMedia(url: url)
        fallback.drawable = fallbackSurface
        fallbackPlayer = fallback
        usesFallbackSurface = true
        fallback.play()
        monitorTask = Task { [weak self] in
            let start = ContinuousClock.now
            var progress = LiveProgress()
            var lastVideo: UInt64 = 0
            var lastAudio: UInt64 = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, requestGeneration == self.generation, self.fallbackPlayer === fallback else { return }
                let stats = fallback.media?.statistics
                let video = stats?.decodedVideo ?? 0
                let audio = stats?.decodedAudio ?? 0
                let elapsed = start.duration(to: .now)
                let state = fallback.state
                let stalled = progress.stalled(at: elapsed, video: video > lastVideo,
                    audio: audio > lastAudio, paused: state == .paused)
                if self.isLoading && state == .playing && (video > lastVideo || audio > lastAudio) {
                    await self.didStart(channel, library: library)
                    guard !Task.isCancelled, requestGeneration == self.generation else { return }
                }
                lastVideo = video
                lastAudio = audio
                let timedOut = self.isLoading ? elapsed >= .seconds(30) : stalled
                if state == .error || (!self.isLoading && state == .stopped) || timedOut {
                    guard self.recordedID == channel.id,
                          self.retries.allow(at: .seconds(ProcessInfo.processInfo.systemUptime)) else {
                        self.fail("Live playback was interrupted. Retry or choose another channel.")
                        return
                    }
                    // Release the old connection before reopening the live URL.
                    self.isLoading = true
                    fallback.stop()
                    fallback.drawable = nil
                    self.fallbackPlayer = nil
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard !Task.isCancelled, requestGeneration == self.generation else { return }
                    self.startFallback(url, generation: requestGeneration, channel: channel, library: library)
                    return
                }
            }
        }
    }

    private func didStart(_ channel: Channel, library: LibraryStore) async {
        usesFallbackSurface = fallbackPlayer != nil
        isLoading = false
        guard recordedID != channel.id else { return }
        recordedID = channel.id
        do { let _: Bool = try await library.call(CoreRequest(command: "watched", id: channel.id)) }
        catch { library.message = error.localizedDescription }
    }
    func togglePause() {
        if let fallback = fallbackPlayer {
            if fallback.state == .paused { fallback.play(); isPaused = false }
            else { fallback.pause(); isPaused = true }
        } else {
            if player.timeControlStatus == .paused { player.play(); isPaused = false }
            else { player.pause(); isPaused = true }
        }
    }
    static func externalMetadata(for channel: Channel, programme: Programme?) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.extendedLanguageTag = "und"
        title.value = (programme?.title ?? channel.name) as NSString
        if let copy = title.copy() as? AVMetadataItem { items.append(copy) }

        let detailParts = [channel.name, programme?.description].compactMap { value -> String? in
            guard let value, !value.isEmpty else { return nil }
            return value
        }
        if !detailParts.isEmpty {
            let desc = AVMutableMetadataItem()
            desc.identifier = .commonIdentifierDescription
            desc.extendedLanguageTag = "und"
            desc.value = detailParts.joined(separator: "\n") as NSString
            if let copy = desc.copy() as? AVMetadataItem { items.append(copy) }
        }
        return items
    }
    private func refreshProgrammes(for channel: Channel, generation requestGeneration: Int, library: LibraryStore) {
        programmeTask?.cancel()
        programmeTask = Task { [weak self] in
            do {
                let values: [Programme] = try await library.call(CoreRequest(command: "schedule", id: channel.id))
                guard let self, requestGeneration == self.generation, !Task.isCancelled else { return }
                let now = Date.now
                let active = values.first { $0.contains(now) } ?? channel.now.flatMap { $0.contains(now) ? $0 : nil }
                let upcoming = values.first { $0.startsAt > now } ?? channel.next.flatMap { $0.startsAt > now ? $0 : nil }
                self.currentProgramme = active
                self.nextProgramme = upcoming
                if self.fallbackPlayer == nil, let item = self.player.currentItem {
                    item.externalMetadata = Self.externalMetadata(for: channel, programme: active)
                }
            } catch {
                // Schedule lookup must never interrupt playback.
            }
        }
    }
    private func clearPlayers(keepingNativeItem: Bool = false) {
        monitorTask?.cancel()
        monitorTask = nil
        programmeTask?.cancel()
        programmeTask = nil
        itemObservation = nil
        player.pause()
        // Retain the paused live item during AVKit channel flipping so the
        // system continues accepting swipes while the next stream resolves.
        if !keepingNativeItem { player.replaceCurrentItem(with: nil) }
        fallbackPlayer?.stop()
        fallbackPlayer?.drawable = nil
        fallbackPlayer = nil
    }
    private func fail(_ message: String) {
        clearPlayers()
        isLoading = false
        error = message
    }
    func stop() {
        navigationGeneration += 1
        navigationTask?.cancel()
        navigationTask = nil
        browsingScope = nil
        usesFallbackSurface = false
        generation += 1
        clearPlayers()
        channel = nil
        currentProgramme = nil
        nextProgramme = nil
        recordedID = nil
        isLoading = false
        error = nil
        isPresented = false
        isPaused = false
    }
}

/// Keep VLC's drawable stable while reparenting its view between inline and
/// fullscreen containers. Replacing the drawable can leave an existing vout black.
struct FallbackPlayer: UIViewRepresentable {
    let videoView: UIView
    var onZap: ((Int) -> Void)? = nil
    func makeUIView(context: Context) -> UIView {
        #if os(tvOS)
        let container = RemotePlayerSurface()
        container.isUserInteractionEnabled = onZap != nil
        if onZap != nil {
            for direction in [-1, 1] {
                let swipe = UISwipeGestureRecognizer(target: context.coordinator, action: direction == 1 ? #selector(Coordinator.nextChannel) : #selector(Coordinator.previousChannel))
                swipe.direction = direction == 1 ? .right : .left
                swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
                container.addGestureRecognizer(swipe)
                let press = UITapGestureRecognizer(target: context.coordinator, action: direction == 1 ? #selector(Coordinator.nextChannel) : #selector(Coordinator.previousChannel))
                press.allowedPressTypes = [NSNumber(value: direction == 1 ? UIPress.PressType.rightArrow.rawValue : UIPress.PressType.leftArrow.rawValue)]
                container.addGestureRecognizer(press)
            }
        }
        #else
        let container = UIView()
        container.isUserInteractionEnabled = false
        #endif
        container.backgroundColor = .black
        attach(to: container)
        return container
    }
    func updateUIView(_ container: UIView, context: Context) {
        context.coordinator.onZap = onZap
        attach(to: container)
    }
    private func attach(to container: UIView) {
        guard videoView.superview !== container else { return }
        videoView.removeFromSuperview()
        videoView.frame = container.bounds
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(videoView)
    }
    func makeCoordinator() -> Coordinator { Coordinator(videoView, onZap: onZap) }
    final class Coordinator: NSObject {
        let videoView: UIView
        var onZap: ((Int) -> Void)?
        init(_ videoView: UIView, onZap: ((Int) -> Void)?) { self.videoView = videoView; self.onZap = onZap }
        @objc func nextChannel() { onZap?(1) }
        @objc func previousChannel() { onZap?(-1) }
    }
    static func dismantleUIView(_ container: UIView, coordinator: Coordinator) {
        if coordinator.videoView.superview === container { coordinator.videoView.removeFromSuperview() }
    }
}

#if os(tvOS)
private final class RemotePlayerSurface: UIView {
    override var canBecomeFocused: Bool { isUserInteractionEnabled }
}
#endif

struct NativePlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    var onExit: () -> Void = {}
    var onZap: (Int) async -> Bool = { _ in false }
    func makeCoordinator() -> Coordinator { Coordinator(onExit: onExit, onZap: onZap) }
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var onExit: () -> Void
        var onZap: (Int) async -> Bool
        init(onExit: @escaping () -> Void, onZap: @escaping (Int) async -> Bool) { self.onExit = onExit; self.onZap = onZap }
        #if os(tvOS)
        func playerViewController(_ playerViewController: AVPlayerViewController, skipToNextChannel completion: @escaping (Bool) -> Void) {
            // AVKit dismisses its channel interstitial from this completion.
            // An unisolated Task resumes off the main thread after onZap returns.
            Task { @MainActor in completion(await onZap(1)) }
        }
        func playerViewController(_ playerViewController: AVPlayerViewController, skipToPreviousChannel completion: @escaping (Bool) -> Void) {
            Task { @MainActor in completion(await onZap(-1)) }
        }
        func playerViewControllerShouldDismiss(_ playerViewController: AVPlayerViewController) -> Bool {
            // SwiftUI owns the presentation. AVKit must not dismiss the hosting controller itself.
            onExit()
            return false
        }
        #endif
    }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = context.coordinator
        controller.view.accessibilityIdentifier = "full-screen-player"
        #if os(iOS)
        controller.allowsPictureInPicturePlayback = true
        #endif
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onExit = onExit
        context.coordinator.onZap = onZap
        if controller.player !== player { controller.player = player }
    }
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        controller.delegate = nil
        controller.player = nil
    }
}

// A noninteractive AVPlayerLayer keeps remote focus in the channel browser and controls.
// Only one player surface is attached at a time when entering or leaving full screen.
struct InlinePlayer: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> InlinePlayerView {
        let view = InlinePlayerView()
        view.isUserInteractionEnabled = false
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }
    func updateUIView(_ view: InlinePlayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
    static func dismantleUIView(_ view: InlinePlayerView, coordinator: ()) {
        view.playerLayer.player = nil
    }
}
final class InlinePlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
