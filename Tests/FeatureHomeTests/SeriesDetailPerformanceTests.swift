import CoreModels
@testable import FeatureHomeCore
import MetadataKit
import Observation
import os
import XCTest

@MainActor
final class SeriesDetailPerformanceTests: XCTestCase {
    private actor TestLatch {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func open() {
            guard !opened else { return }
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private func makeSeries(_ id: String = "show", title: String = "Show") -> MediaItem {
        MediaItem(id: id, title: title, kind: .series)
    }

    private func makeSeason(_ id: String, number: Int, seriesID: String = "show") -> MediaItem {
        MediaItem(
            id: id,
            title: "Season \(number)",
            kind: .season,
            seasonNumber: number,
            seriesID: seriesID
        )
    }

    private func makeEpisode(_ id: String, number: Int, seasonID: String, seriesID: String = "show") -> MediaItem {
        MediaItem(
            id: id,
            title: "Episode \(number)",
            kind: .episode,
            episodeNumber: number,
            seriesID: seriesID,
            seasonID: seasonID
        )
    }

    func testOpeningSeasonWithKnownSeriesIDSkipsSerialSeasonItemFetch() async {
        let show = makeSeries("show")
        let s1 = makeSeason("s1", number: 1, seriesID: "show")
        let s2 = makeSeason("s2", number: 2, seriesID: "show")
        let provider = FakeMediaProvider(allItems: [show, s1, s2])
        provider.childrenByParent = ["show": [s1, s2]]

        let vm = ItemDetailViewModel(
            provider: provider,
            itemID: "s2",
            initialItem: s2,
            onlineTrailerResolver: { _ in [] },
            playableVideoIDResolver: { _ in nil },
            trailerCache: TrailerResolutionCache()
        )
        await vm.load()

        XCTAssertEqual(vm.state.value?.item.id, "show")
        XCTAssertEqual(vm.preselectedSeasonID, "s2")
        XCTAssertEqual(provider.itemCallCount(for: "s2"), 0, "Known parent seriesID must skip serial season fetch")
        XCTAssertEqual(provider.itemCallCount(for: "show"), 1)
    }

    func testActiveSeasonEpisodesPersistBoundedAndRestoreBeforeLiveFetch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeriesDetailPerf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = DetailSnapshotCache(directory: dir)

        let show = makeSeries("show")
        let s1 = makeSeason("s1", number: 1)
        let s2 = makeSeason("s2", number: 2)
        // 75 episodes verifies the 60-episode snapshot bound.
        let s1Episodes = (1...75).map { makeEpisode("e\($0)", number: $0, seasonID: "s1") }
        let s2Episodes = [makeEpisode("s2-e1", number: 1, seasonID: "s2")]

        let provider = FakeMediaProvider(allItems: [show, s1, s2])
        provider.childrenByParent = [
            "show": [s1, s2],
            "s1": s1Episodes,
            "s2": s2Episodes
        ]

        let firstVM = ItemDetailViewModel(
            provider: provider,
            itemID: "show",
            sourceAccountID: "acct-1",
            onlineTrailerResolver: { _ in [] },
            playableVideoIDResolver: { _ in nil },
            trailerCache: TrailerResolutionCache(),
            snapshotCache: cache
        )
        await firstVM.load()
        firstVM.setActiveSeason("s1")
        await firstVM.loadEpisodes(for: "s1")
        let writesAfterActiveSeason = firstVM.snapshotPersistWriteCount
        XCTAssertGreaterThan(writesAfterActiveSeason, 0)

        // Prewarming neighboring season s2 must not trigger redundant snapshot writes.
        await firstVM.loadEpisodes(for: "s2")
        XCTAssertEqual(
            firstVM.snapshotPersistWriteCount,
            writesAfterActiveSeason,
            "Neighboring season prewarm must not redundantly call persistSnapshot()"
        )

        // Wait for the debounced background disk write (150ms debounce in ItemDetailViewModel).
        var persisted: DetailSnapshotCache.Snapshot?
        for _ in 0..<60 {
            if let snap = await cache.snapshot(for: "acct-1|show"), !snap.seasonEpisodes.isEmpty {
                persisted = snap
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let snapshot = try XCTUnwrap(persisted)
        XCTAssertEqual(snapshot.seasonEpisodes["s1"]?.count, 60, "Persisted episodes must be bounded")
        XCTAssertNil(snapshot.seasonEpisodes["s2"], "Only active season episodes should be persisted")

        // Reopen with a gated provider so we observe the instant cached episode restore before live completes.
        let liveGate = TestLatch()
        let reopenProvider = FakeMediaProvider(allItems: [show, s1, s2])
        reopenProvider.childrenByParent = [
            "show": [s1, s2],
            "s1": s1Episodes
        ]
        reopenProvider.itemGate = ["show": { await liveGate.wait() }]

        let reopenedVM = ItemDetailViewModel(
            provider: reopenProvider,
            itemID: "show",
            sourceAccountID: "acct-1",
            onlineTrailerResolver: { _ in [] },
            playableVideoIDResolver: { _ in nil },
            trailerCache: TrailerResolutionCache(),
            snapshotCache: cache
        )
        let loadTask = Task { @MainActor in await reopenedVM.load() }
        let s1State = reopenedVM.seasonState(for: "s1")

        for _ in 0..<80 {
            if s1State.cachedEpisodes != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(s1State.loadState, .notLoaded)
        XCTAssertEqual(s1State.cachedEpisodes?.count, 60)
        XCTAssertEqual(s1State.episodes?.count, 60)
        XCTAssertTrue(s1State.isRefreshing)

        await liveGate.open()
        await loadTask.value
        reopenedVM.setActiveSeason("s1")
        await reopenedVM.loadEpisodes(for: "s1")

        XCTAssertEqual(s1State.loadState, .loaded(s1State.episodes ?? []))
        XCTAssertEqual(s1State.episodes?.count, 75)
        XCTAssertNil(s1State.cachedEpisodes)
        XCTAssertFalse(s1State.isRefreshing)
    }

    func testSeasonPrewarmDoesNotInvalidateActiveSeasonObserver() async {
        let show = makeSeries("show")
        let s1 = makeSeason("s1", number: 1)
        let s2 = makeSeason("s2", number: 2)
        let provider = FakeMediaProvider(allItems: [show, s1, s2])
        provider.childrenByParent = [
            "show": [s1, s2],
            "s1": [makeEpisode("e1", number: 1, seasonID: "s1")],
            "s2": [makeEpisode("e2", number: 1, seasonID: "s2")]
        ]

        let vm = ItemDetailViewModel(
            provider: provider,
            itemID: "show",
            onlineTrailerResolver: { _ in [] },
            playableVideoIDResolver: { _ in nil },
            trailerCache: TrailerResolutionCache()
        )
        await vm.load()
        vm.setActiveSeason("s1")

        let s1State = vm.seasonState(for: "s1")
        // Verify stable instance identity across repeated lookups.
        XCTAssertTrue(s1State === vm.seasonState(for: "s1"))

        let s1ObservedChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = s1State.loadState
            _ = s1State.episodes
            _ = s1State.isRefreshing
        } onChange: {
            s1ObservedChanges.withLock { $0 += 1 }
        }

        // Background prewarm of s2 must NOT invalidate observers of s1.
        await vm.loadEpisodes(for: "s2")
        XCTAssertEqual(s1ObservedChanges.withLock { $0 }, 0, "Prewarming s2 must not invalidate active season s1 observation")
        XCTAssertEqual(vm.seasonState(for: "s2").episodes?.map(\.id), ["e2"])

        // Loading s1 itself MUST notify its own observer.
        await vm.loadEpisodes(for: "s1")
        XCTAssertEqual(s1ObservedChanges.withLock { $0 }, 1, "Loading s1 must notify s1's isolated observer")
        XCTAssertEqual(s1State.episodes?.map(\.id), ["e1"])
    }

    func testSeriesExtrasAreDeferredUntilActiveSeasonSettles() async {
        let show = makeSeries("show")
        let s1 = makeSeason("s1", number: 1)
        let s2 = makeSeason("s2", number: 2)
        let provider = FakeMediaProvider(allItems: [show, s1, s2])
        provider.childrenByParent = [
            "show": [s1, s2],
            "s1": [makeEpisode("e1", number: 1, seasonID: "s1")],
            "s2": [makeEpisode("e2", number: 1, seasonID: "s2")]
        ]
        provider.extrasByItem = [
            "show": [
                MediaExtra(item: MediaItem(id: "extra-1", title: "Behind the Scenes", kind: .video), kind: .behindTheScenes)
            ]
        ]

        let vm = ItemDetailViewModel(
            provider: provider,
            itemID: "show",
            onlineTrailerResolver: { _ in [] },
            playableVideoIDResolver: { _ in nil },
            trailerCache: TrailerResolutionCache()
        )
        await vm.load()

        XCTAssertTrue(vm.extrasDeferred)
        XCTAssertEqual(vm.extrasState, .idle, "Deferred extras must stay .idle (no premature spinner)")
        XCTAssertTrue(provider.extrasCallCount.isEmpty, "Extras requests must not fire before active season settles")

        vm.setActiveSeason("s1")
        // Prewarming non-active season s2 must not release deferred extras early.
        await vm.loadEpisodes(for: "s2")
        XCTAssertTrue(vm.extrasDeferred)
        XCTAssertTrue(provider.extrasCallCount.isEmpty)

        // Settling active season s1 releases deferred extras.
        await vm.loadEpisodes(for: "s1")
        await vm.waitForDeferredExtras()
        XCTAssertFalse(vm.extrasDeferred)
        XCTAssertEqual(vm.extrasState.value?.map(\.item.id), ["extra-1"])
    }
}
