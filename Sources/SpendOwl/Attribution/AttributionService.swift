//
//  AttributionService.swift
//  SpendOwl
//
//  Copyright (c) 2024-2026 SpendOwl. All rights reserved.
//  Licensed under the MIT License.
//

import AdServices
import Foundation

/// Internal service for retrieving Apple Ads attribution.
///
/// Uses Apple's AdServices framework to obtain an attribution token,
/// which is sent to SpendOwl's backend for processing. The backend
/// calls Apple's API to retrieve the full attribution data.
@available(iOS 15.0, macOS 12.0, *)
final class AttributionService: @unchecked Sendable {
    // MARK: - Properties

    private let defaults: Defaults
    private let queue: AttributionQueue
    /// Delays (in seconds) inserted between consecutive token-fetch attempts.
    /// The first attempt is immediate; element `i` is the wait before attempt
    /// `i + 1`. Total attempts = `retryDelays.count + 1`. Default: 5 attempts
    /// at 0 / 0.5 / 1 / 2 / 4s — every element is used.
    private let retryDelays: [Double]
    private let sleep: @Sendable (UInt64) async throws -> Void
    private let tokenProvider: @Sendable () throws -> String
    private let sender: @Sendable (AttributionRequest) async throws -> AttributionResult

    private let lock = NSLock()
    /// The fetch currently running, if any. Guarded by `lock`.
    private var inFlight: Task<AttributionResult, Error>?

    // MARK: - Initialization

    init(
        apiClient: APIClient,
        defaults: Defaults = .shared,
        queue: AttributionQueue = AttributionQueue(),
        retryDelays: [Double] = [0.5, 1.0, 2.0, 4.0],
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        tokenProvider: @escaping @Sendable () throws -> String = { try AAAttribution.attributionToken() },
        sender: (@Sendable (AttributionRequest) async throws -> AttributionResult)? = nil
    ) {
        self.defaults = defaults
        self.queue = queue
        self.retryDelays = retryDelays
        self.sleep = sleep
        self.tokenProvider = tokenProvider
        self.sender = sender ?? { request in
            try await apiClient.sendAttribution(request)
        }
    }

    // MARK: - Public Methods

