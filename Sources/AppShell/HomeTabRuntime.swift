#if canImport(SwiftUI)
import AppRuntime
import CoreUI
import CoreModels
import FeatureHomeCore
import FeatureTonightCore
import Foundation
import MetadataKit
import TopShelfKit
import TraktService

/// The Home tab's session-scoped handles: things owned **above** the tab so
/// that SwiftUI churn inside the tab tree cannot destroy them.
///
/// Both members are here for the same reason. A `TabView` re-hosts its tabs
/// when its content changes, which discards each tab's `@State` — measured on
/// device as happening on the second body pass of every launch, triggered by
/// whatever unrelated observable changed first (music availability one launch,
/// theme-music settings the next). Anything the Home tab must keep across that
/// — its view model, with a four-account load already seconds in — has to be
/// owned by a stabler view and handed down.
///
/// Grouping them also keeps `HomeTab`'s already-wide initializer from growing;
/// past a certain arity the Swift type-checker gives up on the `TabView` body
/// entirely.
struct HomeTabRuntime {
    /// Holds the Home view model across tab re-hosting, rebuilt only when
    /// ``scopeKey`` changes.
    let homeViewModel: LazyViewState<HomeViewModel>
    /// Identity of the account/profile scope the view model belongs to.
    let scopeKey: String
    /// Home's Continue Watching row as shown, for the player (#388).
    @MainActor var continueWatchingRow: [MediaItem] {
        homeViewModel.existingValue(forKey: scopeKey)?.state.value?.continueWatching ?? []
    }

    @MainActor var continueWatchingForDetail: [MediaItem] {
        homeViewModel.existingValue(forKey: scopeKey)?.continueWatchingForDetail ?? []
    }
    /// A Top Shelf deep link awaiting routing. Carried by reference so no view
    /// in the tab tree becomes a subscriber of it.
    let pendingPlay: PendingPlayRequest
    /// The capture rig's screen requests, carried by reference for the same
    /// reason as ``pendingPlay``. Never populated outside DEBUG.
    let screenshotDirector: ScreenshotDirector
    /// "Tonight" state owned above the tab tree, rebuilt per profile scope.
    let tonight: TonightRuntime
    /// Defers non-critical startup work until Home's initial live rows settle.
    var startupWorkGate: StartupBackgroundWorkGate = .immediatelyReleased

    /// Shared `HomeViewModel` builder used by both `RootView` (overlapping
    /// initial Home aggregation with the startup logo animation) and `HomeTab`
    /// so both resolve the exact same instance from `homeViewModel` for a scope.
    @MainActor
    static func resolveHomeViewModel(
        box: LazyViewState<HomeViewModel>,
        scopeKey: String,
        accounts: [ResolvedAccount],
        profileNamespace: String?,
        homeVisibility: HomeLibraryVisibilityModel,
        homeLayoutStore: HomeLayoutStoring,
        homeContentStore: HomeContentStoring,
        identitySources: @escaping @Sendable (MediaItem) -> [MediaSourceRef],
        pendingWatchMutations: @escaping @Sendable () async -> [WatchMutation],
        appliedWatchRecency: @escaping @Sendable () async -> [String: AppliedResumeRecord],
        mediaItemActionHandler: (any MediaItemActionHandling)?,
        startupWorkGate: StartupBackgroundWorkGate,
        canPublishTopShelf: @escaping @MainActor () -> Bool = { true },
        locale: @escaping @MainActor () -> Locale
    ) -> HomeViewModel {
        box.value(forKey: scopeKey) {
            HomeViewModel(
                accounts: accounts,
                profileNamespace: profileNamespace,
                layoutStore: homeLayoutStore,
                contentStore: homeContentStore,
                identitySources: identitySources,
                currentVisibility: { homeVisibility.visibility },
                prepareVisibility: {
                    await homeVisibility.prepareServerDefaults(
                        accounts: accounts,
                        refreshCachedInBackground: true,
                        onBackgroundUpdate: { [weak box] in
                            guard let existing = box?.existingValue(forKey: scopeKey) else { return }
                            Task { await existing.load(showLoadingState: false) }
                        }
                    )
                },
                sectionDiagnostics: homeVisibility.sectionDiagnostics,
                pendingWatchMutations: pendingWatchMutations,
                recentlyAppliedRecency: appliedWatchRecency,
                mediaItemActionHandler: mediaItemActionHandler,
                contentPublisher: { continueWatching, latest in
                    await startupWorkGate.waitUntilReleased()
                    guard !Task.isCancelled, await MainActor.run(body: { canPublishTopShelf() }) else { return }
                    let resolvedLocale = await MainActor.run { locale() }
                    let policy = ArtworkPresentationPolicy(
                        area: .topShelf,
                        settings: ArtworkSettingsStore(namespace: profileNamespace).load(),
                        providers: MetadataProviderSettingsStore().load()
                    )
                    guard !Task.isCancelled, await MainActor.run(body: { canPublishTopShelf() }) else { return }
                    await TopShelfPublisher.publish(
                        continueWatching: continueWatching,
                        latest: latest,
                        locale: resolvedLocale,
                        spoilerSettings: SpoilerSettingsStore(namespace: profileNamespace).load(),
                        showsContentRatings: ContentRatingSettingsStore(namespace: profileNamespace).load(),
                        resolveMetadata: { item in
                            guard let accountID = item.sourceAccountID else { return item }
                            return try await TopShelfItemResolver.resolve(
                                .init(id: item.id, accountID: accountID), accounts: accounts
                            )
                        },
                        resolveArtwork: { item in
                            let source = MediaArtworkSource(
                                item: item, placement: item.kind == .episode ? .seriesPoster : .poster,
                                policy: policy
                            )
                            guard let artwork = await source.resolve(variant: .posterCard, maxAspectRatio: 1)
                            else { return nil }
                            return await TopShelfArtworkEncoder.shared.data(for: artwork.image, format: .png)
                        },
                        resolveBackdrop: { item in
                            let subject = item.kind == .episode ? ArtworkRouter.seriesArtworkItem(for: item) : item
                            let source = MediaArtworkSource(
                                item: subject, placements: [.detailBackdrop, .poster], policy: policy
                            )
                            guard let artwork = await source.resolve(variant: .heroBackdrop) else { return nil }
                            return await TopShelfArtworkEncoder.shared.data(for: artwork.image, format: .jpeg)
                        }
                    )
                },
                onInitialLiveLoadSettled: { startupWorkGate.release() }
            )
        }
    }

