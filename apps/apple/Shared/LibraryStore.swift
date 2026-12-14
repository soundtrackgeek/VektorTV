import Foundation
import Observation

@MainActor @Observable
final class LibraryStore {
    var connection = ProviderConnection()
    var hasAccount = false
    var channels: [Channel] = []
    var groups: [ChannelGroup] = []
    var countries: [Country] = []
    var countryCode: String?
    var country: Country? { countries.first { $0.code == countryCode } }
    var availableGroups: [ChannelGroup] { country?.groups ?? groups }
    var total = 0
    var catalogCount = 0
    var search = ""
    var group: String?
    var section = LibrarySection.live
    var isLoading = false
    var isRefreshing = false
    var isLoadingGuide = false
    var message: String?
    var guideMessage: String?
    var guideRevision = 0
    var countrySelection = 0
    var startupComplete = false
    @ObservationIgnored private var core: CoreClient?
    @ObservationIgnored private var queryGeneration = 0
    @ObservationIgnored private var accountGeneration = 0
    @ObservationIgnored private var checkingRefresh = false
    @ObservationIgnored private var lastAutomaticCheck = Date.distantPast

    var channelQuery: ChannelQuery {
        ChannelQuery(search: search, group: group, country: countryCode,
            alphabetical: countryCode != nil && section != .history,
            favoritesOnly: section == .favorites, historyOnly: section == .history)
    }

    func start() async {
        guard !startupComplete else { return }
        startupComplete = true
        do {
            core = try await Task.detached(priority: .userInitiated) { try CoreClient() }.value
            if let saved = try CredentialStore.load() {
                connection = saved
                let _: Bool = try await call(CoreRequest(command: "restore", connection: saved))
                hasAccount = true
                await reloadDirectory()
                await updateStatus()
                if catalogCount == 0 { await connect(saved) }
                else { Task { await self.refreshIfNeeded() } }
            }
            #if DEBUG
            if !hasAccount && ProcessInfo.processInfo.arguments.contains("--use-development-account") {
                let env = ProcessInfo.processInfo.environment
                if let user = env["IPTV_USERNAME"], let password = env["IPTV_PASSWORD"] {
                    var development = ProviderConnection()
                    development.baseUrl = env["IPTV_URL"] ?? "http://ourxtream.com"
                    development.username = user
                    development.password = password
                    await connect(development)
                }
            }
            #endif
        } catch { message = error.localizedDescription }
    }