    /// Retrieves attribution data from Apple and sends it to the SpendOwl backend.
    ///
    /// Concurrent calls share one fetch: `configure()` starts one, and an app calling
    /// `attribution()` right afterwards joins it instead of posting the install a second
    /// time. Nothing is retained once the fetch ends, so a call made after a failure
    /// starts a new one. A caller that joins gets the result of the fetch as it was
    /// started, with that call's identity.
    ///
    /// - Parameters:
    ///   - userId: Stable device-scoped linkage identity (the anonymous SpendOwl ID).
    ///   - externalUserId: Optional developer-supplied identifier (reporting metadata only).
    ///   - forceRefresh: If `true`, sends attribution even if already sent, without joining
    ///     a fetch that is already running.
    /// - Returns: The attribution result from the backend.
    /// - Throws: `SpendOwlError` if attribution fails, or `CancellationError` if the calling
    ///   task is cancelled. Cancelling a caller never cancels the shared fetch.
    func fetchAttribution(
        userId: String?,
        externalUserId: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> AttributionResult {
        if forceRefresh {
            return try await performFetch(userId: userId, externalUserId: externalUserId, forceRefresh: true)
        }
        return try await Self.value(of: sharedFetch(userId: userId, externalUserId: externalUserId))
    }

    // MARK: - Private Methods

    /// Returns the running fetch, or starts one.
    private func sharedFetch(userId: String?, externalUserId: String?) -> Task<AttributionResult, Error> {
        lock.lock()
        defer { lock.unlock() }

        if let inFlight {
            Logger.log("Attribution already in progress, joining it", level: .debug)
            return inFlight
        }

        // `clearInFlight()` takes the lock held here, so it cannot run before the
        // assignment below, however quickly the fetch finishes.
        let task = Task {
            defer { clearInFlight() }
            return try await performFetch(userId: userId, externalUserId: externalUserId, forceRefresh: false)
        }
        inFlight = task
        return task
    }

    private func clearInFlight() {
        lock.lock()
        defer { lock.unlock() }
        inFlight = nil
    }

    /// Waits for `task`, but stops waiting as soon as the calling task is cancelled.
    ///
    /// Awaiting `task.value` directly would ignore the caller's cancellation, leaving an app
    /// that wraps `attribution()` in its own timeout stuck until the network gives up.
    private static func value(of task: Task<AttributionResult, Error>) async throws -> AttributionResult {
        let results = AsyncThrowingStream<AttributionResult, Error> { continuation in
            Task {
                do {
                    try await continuation.yield(task.value)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        for try await result in results {
            return result
        }
        // The stream only ends without a value when the caller was cancelled.
        throw CancellationError()
    }

    private func performFetch(
        userId: String?,
        externalUserId: String?,
        forceRefresh: Bool
    ) async throws -> AttributionResult {
        // First, replay any pending attribution from a prior launch. If it
        // succeeds we're done — the install is recorded, regardless of whether
        // the developer explicitly asked for a fresh result. The current
        // identity is applied on replay (not the persisted one) so the linkage
        // userId is always the anonymous id — even for a pre-1.3 pending row
        // saved under a developer id — and externalUserId reflects a login that
        // happened after the payload was first persisted.
        if !forceRefresh,
           let replayed = await replayPendingIfNeeded(
               userId: userId,
               externalUserId: externalUserId
           )
        {
            return replayed
        }

        // Return cached result if already sent (unless forced)
        if !forceRefresh, defaults.attributionSent {
            if let cached = loadCachedResult() {
                Logger.log("Attribution already sent, returning cached result", level: .debug)
                return cached
            }
        }

        // Get attribution token from AdServices (with retry for transient errors)
        let token = try await getAttributionToken()

        let request = makeRequestAndPersistPending(
            token: token,
            userId: userId,
            externalUserId: externalUserId
        )

        do {
            let result = try await sender(request)
            applySuccess(result)
            return result
        } catch {
            // Keep the pending payload so the next launch can replay it.
            Logger.log("Attribution send failed, will retry on next launch: \(error)", level: .info)
            throw error
        }
    }

    /// Builds the request for a fresh send and, as a deliberate side effect, persists it as
    /// pending first — hence the name.
    ///
    /// The save happens before the first network attempt so a backgrounding mid-request
    /// doesn't lose the install; ``applySuccess(_:)`` clears it. The two are built together
    /// because they must describe the same send.
    private func makeRequestAndPersistPending(
        token: String,
        userId: String?,
        externalUserId: String?
    ) -> AttributionRequest {
        let info = DeviceInfo(
            osVersion: osVersion,
            model: deviceModel,
            locale: Locale.current.identifier
        )
        let bundleId = Bundle.main.bundleIdentifier ?? "unknown"

        queue.save(PendingAttribution(
            attributionToken: token,
            bundleId: bundleId,
            appVersion: appVersion,
            sdkVersion: SpendOwl.sdkVersion,
            userId: userId,
            externalUserId: externalUserId,
            osVersion: info.osVersion,
            deviceModel: info.model,
            locale: info.locale,
            createdAt: Date()
        ))

        return AttributionRequest(
            attributionToken: token,
            bundleId: bundleId,
            appVersion: appVersion,
            sdkVersion: SpendOwl.sdkVersion,
            userId: userId,
            externalUserId: externalUserId,
            deviceInfo: info,
            // Read now rather than persisted: see the note on the replay path.
            consumableHistoryEnabled: ConsumableHistory.isEnabled
        )
    }

    private func getAttributionToken() async throws -> String {
        guard #available(iOS 14.3, *) else {
            throw SpendOwlError.attributionUnavailable
        }

        var lastError: Error?
        let totalAttempts = retryDelays.count + 1

        for attempt in 0 ..< totalAttempts {
            do {
                let token = try tokenProvider()
                if attempt > 0 {
                    Logger.log("Got attribution token after \(attempt + 1) attempts", level: .debug)
                } else {
                    Logger.log("Got attribution token", level: .debug)
                }
                return token
            } catch {
                lastError = error
                let nsError = error as NSError

                // Code 3 (PlatformNotSupported) is permanent — retrying won't help.
                if nsError.domain == AAAttributionErrorDomain, nsError.code == 3 {
                    Logger.log("AdServices reports platform not supported", level: .debug)
                    throw SpendOwlError.attributionUnavailable
                }

                Logger.log(
                    "Attribution token attempt \(attempt + 1)/\(totalAttempts) failed: \(error)",
                    level: .debug
                )

                // Sleep before the next attempt, except after the final one.
                // Cancellation propagates so the loop aborts cleanly when the
                // parent Task is cancelled (e.g. SDK shutdown).
                if attempt < retryDelays.count {
                    let delay = retryDelays[attempt]
                    try await sleep(UInt64(delay * 1_000_000_000))
                }
            }
        }

        Logger.log("Attribution token unavailable after \(totalAttempts) attempts", level: .error)
        return try mapTokenError(lastError)
    }

    private func mapTokenError(_ error: Error?) throws -> String {
        guard let error else {
            throw SpendOwlError.attributionUnavailable
        }
        let nsError = error as NSError
        if nsError.domain == AAAttributionErrorDomain {
            switch nsError.code {
            case 1, // AAAttributionErrorCodeNetworkError
                 2: // AAAttributionErrorCodeInternalError
                // Both are transient, so callers must be able to tell them apart from the
                // permanent `.attributionUnavailable`.
                throw SpendOwlError.networkError(error)
            case 3: // AAAttributionErrorCodePlatformNotSupported (also handled inline)
                throw SpendOwlError.attributionUnavailable
            default:
                break
            }
        }
        // Not an error Apple documents. It was retried as possibly temporary, so don't
        // report it as permanent or as the user's choice; pass on what actually happened.
        throw SpendOwlError.unknown(error)
    }

    /// Replays a previously persisted attribution payload, if one exists.
    ///
    /// - Returns: The result from the backend on a successful replay, or `nil`
    ///   if there was no pending payload or the replay failed.
    private func replayPendingIfNeeded(
        userId: String?,
        externalUserId: String?
    ) async -> AttributionResult? {
        guard let pending = queue.load() else { return nil }

        // Reuse the persisted token + device info (the original attribution),
        // but apply the CURRENT identity: linkage userId is always the anonymous
        // id, and externalUserId reflects the latest known developer id. Falls
        // back to the persisted values if the caller passed none.
        let request = AttributionRequest(
            attributionToken: pending.attributionToken,
            bundleId: pending.bundleId,
            appVersion: pending.appVersion,
            sdkVersion: pending.sdkVersion,
            userId: userId ?? pending.userId,
            externalUserId: externalUserId ?? pending.externalUserId,
            deviceInfo: DeviceInfo(
                osVersion: pending.osVersion,
                model: pending.deviceModel,
                locale: pending.locale
            ),
            // Read now rather than from the persisted payload: that row can be days old and
            // the app may have shipped an update since. Same reasoning as the identity
            // fields above — the token and device describe the original install, the rest
            // describes the app as it is today.
            consumableHistoryEnabled: ConsumableHistory.isEnabled
        )

        do {
            let result = try await sender(request)
            applySuccess(result)
            Logger.log(
                "Replayed pending attribution: \(result.status.rawValue)",
                level: .info
            )
            return result
        } catch {
            Logger.log("Pending attribution replay failed, will try again later: \(error)", level: .info)
            return nil
        }
    }

    private func applySuccess(_ result: AttributionResult) {
        defaults.attributionSent = true
        defaults.attributionStatus = result.status.rawValue
        saveCachedResult(result)
        queue.clear()
        Logger.log("Attribution fetched: \(result.status.rawValue)", level: .info)
    }

    // MARK: - Cache

    private func loadCachedResult() -> AttributionResult? {
        guard let data = defaults.cachedAttributionResult else { return nil }

        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(AttributionResult.self, from: data)
        } catch {
            Logger.log("Failed to decode cached attribution: \(error)", level: .error)
            return nil
        }
    }

    private func saveCachedResult(_ result: AttributionResult) {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            defaults.cachedAttributionResult = try encoder.encode(result)
        } catch {
            Logger.log("Failed to encode attribution result: \(error)", level: .error)
        }
    }

    // MARK: - Device Info

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    private var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    private var deviceModel: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let capacity = MemoryLayout.size(ofValue: systemInfo.machine)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                String(cString: $0)
            }
        }
    }
}
