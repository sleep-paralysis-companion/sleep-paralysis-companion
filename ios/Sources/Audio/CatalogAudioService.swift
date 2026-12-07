import Foundation

actor CatalogAudioService {
    private let remote: any CatalogAudioRemoteProviding
    private let catalogIndex: any CatalogAudioMetadataIndexing
    private let cache: CatalogAudioCacheCoordinator

    init(
        remote: any CatalogAudioRemoteProviding,
        catalogIndex: any CatalogAudioMetadataIndexing,
        cache: CatalogAudioCacheCoordinator
    ) {
        self.remote = remote
        self.catalogIndex = catalogIndex
        self.cache = cache
    }

    func loadCatalog() async throws -> CatalogAudioManifest {
        let manifest = try await remote.loadManifest()
        try CatalogAudioManifestValidator.validate(manifest)
        for asset in manifest.assets {
            try await catalogIndex.save(asset: asset)
        }
        return manifest
    }

    func state(
        for asset: CatalogAudioAsset,
        networkAvailable: Bool
    ) async throws -> AudioCacheMetadata {
        await ensureBundledCatalogEntryIfNeeded(asset)
        return try await cache.state(for: asset, networkAvailable: networkAvailable)
    }

    func previewURL(for asset: CatalogAudioAsset) async throws -> URL {
        await ensureBundledCatalogEntryIfNeeded(asset)
        return try await cache.beginPreview(for: asset)
    }

    func playbackURL(for asset: CatalogAudioAsset, networkAvailable: Bool) async throws -> URL {
        try await resolvePlaybackURL(for: asset, networkAvailable: networkAvailable, fullTrack: false)
    }

    func fullPlaybackURL(for asset: CatalogAudioAsset, networkAvailable: Bool) async throws -> URL {
        try await resolvePlaybackURL(for: asset, networkAvailable: networkAvailable, fullTrack: true)
    }

    private func resolvePlaybackURL(
        for asset: CatalogAudioAsset,
        networkAvailable: Bool,
        fullTrack: Bool
    ) async throws -> URL {
        await ensureBundledCatalogEntryIfNeeded(asset)
        if let localURL = try await cache.localPlaybackURL(for: asset) {
            return localURL
        }
        guard networkAvailable else {
            throw CatalogAudioBoundaryError.offline
        }
        if fullTrack {
            return try await cache.beginFullStream(for: asset)
        }
        return try await cache.beginPreview(for: asset)
    }

    private func ensureBundledCatalogEntryIfNeeded(_ asset: CatalogAudioAsset) async {
        guard asset.delivery == .bundled else { return }
        try? await catalogIndex.save(asset: asset)
    }

    func download(
        _ asset: CatalogAudioAsset,
        progress: @escaping @Sendable (CatalogAudioDownloadProgress) async -> Void = { _ in }
    ) async throws -> URL {
        try await cache.download(asset, progress: progress)
    }

    func deleteCachedAudio(_ asset: CatalogAudioAsset) async throws {
        try await cache.deleteCachedAudio(asset)
    }

    func preflightAlarm(_ asset: CatalogAudioAsset) async throws -> URL {
        try await cache.preflightAlarm(asset)
    }

    func invalidateCorruptLocalCache(for asset: CatalogAudioAsset) async {
        await cache.invalidateCorruptLocalCache(for: asset)
    }
}