    func call<T: Decodable & Sendable>(_ request: CoreRequest, as type: T.Type = T.self) async throws -> T {
        guard let core else { throw AppFailure(message: "The local library is unavailable. Restart VektorTV.") }
        return try await core.call(request, as: type)
    }
    func connect(_ candidate: ProviderConnection, resetFilters: Bool = true) async {
        guard !isRefreshing, !isLoadingGuide else { return }
        isRefreshing = true
        message = nil
        defer { isRefreshing = false }
        do {
            let count: Int = try await call(CoreRequest(command: "refresh", connection: candidate))
            // Playback stops in Settings before replacing an account.
            connection = candidate
            hasAccount = true
            accountGeneration += 1
            catalogCount = count
            if resetFilters { group = nil; countryCode = nil }
            await reloadDirectory()
            try CredentialStore.save(candidate)
            await reload()
            Task { await self.refreshGuide() }
        } catch {
            message = error.localizedDescription
            // A successful import remains usable even if saving Keychain failed.
            await reload()
        }
    }
    func refreshGuide() async {
        guard hasAccount, !isLoadingGuide else { return }
        isLoadingGuide = true
        let account = accountGeneration
        guideMessage = nil
        defer { isLoadingGuide = false }
        do {
            let _: Int = try await call(CoreRequest(command: "guide"))
            if account == accountGeneration && hasAccount {
                guideRevision += 1
                await refreshProgrammeRows()
            }
        } catch { if account == accountGeneration && hasAccount { guideMessage = error.localizedDescription } }
    }
    func refreshIfNeeded() async {
        guard hasAccount, !isRefreshing, !isLoadingGuide, !checkingRefresh,
              Date.now.timeIntervalSince(lastAutomaticCheck) >= 300 else { return }
        checkingRefresh = true
        lastAutomaticCheck = .now
        let account = accountGeneration
        defer { checkingRefresh = false }
        do {
            let status: LibraryStatus = try await call(CoreRequest(command: "status"))
            guard account == accountGeneration, hasAccount, !Task.isCancelled else { return }
            catalogCount = status.channels
            let updated = status.updated.flatMap(Double.init) ?? 0
            if status.channels == 0 || Date.now.timeIntervalSince1970 - updated >= 21600 {
                await connect(connection, resetFilters: false)
            } else if status.guideNeedsRefresh {
                await refreshGuide()
            }
        } catch { if account == accountGeneration { guideMessage = error.localizedDescription } }
    }
    // A guide update must not cancel navigation, reset pagination or undo favorites.
    private func refreshProgrammeRows() async {
        let generation = queryGeneration
        var query = channelQuery
        let count = channels.count
        while query.offset < count {
            guard let page: ChannelPage = try? await call(CoreRequest(command: "list", query: query)),
                  generation == queryGeneration, !Task.isCancelled, !page.channels.isEmpty else { return }
            for (index, row) in page.channels.enumerated() {
                let position = query.offset + index
                guard channels.indices.contains(position), channels[position].id == row.id else { continue }
                channels[position].now = row.now
                channels[position].next = row.next
            }
            query.offset += page.channels.count
        }
    }
    private func reloadDirectory() async {
        let account = accountGeneration
        do {
            let fetchedGroups: [ChannelGroup] = try await call(CoreRequest(command: "groups"))
            let fetchedCountries: [Country] = try await call(CoreRequest(command: "countries"))
            guard account == accountGeneration else { return }
            groups = fetchedGroups
            countries = fetchedCountries
        } catch { if account == accountGeneration { message = error.localizedDescription } }
    }
    func reload(more: Bool = false) async {
        if more && (channels.isEmpty || isLoading) { return }
        queryGeneration += 1
        let generation = queryGeneration
        let account = accountGeneration
        isLoading = true
        defer { if generation == queryGeneration { isLoading = false } }
        do {
            var query = channelQuery
            query.offset = more ? channels.count : 0
            let page: ChannelPage = try await call(CoreRequest(command: "list", query: query))
            guard generation == queryGeneration, account == accountGeneration, !Task.isCancelled else { return }
            if more {
                let loaded = Set(channels.map(\.id))
                channels += page.channels.filter { !loaded.contains($0.id) }
            } else { channels = page.channels }
            total = page.total
        } catch { if generation == queryGeneration { message = error.localizedDescription } }
    }
    func updateStatus() async {
        do { let status: LibraryStatus = try await call(CoreRequest(command: "status")); catalogCount = status.channels }
        catch { message = error.localizedDescription }
    }
    @discardableResult
    func toggleFavorite(_ channel: Channel) async -> Bool {
        let nextFavorite = !channel.favorite
        let generation = queryGeneration
        do {
            let _: Bool = try await call(CoreRequest(command: "favorite", id: channel.id, favorite: nextFavorite))
            if generation == queryGeneration {
                if section == .favorites && !nextFavorite {
                    if let index = channels.firstIndex(where: { $0.id == channel.id }) {
                        channels.remove(at: index)
                        total = max(0, total - 1)
                    }
                } else if let index = channels.firstIndex(where: { $0.id == channel.id }) {
                    channels[index].favorite = nextFavorite
                }
            }
            return true
        } catch { message = error.localizedDescription; return false }
    }
    func toggleCountryFavorite(_ country: Country) async {
        let account = accountGeneration
        do {
            let _: Bool = try await call(CoreRequest(command: "favoriteCountry", id: country.code, favorite: !country.favorite))
            let updated: [Country] = try await call(CoreRequest(command: "countries"))
            if account == accountGeneration { countries = updated }
        } catch { message = error.localizedDescription }
    }
    func moveFavorite(_ id: String, targetId: String, before: Bool) async -> Bool {
        let generation = queryGeneration
        do {
            let _: Bool = try await call(CoreRequest(command: "moveFavorite", id: id, targetId: targetId, before: before))
            // Keep the loaded pages so arranging a later page does not jump back.
            if generation == queryGeneration, section == .favorites,
               let source = channels.firstIndex(where: { $0.id == id }) {
                let moved = channels.remove(at: source)
                if let target = channels.firstIndex(where: { $0.id == targetId }) {
                    channels.insert(moved, at: target + (before ? 0 : 1))
                } else { channels.insert(moved, at: source) }
            }
            return true
        } catch { message = error.localizedDescription; return false }
    }
    func openFavorites() {
        clearCountry()
        section = .favorites
        channels = []
    }
    func openCountry(_ country: Country, group: String?) {
        countrySelection += 1
        total = 0
        countryCode = country.code
        self.group = group
        search = ""
        section = .live
        channels = []
    }
    func clearCountry() {
        countryCode = nil
        group = nil
        search = ""
    }
    func forget() async throws {
        try CredentialStore.delete()
        let _: Bool = try await call(CoreRequest(command: "disconnect"))
        accountGeneration += 1
        queryGeneration += 1
        isLoading = false
        hasAccount = false
        connection = ProviderConnection()
        channels = []
        groups = []
        countries = []
        countryCode = nil
        group = nil
        catalogCount = 0
        total = 0
        message = nil
        guideMessage = nil
    }
}
