import CryptoKit
import Foundation
@testable import SleepParalysisCompanion
import Synchronization
import XCTest

// swiftlint:disable file_length

final class CatalogAudioBoundaryTests: XCTestCase {
    func testManifestValidationRejectsDuplicateIDsAndWrongLongSessionDelivery() {
        let first = makeAsset(id: "quick-unwind")
        let duplicate = makeAsset(id: "quick-unwind")
        XCTAssertThrowsError(
            try CatalogAudioManifestValidator.validate(
                CatalogAudioManifest(manifestVersion: 1, minimumAppVersion: nil, assets: [first, duplicate])
            )
        ) { error in
            XCTAssertEqual(error as? CatalogAudioBoundaryError, .invalidManifest("duplicate_asset_id"))
        }

        var wrong = makeAsset(id: "wrong-codec")
        wrong = CatalogAudioAsset(
            id: wrong.id,
            contentVersion: wrong.contentVersion,
            manifestVersion: wrong.manifestVersion,
            category: wrong.category,
            title: wrong.title,
            shortDescription: wrong.shortDescription,
            localeIdentifier: wrong.localeIdentifier,
            delivery: wrong.delivery,
            status: wrong.status,
            durationMilliseconds: wrong.durationMilliseconds,
            byteCount: wrong.byteCount,
            mimeType: "audio/mpeg",
            codec: "mp3",
            sampleRateHz: wrong.sampleRateHz,
            channels: wrong.channels,
            sha256: wrong.sha256,
            previewPathID: wrong.previewPathID,
            downloadPathID: wrong.downloadPathID,
            offlineCacheAllowed: wrong.offlineCacheAllowed,
            bundledResourceName: wrong.bundledResourceName,
            minimumAppVersion: wrong.minimumAppVersion,
            minimumCatalogSchema: wrong.minimumCatalogSchema,
            provenanceReference: wrong.provenanceReference,
            rightsReference: wrong.rightsReference,
            approvalReference: wrong.approvalReference
        )
        XCTAssertThrowsError(try CatalogAudioManifestValidator.validate(wrong)) { error in
            XCTAssertEqual(error as? CatalogAudioBoundaryError, .invalidManifest("catalog_codec"))
        }
    }

