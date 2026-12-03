import Foundation
import Synchronization

nonisolated struct URLSessionCatalogAudioRemoteProvider: CatalogAudioRemoteProviding {
    private let manifestURL: URL
    private let authorizationURL: URL
    private let session: URLSession
    private let allowedHosts: Set<String>

    init(
        manifestURL: URL,
        authorizationURL: URL,
        session: URLSession = .shared,
        allowedHosts: Set<String>
    ) throws {
        guard manifestURL.scheme?.lowercased() == "https",
              authorizationURL.scheme?.lowercased() == "https",
              manifestURL.user == nil,
              manifestURL.password == nil,
              authorizationURL.user == nil,
              authorizationURL.password == nil,
              !allowedHosts.isEmpty
        else {
            throw CatalogAudioBoundaryError.invalidRemoteURL
        }
        self.manifestURL = manifestURL
        self.authorizationURL = authorizationURL
        self.session = session
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
    }

    func loadManifest() async throws -> CatalogAudioManifest {
        let (data, response) = try await session.data(from: manifestURL)
        try validate(response: response, allowedHosts: allowedHosts)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(CatalogAudioManifest.self, from: data)
        try CatalogAudioManifestValidator.validate(manifest)
        return manifest
    }

    func authorizedURL(
        for asset: CatalogAudioAsset,
        purpose: CatalogAudioURLPurpose
    ) async throws -> URL {
        var components = URLComponents(
            url: authorizationURL,
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [
            URLQueryItem(name: "asset_id", value: asset.id),
            URLQueryItem(name: "content_version", value: String(asset.contentVersion)),
            URLQueryItem(name: "purpose", value: purpose.rawValue),
        ]
        guard let requestURL = components?.url else {
            throw CatalogAudioBoundaryError.invalidRemoteURL
        }
        let (data, response) = try await session.data(from: requestURL)
        try validate(response: response, allowedHosts: allowedHosts)
        let result = try JSONDecoder().decode(AuthorizedAudioURLResponse.self, from: data)
        guard result.url.scheme?.lowercased() == "https",
              result.url.user == nil,
              result.url.password == nil,
              let host = result.url.host?.lowercased(),
              allowedHosts.contains(host)
        else {
            throw CatalogAudioBoundaryError.invalidRemoteURL
        }
        return result.url
    }

    private func validate(response: URLResponse, allowedHosts: Set<String>) throws {
        guard let http = response as? HTTPURLResponse else {
            throw CatalogAudioBoundaryError.invalidResponse
        }
        guard (200 ... 299).contains(http.statusCode) else {
            throw CatalogAudioBoundaryError.httpStatus(http.statusCode)
        }
        guard let host = http.url?.host?.lowercased(),
              allowedHosts.contains(host)
        else {
            throw CatalogAudioBoundaryError.invalidResponse
        }
    }

    private struct AuthorizedAudioURLResponse: Decodable {
        let url: URL
    }
}

nonisolated struct URLSessionCatalogAudioTransfer: CatalogAudioTransferring {
    private let session: URLSession
    private let allowedHosts: Set<String>

    init(session: URLSession = .shared, allowedHosts: Set<String>) {
        self.session = session
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
    }

    func download(
        from url: URL,
        to temporaryURL: URL,
        assetID: String,
        expectedByteCount: Int64,
        progress: @escaping @Sendable (CatalogAudioDownloadProgress) async -> Void
    ) async throws -> CatalogAudioDownloadedFile {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              allowedHosts.contains(host)
        else {
            throw CatalogAudioBoundaryError.invalidRemoteURL
        }

        if Task.isCancelled {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw CatalogAudioBoundaryError.interrupted
        }

        let delegate = CatalogDownloadDelegate(
            temporaryURL: temporaryURL,
            assetID: assetID,
            expectedByteCount: expectedByteCount,
            allowedHosts: allowedHosts,
            progressHandler: progress
        )
        let downloadSession = URLSession(
            configuration: session.configuration,
            delegate: delegate,
            delegateQueue: nil
        )
        defer {
            downloadSession.finishTasksAndInvalidate()
        }

        do {
            let task = downloadSession.downloadTask(with: url)
            let downloaded = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.start(task: task, continuation: continuation)
                }
            } onCancel: {
                delegate.cancel()
            }

            let totalBytes = expectedByteCount > 0 ? expectedByteCount : downloaded.byteCount
            await progress(
                CatalogAudioDownloadProgress(
                    assetID: assetID,
                    bytesReceived: downloaded.byteCount,
                    totalBytes: totalBytes
                )
            )
            return downloaded
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw CatalogAudioBoundaryError.interrupted
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }
}

