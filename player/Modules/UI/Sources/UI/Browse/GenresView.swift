import Persistence
import SwiftUI

// MARK: - GenresView

/// Lists all genres in the library.  Selecting a genre pushes a track list.
public struct GenresView: View {
    public var library: LibraryViewModel
    /// The toolbar search query, passed as a value so a keystroke re-renders
    /// this view without it observing the whole library view model.
    public var searchQuery: String

    @State private var genres: [String] = []
    @State private var trackCounts: [String: Int] = [:]
    /// Card data (counts + cover paths) keyed by genre, for grid mode. Loaded
    /// alongside the list fetch so switching modes never refetches.
    @State private var cardData: [String: CollectionCardData] = [:]
    @State private var isLoading = true
    /// Persisted list sort order; defaults to song count (the historical order).
    @AppStorage("genres.sortOrder") private var sortOrder: GenreSortOrder = .songCount
    /// Persisted List vs Grid mode; defaults to List so the view is unchanged
    /// until the user opts in (ADR-073). String-backed so the "View as" menu's
    /// writes reliably redraw this listing (ADR-074).
    @CollectionViewModeStorage("genres.viewMode") private var viewMode
    /// Follows the list so it can reopen where it was left.
    @State private var scrollTracker = ListScrollTracker()

    public init(library: LibraryViewModel, searchQuery: String) {
        self.library = library
        self.searchQuery = searchQuery
    }

    /// The genres surviving the active search filter, in display order.
    private var visibleGenres: [String] {
        let query = self.searchQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return self.genres }
        return self.genres.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    public var body: some View {
        Group {
            if self.isLoading {
                LoadingState(revealDelay: LoadingState.browseRevealDelay)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if self.genres.isEmpty {
                EmptyState(
                    symbol: "tag",
                    title: L10n.string("No Genres"),
                    message: L10n.string("No genre tags found in your library.")
                )
            } else if self.visibleGenres.isEmpty {
                let query = self.searchQuery.trimmingCharacters(in: .whitespaces)
                EmptyState(
                    symbol: "magnifyingglass",
                    title: L10n.string("No Results"),
                    message: L10n.string("No genres match \u{201C}\(query)\u{201D}.")
                )
            } else if self.viewMode == .grid {
                self.genreGrid
            } else {
                self.genreList
            }
        }
        .navigationTitle(L10n.string("Genres"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                CollectionViewModeToggle(mode: self.$viewMode)
            }
            ToolbarItem(placement: .primaryAction) {
                SortMenu(selection: self.$sortOrder, help: L10n.string("Choose how genres are sorted"))
            }
        }
        .task {
            let trackRepo = TrackRepository(database: self.library.database)
            let albumRepo = AlbumRepository(database: self.library.database)
            async let genresFetch = recoveredRead("genres.allGenres.failed") {
                try await trackRepo.allGenres()
            }
            async let countsFetch = recoveredRead("genres.trackCounts.failed") {
                try await trackRepo.genreTrackCounts()
            }
            async let cardsFetch = recoveredRead("genres.cards.failed") {
                try await albumRepo.fetchGenreCards()
            }
            let allGenres = await genresFetch ?? []
            self.trackCounts = await countsFetch ?? [:]
            self.cardData = await Dictionary(uniqueKeysWithValues: (cardsFetch ?? []).map { ($0.name, $0) })
            self.genres = self.sortedGenres(allGenres)
            self.isLoading = false
        }
        // Re-sort in place when the user changes the order (no refetch).
        .onChange(of: self.sortOrder) { _, _ in self.genres = self.sortedGenres(self.genres) }
    }

    /// Grid of genre cards, ordered by the same sorted `genres` array the list
    /// uses so the SortMenu reorders both modes identically.
    private var genreGrid: some View {
        CollectionCardGrid(
            models: self.visibleGenres.map { name in
                let data = self.cardData[name]
                return CollectionCardModel(
                    id: name,
                    title: name,
                    albumCount: data?.albumCount ?? 0,
                    songCount: data?.songCount ?? self.trackCounts[name] ?? 0,
                    coverArtPaths: data?.coverArtPaths ?? []
                )
            },
            placeholderSymbol: "tag",
            cardAccessibilityHint: L10n.string("Opens this genre's songs"),
            onOpen: { name in
                self.library.lastVisitedGenre = name
                Task { await self.library.selectDestination(.genre(name)) }
            },
            contextMenu: { _ in EmptyView() },
            scrollOffset: Binding(
                get: { self.library.genreGridScrollOffset },
                set: { self.library.genreGridScrollOffset = $0 }
            ),
            searchQuery: self.searchQuery
        )
    }

    /// Sorts `items` by the current ``sortOrder`` via the shared algorithm.
    private func sortedGenres(_ items: [String]) -> [String] {
        CollectionSort.apply(items, byName: self.sortOrder == .genreName, counts: self.trackCounts)
    }

    private var genreList: some View {
        ScrollViewReader { proxy in
            self.genreListContent
                // The tracker puts the list back exactly where it was; the
                // last-visited genre is centred only when nothing is saved.
                .onAppear { self.restoreScrollPosition(proxy) }
                .remembersScroll(self.scrollTracker, in: self.library.scrollMemory, as: self.scrollKey)
        }
    }

    private var scrollKey: ListScrollMemory.Key {
        .init(destination: .genres, query: self.searchQuery)
    }

    /// Centres the last-visited genre when this list has no saved place.
    private func restoreScrollPosition(_ proxy: ScrollViewProxy) {
        guard self.library.scrollMemory.position(for: self.scrollKey) == nil,
              let genre = self.library.lastVisitedGenre else { return }
        proxy.scrollTo(genre, anchor: .center)
    }

    private var genreListContent: some View {
        List(self.visibleGenres, id: \.self) { genre in
            CollectionListRow(name: genre, symbol: "tag.fill", songCount: self.trackCounts[genre])
                .contentShape(Rectangle())
                .leadsScroll(self.scrollTracker, isFirst: genre == self.visibleGenres.first)
                .onTapGesture {
                    // Snapshot the visited genre so the list scrolls it back into
                    // view when it's rebuilt on the way back (#349).
                    self.library.lastVisitedGenre = genre
                    Task { await self.library.selectDestination(.genre(genre)) }
                }
                .accessibilityLabel(genre)
                .accessibilityAddTraits(.isButton)
        }
    }
}