    /// Overlaps Home's initial `HomeViewModel` creation and aggregation with the
    /// startup logo animation once `AppState.bootstrap()` has authorized the
    /// active profile. Preserves all profile, lock, and onboarding gates by
    /// doing nothing unless `appState.isActiveProfileAuthorized` is true.
    @MainActor
    @discardableResult
    static func preloadHomeIfAuthorized(
        appState: AppState,
        homeViewModelBox: LazyViewState<HomeViewModel>
    ) -> Task<Void, Never>? {
        guard appState.isActiveProfileAuthorized else { return nil }
        let accounts = appState.accountsProviders.homeAccounts
        let namespace = appState.profilesModel.activeNamespace
        let scopeKey = HomeRuntimeScope.homeScopeKey(
            profileID: appState.profilesModel.activeProfileID,
            accounts: accounts.map(\.account),
            plexIdentityGeneration: appState.plexHomeUsers.plexIdentityGeneration
        )
        let visibilityModel = appState.profileSettings.homeLibraryVisibilityModel
        let languageModel = appState.profileSettings.appLanguageModel
        let viewModel = resolveHomeViewModel(
            box: homeViewModelBox,
            scopeKey: scopeKey,
            accounts: accounts,
            profileNamespace: namespace,
            homeVisibility: visibilityModel,
            homeLayoutStore: HomeLayoutStore(namespace: namespace),
            homeContentStore: HomeContentStore(namespace: namespace),
            identitySources: appState.identityIndex.identitySourcesProvider,
            pendingWatchMutations: { [weak appState] in
                await appState?.pendingWatchMutations() ?? []
            },
            appliedWatchRecency: { [weak appState] in
                await appState?.appliedWatchRecency() ?? [:]
            },
            mediaItemActionHandler: appState.mediaItemActionHandler,
            startupWorkGate: appState.startupBackgroundWorkGate,
            canPublishTopShelf: { [weak appState] in
                guard let appState, appState.isActiveProfileAuthorized else { return false }
                let currentScopeKey = HomeRuntimeScope.homeScopeKey(
                    profileID: appState.profilesModel.activeProfileID,
                    accounts: appState.accountsProviders.homeAccounts.map(\.account),
                    plexIdentityGeneration: appState.plexHomeUsers.plexIdentityGeneration
                )
                return currentScopeKey == scopeKey
            },
            locale: { languageModel.locale ?? .autoupdatingCurrent }
        )
        let initialVisibility = visibilityModel.visibility
        return Task { await viewModel.loadIfNeeded(for: initialVisibility) }
    }
}

/// What the "Tonight" destination needs from the app, resolved per profile.
struct TonightRuntime {
    /// Holds the screen model across tab re-hosting, rebuilt only when the
    /// home scope (profile, accounts, watching-as identity) changes.
    let model: LazyViewState<TonightModel>
    /// The active profile's Trakt connection, captured when the model is built.
    let makeTrakt: @MainActor () -> TraktTasteService?
    /// Kids Profiles never see films from outside their servers, matching
    /// External Home Discovery being off for them.
    let isKidsProfile: Bool
    /// Persistent account and Plex-user identity for the library cache.
    let cacheScopeKey: String
    /// The live home scope, to drop writes that resolve after a profile switch.
    let currentScopeKey: @MainActor () -> String
}
#endif