private final nonisolated class CatalogDownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<CatalogAudioDownloadedFile, any Error>?
        var task: URLSessionDownloadTask?
        var isCancelled = false
        var isFinished = false
        var moveError: (any Error)?
        var movedByteCount: Int64?
        var lastProgressFraction: Double = -1
        var lastProgressEmitTime: ContinuousClock.Instant?
    }

    private let temporaryURL: URL
    private let assetID: String
    private let expectedByteCount: Int64
    private let allowedHosts: Set<String>
    private let progressHandler: @Sendable (CatalogAudioDownloadProgress) async -> Void
    private let state = Mutex(State())

    init(
        temporaryURL: URL,
        assetID: String,
        expectedByteCount: Int64,
        allowedHosts: Set<String>,
        progressHandler: @escaping @Sendable (CatalogAudioDownloadProgress) async -> Void
    ) {
        self.temporaryURL = temporaryURL
        self.assetID = assetID
        self.expectedByteCount = expectedByteCount
        self.allowedHosts = allowedHosts
        self.progressHandler = progressHandler
    }

    func start(
        task: URLSessionDownloadTask,
        continuation: CheckedContinuation<CatalogAudioDownloadedFile, any Error>
    ) {
        enum Action {
            case resumeTask
            case failCancelled
        }
        let action: Action = state.withLock { current in
            if current.isCancelled || current.isFinished {
                current.isFinished = true
                return .failCancelled
            }
            current.task = task
            current.continuation = continuation
            return .resumeTask
        }

        switch action {
        case .resumeTask:
            task.resume()
        case .failCancelled:
            task.cancel()
            continuation.resume(throwing: CatalogAudioBoundaryError.interrupted)
        }
    }

    func cancel() {
        let pending: (URLSessionDownloadTask?, CheckedContinuation<CatalogAudioDownloadedFile, any Error>?) =
            state.withLock { current in
                guard !current.isFinished else { return (nil, nil) }
                current.isCancelled = true
                let task = current.task
                let continuation = current.continuation
                if continuation != nil {
                    current.continuation = nil
                    current.isFinished = true
                }
                return (task, continuation)
            }

        pending.0?.cancel()
        pending.1?.resume(throwing: CatalogAudioBoundaryError.interrupted)
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedByteCount
        let progress = CatalogAudioDownloadProgress(
            assetID: assetID,
            bytesReceived: totalBytesWritten,
            totalBytes: total
        )
        let now = ContinuousClock.now
        let shouldEmit = state.withLock { current -> Bool in
            guard !current.isCancelled, !current.isFinished else { return false }
            let fractionDelta = progress.fractionCompleted - current.lastProgressFraction
            let elapsedEnough: Bool = if let lastTime = current.lastProgressEmitTime {
                now - lastTime >= .milliseconds(200)
            } else {
                true
            }
            guard fractionDelta >= 0.02 || elapsedEnough else {
                return false
            }
            current.lastProgressFraction = progress.fractionCompleted
            current.lastProgressEmitTime = now
            return true
        }
        if shouldEmit {
            let handler = progressHandler
            Task {
                await handler(progress)
            }
        }
    }

    func urlSession(
        _: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let cancelled = state.withLock { $0.isCancelled || $0.isFinished }
        guard !cancelled else { return }

        do {
            try validate(response: downloadTask.response)
            if FileManager.default.fileExists(atPath: temporaryURL.path) {
                try FileManager.default.removeItem(at: temporaryURL)
            }
            try FileManager.default.moveItem(at: location, to: temporaryURL)
            let values = try temporaryURL.resourceValues(forKeys: [.fileSizeKey])
            let byteCount = Int64(values.fileSize ?? 0)
            state.withLock { current in
                current.movedByteCount = byteCount
            }
        } catch {
            state.withLock { current in
                current.moveError = error
            }
        }
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        enum Outcome {
            case none
            case success(CheckedContinuation<CatalogAudioDownloadedFile, any Error>, CatalogAudioDownloadedFile)
            case failure(CheckedContinuation<CatalogAudioDownloadedFile, any Error>, any Error)
        }

        let outcome: Outcome = state.withLock { current in
            guard !current.isFinished else { return .none }
            current.isFinished = true
            guard let continuation = current.continuation else { return .none }
            current.continuation = nil

            if current.isCancelled || (error as? URLError)?.code == .cancelled {
                return .failure(continuation, CatalogAudioBoundaryError.interrupted)
            }
            if let error {
                return .failure(continuation, error)
            }
            if let moveError = current.moveError {
                return .failure(continuation, moveError)
            }
            if let byteCount = current.movedByteCount {
                let file = CatalogAudioDownloadedFile(
                    temporaryURL: temporaryURL,
                    byteCount: byteCount
                )
                return .success(continuation, file)
            }
            return .failure(continuation, CatalogAudioBoundaryError.invalidResponse)
        }

        switch outcome {
        case .none:
            break
        case let .success(continuation, file):
            continuation.resume(returning: file)
        case let .failure(continuation, failure):
            continuation.resume(throwing: failure)
        }
    }

    private func validate(response: URLResponse?) throws {
        guard let http = response as? HTTPURLResponse else {
            throw CatalogAudioBoundaryError.invalidResponse
        }
        guard (200 ... 299).contains(http.statusCode) else {
            throw CatalogAudioBoundaryError.httpStatus(http.statusCode)
        }
        guard let responseURL = http.url,
              responseURL.scheme?.lowercased() == "https",
              responseURL.user == nil,
              responseURL.password == nil,
              let responseHost = responseURL.host?.lowercased(),
              allowedHosts.contains(responseHost)
        else {
            throw CatalogAudioBoundaryError.invalidResponse
        }
    }
}