    func testCacheStateMachineCoversRemoteDownloadOfflineAndPlaybackLifecycle() throws {
        var state = AudioCacheState.notAvailable
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .catalogAvailable)
        XCTAssertEqual(state, .availableRemotely)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .downloadQueued)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .downloadStarted)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .downloadSucceeded)
        XCTAssertEqual(state, .availableOffline)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .playStarted)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .interrupted)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .resumed)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .paused)
        state = try CatalogAudioCacheStateMachine.transition(from: state, on: .playbackStopped)
        XCTAssertEqual(state, .availableOffline)
    }

    func testChecksumFailureQuarantinesPartialBytesAndIndexesDownloadFailure() async throws {
        let asset = makeAsset(id: "checksum-failure")
        let context = makeContext(downloadData: Data("wrong".utf8))
        do {
            _ = try await context.cache.download(asset)
            XCTFail("A checksum mismatch must not become playable")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .checksumMismatch)
        }
        let metadata = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(metadata?.state, .downloadFailed)
        XCTAssertEqual(metadata?.failureReason, "checksum_failure")
        let localURL = try await context.files.localURL(for: asset)
        XCTAssertNil(localURL)
        let temporaryFileCount = await context.files.temporaryFileCount()
        XCTAssertEqual(temporaryFileCount, 0)
    }

    func testInterruptedDownloadLeavesNoPartialFile() async throws {
        let asset = makeAsset(id: "interrupted")
        let context = makeContext(transferError: .interrupted)
        do {
            _ = try await context.cache.download(asset)
            XCTFail("The interrupted transfer should fail")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .interrupted)
        }
        let metadata = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(metadata?.state, .downloadFailed)
        XCTAssertEqual(metadata?.failureReason, "interrupted")
        let temporaryFileCount = await context.files.temporaryFileCount()
        XCTAssertEqual(temporaryFileCount, 0)
        let localURL = try await context.files.localURL(for: asset)
        XCTAssertNil(localURL)
    }

    func testDuplicateDownloadsDoNotStartASecondTransfer() async throws {
        let asset = makeAsset(id: "duplicate")
        let context = makeContext(transferDelayNanoseconds: 100_000_000)
        let first = Task { try await context.cache.download(asset) }
        try await Task.sleep(for: .milliseconds(10))
        do {
            _ = try await context.cache.download(asset)
            XCTFail("A duplicate request must not start another transfer")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .duplicateDownload)
        }
        _ = try await first.value
        let downloadCount = await context.transfer.downloadCount()
        XCTAssertEqual(downloadCount, 1)
    }

    func testDeletionRemovesBytesAndReturnsToNotAvailable() async throws {
        let asset = makeAsset(id: "delete")
        let context = makeContext()
        _ = try await context.cache.download(asset)
        let downloadedURL = try await context.files.localURL(for: asset)
        XCTAssertNotNil(downloadedURL)
        try await context.cache.deleteCachedAudio(asset)
        let deletedURL = try await context.files.localURL(for: asset)
        XCTAssertNil(deletedURL)
        let deletedMetadata = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(deletedMetadata?.state, .notAvailable)
    }

    func testOfflineStateDoesNotAttemptRemoteDownload() async throws {
        let asset = makeAsset(id: "offline")
        let context = makeContext()
        let unavailable = try await context.cache.state(for: asset, networkAvailable: false)
        XCTAssertEqual(unavailable.state, .notAvailable)
        let initialAuthorizationCount = await context.remote.authorizationCount()
        XCTAssertEqual(initialAuthorizationCount, 0)

        _ = try await context.cache.download(asset)
        let cached = try await context.cache.state(for: asset, networkAvailable: false)
        XCTAssertEqual(cached.state, .availableOffline)
        let cachedAuthorizationCount = await context.remote.authorizationCount()
        XCTAssertEqual(cachedAuthorizationCount, 1)
    }

    func testAlarmPreflightRequiresVerifiedLocalSystemSound() async throws {
        let base = makeAsset(id: "alarm")
        let asset = CatalogAudioAsset(
            id: base.id,
            contentVersion: base.contentVersion,
            manifestVersion: base.manifestVersion,
            category: .morningAlarm,
            title: "Morning alarm",
            shortDescription: base.shortDescription,
            localeIdentifier: base.localeIdentifier,
            delivery: base.delivery,
            status: base.status,
            durationMilliseconds: base.durationMilliseconds,
            byteCount: base.byteCount,
            mimeType: base.mimeType,
            codec: base.codec,
            sampleRateHz: base.sampleRateHz,
            channels: base.channels,
            sha256: base.sha256,
            previewPathID: base.previewPathID,
            downloadPathID: base.downloadPathID,
            offlineCacheAllowed: base.offlineCacheAllowed,
            bundledResourceName: base.bundledResourceName,
            minimumAppVersion: base.minimumAppVersion,
            minimumCatalogSchema: base.minimumCatalogSchema,
            provenanceReference: base.provenanceReference,
            rightsReference: base.rightsReference,
            approvalReference: base.approvalReference
        )
        let context = makeContext()
        do {
            _ = try await context.cache.preflightAlarm(asset)
            XCTFail("An uncached morning alarm must not be schedulable")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .alarmAssetNotLocal)
        }
        _ = try await context.cache.download(asset)
        do {
            _ = try await context.cache.preflightAlarm(asset)
            XCTFail("A downloaded non-CAF asset must not be schedulable")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .alarmAssetNotLocal)
        }
    }

    func testStorageFullFailsBeforeTransferAndKeepsNoPlayableBytes() async throws {
        let asset = makeAsset(id: "storage-full")
        let context = makeContext(
            capacityError: .storageFull(requiredBytes: 10, availableBytes: 1)
        )
        do {
            _ = try await context.cache.download(asset)
            XCTFail("Storage pressure must block the transfer")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .storageFull(requiredBytes: 10, availableBytes: 1))
        }
        let metadata = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(metadata?.state, .downloadFailed)
        XCTAssertEqual(metadata?.failureReason, "storage_full")
        let downloadCount = await context.transfer.downloadCount()
        XCTAssertEqual(downloadCount, 0)
    }

    func testManifestJSONDecodingWithConvertFromSnakeCasePopulatesPathIDsAndValidates() throws {
        let json = """
        {
            "manifest_version": 1,
            "minimum_app_version": "1.0.0",
            "assets": [
                {
                    "id": "quick-unwind",
                    "content_version": 1,
                    "manifest_version": 1,
                    "category": "quick_unwind",
                    "title": "Quick Unwind",
                    "short_description": "A short guided reset for settling the body and attention.",
                    "locale_identifier": "en",
                    "delivery": "bundled",
                    "status": "approved",
                    "duration_milliseconds": 393160,
                    "byte_count": 9655675,
                    "mime_type": "audio/mp4",
                    "codec": "aac-lc",
                    "sample_rate_hz": 44100,
                    "channels": 2,
                    "sha256": "3c2e9fcad44eae60fad8aed98c36352db42a0be828b8ad8f807952e2044f27fd",
                    "preview_path_id": null,
                    "download_path_id": null,
                    "offline_cache_allowed": false,
                    "bundled_resource_name": "spc_catalog_quick-unwind_v1.m4a",
                    "minimum_app_version": "1.0.0",
                    "minimum_catalog_schema": 1,
                    "provenance_reference": "audio-owner-supplied-2026-08-17",
                    "rights_reference": "owner-authorized-app-store-worldwide-offline-transcode-2026-08-17",
                    "approval_reference": "audio-product-approval-2026-08-17"
                },
                {
                    "id": "morning-stillness",
                    "content_version": 1,
                    "manifest_version": 1,
                    "category": "morning_alarm",
                    "title": "Morning Stillness",
                    "short_description": "A downloadable gentle wake-up choice.",
                    "locale_identifier": "en",
                    "delivery": "downloadable",
                    "status": "approved",
                    "duration_milliseconds": 30041,
                    "byte_count": 2884215,
                    "mime_type": "audio/x-caf",
                    "codec": "pcm_s16le",
                    "sample_rate_hz": 48000,
                    "channels": 1,
                    "sha256": "33b713bbcd5d51e9304f6a2e88df33ebc2e311d7cb13c6deb565fd4590661c5a",
                    "preview_path_id": "previews/morning-stillness/v1/preview.m4a",
                    "download_path_id": "system-sounds/morning-stillness/v1/full.caf",
                    "offline_cache_allowed": true,
                    "bundled_resource_name": null,
                    "minimum_app_version": "1.0.0",
                    "minimum_catalog_schema": 1,
                    "provenance_reference": "audio-owner-supplied-2026-08-17",
                    "rights_reference": "owner-authorized-app-store-worldwide-offline-transcode-2026-08-17",
                    "approval_reference": "audio-product-approval-2026-08-17"
                }
            ]
        }
        """

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(CatalogAudioManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.manifestVersion, 1)
        XCTAssertEqual(manifest.assets.count, 2)

        let quickUnwind = manifest.assets[0]
        XCTAssertEqual(quickUnwind.id, "quick-unwind")
        XCTAssertEqual(quickUnwind.delivery, .bundled)
        XCTAssertEqual(quickUnwind.bundledResourceName, "spc_catalog_quick-unwind_v1.m4a")

        let morningStillness = manifest.assets[1]
        XCTAssertEqual(morningStillness.id, "morning-stillness")
        XCTAssertEqual(morningStillness.delivery, .downloadable)
        XCTAssertEqual(morningStillness.previewPathID, "previews/morning-stillness/v1/preview.m4a")
        XCTAssertEqual(morningStillness.downloadPathID, "system-sounds/morning-stillness/v1/full.caf")

        XCTAssertNoThrow(try CatalogAudioManifestValidator.validate(manifest))
    }

    func testBundledCatalogManifestIsValidAndIncludesUnwindAudio() throws {
        let manifest = CatalogAudioManifest.bundled
        XCTAssertEqual(manifest.manifestVersion, 1)
        XCTAssertEqual(manifest.assets.count, 5)
        XCTAssertTrue(manifest.assets.contains { $0.id == "quick-unwind" && $0.category == .quickUnwind })
        XCTAssertTrue(manifest.assets.contains { $0.id == "second-sleep" && $0.category == .secondSleep })
        XCTAssertTrue(manifest.assets.contains { $0.id == "slow-unwind" && $0.category == .slowUnwind })
        XCTAssertNoThrow(try CatalogAudioManifestValidator.validate(manifest))
    }

    func testUnavailableCatalogAudioServiceReturnsBundledManifest() async throws {
        let service = UnavailableCatalogAudioService()
        let manifest = try await service.loadCatalog()
        XCTAssertEqual(manifest, CatalogAudioManifest.bundled)
        if let quickUnwind = manifest.assets.first(where: { $0.id == "quick-unwind" }) {
            let metadata = try await service.state(for: quickUnwind, networkAvailable: false)
            XCTAssertEqual(metadata.state, .availableOffline)
        }
    }

    @MainActor
    func testCatalogAudioPlayerPropertiesAndSeek() {
        let player = CatalogAudioPlayer()
        XCTAssertEqual(player.currentTime, 0)
        XCTAssertEqual(player.duration, 0)
        XCTAssertEqual(player.state, .idle)
        player.seek(to: 10)
        player.skip(by: 15)
        XCTAssertEqual(player.currentTime, 0)
    }

    @MainActor
    func testCatalogAudioPlayerPlaybackStateDidChangeCallback() {
        let player = CatalogAudioPlayer()
        var observedStates: [CatalogAudioPlaybackState] = []
        player.playbackStateDidChange = { state in
            observedStates.append(state)
        }

        player.pause()
        XCTAssertTrue(observedStates.isEmpty)

        player.stop()
        XCTAssertTrue(observedStates.isEmpty)
    }

    @MainActor
    func testCatalogAudioLibraryFiltersOutNotificationCategory() {
        let model = CatalogAudioLibraryModel()
        XCTAssertFalse(model.categories.contains(.notification))
        XCTAssertFalse(model.displayedAssets.contains { $0.category == .notification })
        XCTAssertTrue(model.assets(for: .notification).isEmpty)
    }

    func testBedtimeNotificationSoundResolvesWithSPCNotificationCAF() {
        XCTAssertEqual(SystemAudioAssets.defaultNotificationFileName, "SPCNotification.caf")
        let sound = SystemAudioAssets.notificationSound()
        XCTAssertNotNil(sound)
    }

    func testBundledSecondSleepPlaybackURLSucceedsWithEmptySQLiteCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("spc-catalog-fk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let database = try LocalDatabase(path: directory.appendingPathComponent("local.sqlite").path)
        let cache = CatalogAudioCacheCoordinator(
            remote: TestAudioRemote(),
            index: LocalDatabaseCatalogAudioCacheIndex(database: database),
            files: TestAudioFiles(),
            transfer: TestAudioTransfer(files: TestAudioFiles(), data: Data(), error: nil, delayNanoseconds: 0),
            capacity: TestAudioCapacity()
        )
        let service = CatalogAudioService(
            remote: TestAudioRemote(),
            catalogIndex: LocalDatabaseCatalogAudioMetadataIndex(database: database),
            cache: cache
        )

        let secondSleep = try XCTUnwrap(
            CatalogAudioManifest.bundled.assets.first(where: { $0.id == "second-sleep" })
        )
        let url = try await service.playbackURL(for: secondSleep, networkAvailable: true)
        XCTAssertEqual(url.lastPathComponent, "spc_catalog_second-sleep_v1.m4a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let state = try await service.state(for: secondSleep, networkAvailable: true)
        XCTAssertEqual(state.state, .availableOffline)
    }

    func testURLSessionTransferDownloadsBytesAndReportsProgress() async throws {
        let payload = Data(repeating: 0x4A, count: 16384)
        let targetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/audio/track.m4a"))
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spc-transfer-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        StubCatalogURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url ?? targetURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(payload.count)"]
            )
            return .success(
                response: response,
                chunks: [
                    Data(payload.prefix(8192)),
                    Data(payload.suffix(8192)),
                ],
                delayPerChunk: nil
            )
        }
        defer { StubCatalogURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCatalogURLProtocol.self]
        let transfer = URLSessionCatalogAudioTransfer(
            session: URLSession(configuration: config),
            allowedHosts: ["cdn.example.com"]
        )

        let recordedProgress = Mutex<[CatalogAudioDownloadProgress]>([])
        let result = try await transfer.download(
            from: targetURL,
            to: tempURL,
            assetID: "slow-unwind",
            expectedByteCount: Int64(payload.count)
        ) { value in
            recordedProgress.withLock { $0.append(value) }
        }

        XCTAssertEqual(result.temporaryURL, tempURL)
        XCTAssertEqual(result.byteCount, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: tempURL), payload)
        let events = recordedProgress.withLock { $0 }
        XCTAssertEqual(events.last?.bytesReceived, Int64(payload.count))
        XCTAssertEqual(events.last?.fractionCompleted, 1.0)
    }

    func testURLSessionTransferRejectsNon2xxAndDisallowedHost() async throws {
        let targetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/audio/track.m4a"))
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spc-transfer-err-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCatalogURLProtocol.self]
        let transfer = URLSessionCatalogAudioTransfer(
            session: URLSession(configuration: config),
            allowedHosts: ["cdn.example.com"]
        )

        StubCatalogURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url ?? targetURL,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )
            return .success(response: response, chunks: [Data("forbidden".utf8)], delayPerChunk: nil)
        }
        defer { StubCatalogURLProtocol.reset() }

        do {
            _ = try await transfer.download(
                from: targetURL,
                to: tempURL,
                assetID: "slow-unwind",
                expectedByteCount: 9,
                progress: { _ in }
            )
            XCTFail("Expected HTTP 403 error")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .httpStatus(403))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path))

        let badResponseURL = try XCTUnwrap(URL(string: "https://evil.example.org/track.m4a"))
        StubCatalogURLProtocol.setHandler { _ in
            let response = HTTPURLResponse(
                url: badResponseURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )
            return .success(response: response, chunks: [Data("audio".utf8)], delayPerChunk: nil)
        }

        do {
            _ = try await transfer.download(
                from: targetURL,
                to: tempURL,
                assetID: "slow-unwind",
                expectedByteCount: 5,
                progress: { _ in }
            )
            XCTFail("Expected disallowed response host rejection")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .invalidResponse)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path))
    }

    func testURLSessionTransferCancellationThrowsInterruptedAndCleansTemporaryFile() async throws {
        let targetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/audio/slow.m4a"))
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spc-transfer-cancel-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        StubCatalogURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url ?? targetURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "2048"]
            )
            return .success(
                response: response,
                chunks: [Data(repeating: 0x11, count: 512), Data(repeating: 0x22, count: 1536)],
                delayPerChunk: 0.25
            )
        }
        defer { StubCatalogURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCatalogURLProtocol.self]
        let transfer = URLSessionCatalogAudioTransfer(
            session: URLSession(configuration: config),
            allowedHosts: ["cdn.example.com"]
        )

        let task = Task {
            try await transfer.download(
                from: targetURL,
                to: tempURL,
                assetID: "slow-unwind",
                expectedByteCount: 2048,
                progress: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected .interrupted error upon cancellation")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .interrupted)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path))
    }

    func testLocalPlaybackURLSkipsRedundantSHA256WhenAlreadyVerified() async throws {
        let payload = Data("verified-audio-content".utf8)
        let asset = makeAsset(id: "verified-skip-sha", data: payload)
        let context = makeContext(downloadData: payload)

        _ = try await context.cache.download(asset)
        let countAfterDownload = await context.files.sha256CallCount()
        XCTAssertEqual(countAfterDownload, 1)

        let firstPlaybackURL = try await context.cache.localPlaybackURL(for: asset)
        XCTAssertNotNil(firstPlaybackURL)
        let secondPlaybackURL = try await context.cache.localPlaybackURL(for: asset)
        XCTAssertNotNil(secondPlaybackURL)

        let countAfterPlayback = await context.files.sha256CallCount()
        XCTAssertEqual(
            countAfterPlayback,
            1,
            "localPlaybackURL must skip full-file SHA-256 when verifiedAt is already recorded"
        )

        // When verifiedAt is cleared, localPlaybackURL must re-verify once and record verifiedAt
        if let existing = try await context.index.metadata(assetID: asset.id) {
            let unverified = AudioCacheMetadata(
                assetID: existing.assetID,
                catalogVersion: existing.catalogVersion,
                state: .availableOffline,
                relativeFileName: existing.relativeFileName,
                verifiedAt: nil,
                byteCount: existing.byteCount,
                progress: existing.progress,
                failureReason: nil,
                lastAccessedAt: existing.lastAccessedAt
            )
            try await context.index.save(unverified)
        }
        let reverifiedURL = try await context.cache.localPlaybackURL(for: asset)
        XCTAssertNotNil(reverifiedURL)
        let countAfterUnverifiedPlayback = await context.files.sha256CallCount()
        XCTAssertEqual(countAfterUnverifiedPlayback, 2)
    }

    func testInvalidateCorruptLocalCacheRemovesCorruptFileAndMarksDownloadFailed() async throws {
        let payload = Data("valid-audio-content".utf8)
        let asset = makeAsset(id: "corrupt-cache", data: payload)
        let context = makeContext(downloadData: payload)

        _ = try await context.cache.download(asset)
        let localURLBefore = try await context.files.localURL(for: asset)
        XCTAssertNotNil(localURLBefore)

        // Corrupt the cached file on disk
        await context.files.corruptLocalFile(for: asset, data: Data("corrupted-bytes-xxx".utf8))
        await context.cache.invalidateCorruptLocalCache(for: asset)

        let localURLAfter = try await context.files.localURL(for: asset)
        XCTAssertNil(localURLAfter)
        let metadata = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(metadata?.state, .downloadFailed)
        XCTAssertEqual(metadata?.failureReason, "checksum_failure")
    }

    func testFullPlaybackURLRequestsFullDownloadWhilePlaybackURLRequestsPreview() async throws {
        let asset = makeAsset(id: "slow-unwind")
        let context = makeContext()
        let service = CatalogAudioService(
            remote: context.remote,
            catalogIndex: TestMetadataIndex(),
            cache: context.cache
        )

        let preview = try await service.playbackURL(for: asset, networkAvailable: true)
        XCTAssertEqual(preview.absoluteString, "https://audio.example.test/preview/slow-unwind")

        let full = try await service.fullPlaybackURL(for: asset, networkAvailable: true)
        XCTAssertEqual(
            full.absoluteString,
            "https://audio.example.test/\(CatalogAudioURLPurpose.fullDownload.rawValue)/slow-unwind"
        )

        do {
            _ = try await service.fullPlaybackURL(for: asset, networkAvailable: false)
            XCTFail("Expected offline error when not cached and network unavailable")
        } catch let error as CatalogAudioBoundaryError {
            XCTAssertEqual(error, .offline)
        }
    }

    func testBeginStreamDoesNotClobberInFlightDownloadState() async throws {
        let data = Data("slow-unwind-audio".utf8)
        let asset = makeAsset(id: "slow-unwind", data: data)
        let context = makeContext(downloadData: data, transferDelayNanoseconds: 250_000_000)

        let downloadTask = Task {
            try await context.cache.download(asset)
        }

        // Wait until the download enters .downloading state.
        for _ in 0 ..< 50 {
            if let meta = try await context.index.metadata(assetID: asset.id),
               meta.state == .downloading
            {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let currentBefore = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(currentBefore?.state, .downloading)

        _ = try await context.cache.beginFullStream(for: asset)
        let afterFullStream = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(afterFullStream?.state, .downloading)

        _ = try await context.cache.beginPreview(for: asset)
        let afterPreview = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(afterPreview?.state, .downloading)

        _ = try await downloadTask.value
        let completed = try await context.index.metadata(assetID: asset.id)
        XCTAssertEqual(completed?.state, .availableOffline)
    }

    @MainActor
    func testCatalogAudioPlayerUpgradeToLocalFilePreservesStateAndIgnoresMismatches() throws {
        let localURL = try XCTUnwrap(
            SystemAudioAssets.bundledURL(for: "spc_catalog_second-sleep_v1.m4a")
        )
        let remoteURL = try XCTUnwrap(URL(string: "https://audio.example.test/full/slow-unwind.m4a"))
        let player = CatalogAudioPlayer()
        defer { player.stop() }

        player.play(url: remoteURL, assetID: "slow-unwind", streaming: true)
        XCTAssertTrue(player.isStreamingCurrentItem)
        XCTAssertEqual(player.currentAssetID, "slow-unwind")
        XCTAssertEqual(player.state, .streaming("slow-unwind"))

        // Mismatched assetID must be ignored.
        player.upgradeToLocalFile(url: localURL, assetID: "other-track")
        XCTAssertTrue(player.isStreamingCurrentItem)
        XCTAssertEqual(player.state, .streaming("slow-unwind"))

        // Matching assetID upgrades from streaming to local playing.
        player.upgradeToLocalFile(url: localURL, assetID: "slow-unwind")
        XCTAssertFalse(player.isStreamingCurrentItem)
        XCTAssertEqual(player.state, .playing("slow-unwind"))

        // Second upgrade when already local must be a no-op.
        player.pause()
        XCTAssertEqual(player.state, .paused("slow-unwind"))
        player.upgradeToLocalFile(url: localURL, assetID: "slow-unwind")
        XCTAssertFalse(player.isStreamingCurrentItem)
        XCTAssertEqual(player.state, .paused("slow-unwind"))

        // Paused remote stream preserves paused state on upgrade.
        player.play(url: remoteURL, assetID: "slow-unwind", streaming: true)
        player.pause()
        XCTAssertTrue(player.isStreamingCurrentItem)
        XCTAssertEqual(player.state, .paused("slow-unwind"))

        player.upgradeToLocalFile(url: localURL, assetID: "slow-unwind")
        XCTAssertFalse(player.isStreamingCurrentItem)
        XCTAssertEqual(player.state, .paused("slow-unwind"))
    }

    @MainActor
    func testCatalogAudioPlayerClampedSeekingAndSkipRespectsBounds() async throws {
        let localURL = try XCTUnwrap(
            SystemAudioAssets.bundledURL(for: "spc_catalog_quick-unwind_v1.m4a")
        )
        let player = CatalogAudioPlayer()
        defer { player.stop() }

        player.play(url: localURL, assetID: "quick-unwind", streaming: false)

        let deadline = Date().addingTimeInterval(3.0)
        while player.duration <= 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertGreaterThan(player.duration, 0)
        XCTAssertEqual(player.bufferedProgress, 1.0, accuracy: 0.001)

        player.seek(to: -25)
        XCTAssertEqual(player.currentTime, 0)

        player.seek(to: player.duration + 500)
        XCTAssertEqual(player.currentTime, player.duration, accuracy: 0.001)

        player.skip(by: 30)
        XCTAssertEqual(player.currentTime, player.duration, accuracy: 0.001)

        player.skip(by: -(player.duration + 30))
        XCTAssertEqual(player.currentTime, 0)
    }

    @MainActor
    func testCatalogAudioPlayerVolumePersistsAcrossResumeAndResetsOnStop() throws {
        let localURL = try XCTUnwrap(
            SystemAudioAssets.bundledURL(for: "spc_catalog_quick-unwind_v1.m4a")
        )
        let player = CatalogAudioPlayer()
        defer { player.stop() }

        player.play(url: localURL, assetID: "quick-unwind", streaming: false)
        XCTAssertEqual(player.targetVolume, 1.0, accuracy: 0.001)

        player.setVolume(0.35)
        XCTAssertEqual(player.targetVolume, 0.35, accuracy: 0.001)

        player.pause()
        player.resume()
        XCTAssertEqual(player.targetVolume, 0.35, accuracy: 0.001)

        player.stop()
        XCTAssertEqual(player.targetVolume, 1.0, accuracy: 0.001)
    }

    @MainActor
    func testCatalogAudioLibraryModelReflectsAudioPlayerStateWithoutDrift() throws {
        let localURL = try XCTUnwrap(
            SystemAudioAssets.bundledURL(for: "spc_catalog_quick-unwind_v1.m4a")
        )
        let quickUnwind = try XCTUnwrap(
            CatalogAudioManifest.bundled.assets.first(where: { $0.id == "quick-unwind" })
        )
        let player = CatalogAudioPlayer()
        defer { player.stop() }
        let libraryModel = CatalogAudioLibraryModel(audioPlayer: player)

        XCTAssertEqual(libraryModel.playbackState, .idle)

        player.play(url: localURL, assetID: quickUnwind.id, streaming: false)
        XCTAssertEqual(libraryModel.playbackState, .playing(quickUnwind.id))
        XCTAssertTrue(libraryModel.isPlaying(quickUnwind))

        player.pause()
        XCTAssertEqual(libraryModel.playbackState, .paused(quickUnwind.id))
        XCTAssertTrue(libraryModel.isPaused(quickUnwind))

        player.stop()
        XCTAssertEqual(libraryModel.playbackState, .idle)
    }

    private func makeAsset(id: String, data: Data = Data("audio".utf8)) -> CatalogAudioAsset {
        CatalogAudioAsset(
            id: id,
            contentVersion: 1,
            manifestVersion: 1,
            category: .quickUnwind,
            title: "Quick unwind",
            shortDescription: "A short catalog preview.",
            localeIdentifier: "en",
            delivery: .downloadable,
            status: .approved,
            durationMilliseconds: 1000,
            byteCount: Int64(data.count),
            mimeType: "audio/mp4",
            codec: "aac-lc",
            sampleRateHz: 44100,
            channels: 2,
            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            previewPathID: "previews/\(id).m4a",
            downloadPathID: "full/\(id).m4a",
            offlineCacheAllowed: true,
            bundledResourceName: nil,
            minimumAppVersion: nil,
            minimumCatalogSchema: 1,
            provenanceReference: "test-provenance",
            rightsReference: "test-rights",
            approvalReference: "test-approval"
        )
    }

    private func makeContext(
        downloadData: Data = Data("audio".utf8),
        transferError: CatalogAudioBoundaryError? = nil,
        transferDelayNanoseconds: UInt64 = 0,
        capacityError: CatalogAudioBoundaryError? = nil
    ) -> TestContext {
        let index = TestAudioIndex()
        let files = TestAudioFiles()
        let remote = TestAudioRemote()
        let transfer = TestAudioTransfer(
            files: files,
            data: downloadData,
            error: transferError,
            delayNanoseconds: transferDelayNanoseconds
        )
        let cache = CatalogAudioCacheCoordinator(
            remote: remote,
            index: index,
            files: files,
            transfer: transfer,
            capacity: TestAudioCapacity(error: capacityError)
        )
        return TestContext(cache: cache, index: index, files: files, remote: remote, transfer: transfer)
    }
}

private struct TestContext: Sendable {
    let cache: CatalogAudioCacheCoordinator
    let index: TestAudioIndex
    let files: TestAudioFiles
    let remote: TestAudioRemote
    let transfer: TestAudioTransfer
}

private actor TestAudioIndex: CatalogAudioCacheIndexing {
    private var values: [String: AudioCacheMetadata] = [:]

    func metadata(assetID: String) async throws -> AudioCacheMetadata? {
        values[assetID]
    }

    func save(_ metadata: AudioCacheMetadata) async throws {
        values[metadata.assetID] = metadata
    }

    func remove(assetID: String) async throws {
        values[assetID] = nil
    }
}

private actor TestAudioFiles: CatalogAudioFileStoring {
    private var bytes: [String: Data] = [:]
    private var temporaryFiles: Set<String> = []
    private var sha256Calls = 0

    func temporaryURL(for asset: CatalogAudioAsset) async throws -> URL {
        let url = URL(fileURLWithPath: "/tmp/\(asset.id)-\(UUID().uuidString).partial")
        temporaryFiles.insert(url.path)
        return url
    }

    func localURL(for asset: CatalogAudioAsset) async throws -> URL? {
        let url = destinationURL(for: asset)
        return bytes[url.path] == nil ? nil : url
    }

    func atomicallyPlace(temporaryURL: URL, for asset: CatalogAudioAsset) async throws -> URL {
        let destination = destinationURL(for: asset)
        guard let data = bytes[temporaryURL.path] else {
            throw CatalogAudioBoundaryError.cacheCorrupt
        }
        bytes[destination.path] = data
        bytes[temporaryURL.path] = nil
        temporaryFiles.remove(temporaryURL.path)
        return destination
    }

    func remove(asset: CatalogAudioAsset) async throws {
        bytes[destinationURL(for: asset).path] = nil
    }

    func removeTemporaryFile(at url: URL) async {
        bytes[url.path] = nil
        temporaryFiles.remove(url.path)
    }

    func byteCount(at url: URL) async throws -> Int64 {
        guard let data = bytes[url.path] else { throw CatalogAudioBoundaryError.cacheCorrupt }
        return Int64(data.count)
    }

    func sha256(at url: URL) async throws -> String {
        sha256Calls += 1
        guard let data = bytes[url.path] else { throw CatalogAudioBoundaryError.cacheCorrupt }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func sha256CallCount() -> Int {
        sha256Calls
    }

    func corruptLocalFile(for asset: CatalogAudioAsset, data: Data) {
        bytes[destinationURL(for: asset).path] = data
    }

    func write(_ data: Data, to url: URL) {
        bytes[url.path] = data
    }

    func temporaryFileCount() -> Int {
        temporaryFiles.count
    }

    private func destinationURL(for asset: CatalogAudioAsset) -> URL {
        URL(fileURLWithPath: "/tmp/\(asset.id)-v\(asset.contentVersion).m4a")
    }
}

private actor TestAudioRemote: CatalogAudioRemoteProviding {
    private var count = 0

    func loadManifest() async throws -> CatalogAudioManifest {
        CatalogAudioManifest(manifestVersion: 1, minimumAppVersion: nil, assets: [])
    }

    func authorizedURL(
        for asset: CatalogAudioAsset,
        purpose: CatalogAudioURLPurpose
    ) async throws -> URL {
        count += 1
        guard let url = URL(string: "https://audio.example.test/\(purpose.rawValue)/\(asset.id)") else {
            throw URLError(.badURL)
        }
        return url
    }

    func authorizationCount() -> Int {
        count
    }
}

private actor TestAudioTransferCore {
    private let files: TestAudioFiles
    private let data: Data
    private let error: CatalogAudioBoundaryError?
    private let delayNanoseconds: UInt64
    private var count = 0

    init(
        files: TestAudioFiles,
        data: Data,
        error: CatalogAudioBoundaryError?,
        delayNanoseconds: UInt64
    ) {
        self.files = files
        self.data = data
        self.error = error
        self.delayNanoseconds = delayNanoseconds
    }

    func download(
        from url: URL,
        to temporaryURL: URL,
        assetID: String,
        expectedByteCount: Int64,
        progress: @escaping @Sendable (CatalogAudioDownloadProgress) async -> Void
    ) async throws -> CatalogAudioDownloadedFile {
        _ = url
        _ = expectedByteCount
        count += 1
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if let error {
            throw error
        }
        await files.write(data, to: temporaryURL)
        await progress(
            CatalogAudioDownloadProgress(
                assetID: assetID,
                bytesReceived: Int64(data.count),
                totalBytes: Int64(data.count)
            )
        )
        return CatalogAudioDownloadedFile(temporaryURL: temporaryURL, byteCount: Int64(data.count))
    }

    func downloadCount() -> Int {
        count
    }
}

private final nonisolated class TestAudioTransfer: CatalogAudioTransferring, Sendable {
    private let core: TestAudioTransferCore

    init(
        files: TestAudioFiles,
        data: Data,
        error: CatalogAudioBoundaryError?,
        delayNanoseconds: UInt64
    ) {
        core = TestAudioTransferCore(
            files: files,
            data: data,
            error: error,
            delayNanoseconds: delayNanoseconds
        )
    }

    nonisolated func download(
        from url: URL,
        to temporaryURL: URL,
        assetID: String,
        expectedByteCount: Int64,
        progress: @escaping @Sendable (CatalogAudioDownloadProgress) async -> Void
    ) async throws -> CatalogAudioDownloadedFile {
        try await core.download(
            from: url,
            to: temporaryURL,
            assetID: assetID,
            expectedByteCount: expectedByteCount,
            progress: progress
        )
    }

    func downloadCount() async -> Int {
        await core.downloadCount()
    }
}

private actor TestMetadataIndex: CatalogAudioMetadataIndexing {
    func save(asset _: CatalogAudioAsset) async throws {}
}

private nonisolated struct TestAudioCapacity: CatalogAudioStorageCapacityChecking {
    let error: CatalogAudioBoundaryError?

    init(error: CatalogAudioBoundaryError? = nil) {
        self.error = error
    }

    func ensureCapacity(for asset: CatalogAudioAsset) async throws {
        _ = asset
        if let error {
            throw error
        }
    }
}

private final nonisolated class StubCatalogURLProtocol: URLProtocol {
    enum StubResult: Sendable {
        case success(response: HTTPURLResponse?, chunks: [Data], delayPerChunk: TimeInterval?)
    }

    private static let handlerStore = Mutex<(@Sendable (URLRequest) -> StubResult)?>(nil)
    private let cancelledFlag = Mutex(false)
    private let delayedPayload = Mutex<(chunks: [Data], delayPerChunk: TimeInterval)?>(nil)

    static func setHandler(_ handler: @escaping @Sendable (URLRequest) -> StubResult) {
        handlerStore.withLock { $0 = handler }
    }

    static func reset() {
        handlerStore.withLock { $0 = nil }
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handlerStore.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        switch handler(request) {
        case let .success(response, chunks, delayPerChunk):
            if let response {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            if let delayPerChunk {
                delayedPayload.withLock { $0 = (chunks, delayPerChunk) }
                Thread.detachNewThreadSelector(#selector(deliverDelayedChunks), toTarget: self, with: nil)
            } else {
                for chunk in chunks {
                    client?.urlProtocol(self, didLoad: chunk)
                }
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    @objc private func deliverDelayedChunks() {
        guard let payload = delayedPayload.withLock({ $0 }) else { return }
        for chunk in payload.chunks {
            Thread.sleep(forTimeInterval: payload.delayPerChunk)
            if cancelledFlag.withLock({ $0 }) {
                return
            }
            client?.urlProtocol(self, didLoad: chunk)
        }
        if !cancelledFlag.withLock({ $0 }) {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        cancelledFlag.withLock { $0 = true }
    }
}
