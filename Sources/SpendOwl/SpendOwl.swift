//
//  SpendOwl.swift
//  SpendOwl
//
//  Copyright (c) 2024-2026 SpendOwl. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation

/// The main entry point for the SpendOwl SDK.
///
/// SpendOwl provides Apple Ads attribution and purchase tracking for iOS apps,
/// enabling accurate ROAS (Return on Ad Spend) measurement.
///
/// ## Overview
///
/// SpendOwl uses a backend-driven architecture where attribution tokens are sent to
/// SpendOwl servers for processing. This approach ensures your app continues working
/// even when Apple changes their APIs.
///
/// ## Getting Started
///
/// Configure the SDK once during app launch:
///
/// ```swift
/// import SpendOwl
///
/// @main
/// struct MyApp: App {
///     init() {
///         SpendOwl.configure(apiKey: "your-api-key")
///     }
///
///     var body: some Scene {
///         WindowGroup {
///             ContentView()
///         }
///     }
/// }
/// ```
///
/// ## User Identity
///
/// Associate attribution and purchases with your user accounts:
///
/// ```swift
/// // After login
/// SpendOwl.setUserId("user-123")
///
/// // On logout
/// SpendOwl.clearUserId()
/// ```
///
/// ## Attribution Data
///
/// Access attribution data to understand where users came from:
///
/// ```swift
/// Task {
///     do {
///         let attribution = try await SpendOwl.attribution()
///         print("Campaign: \(attribution.campaignName ?? "organic")")
///     } catch {
///         print("Attribution error: \(error)")
///     }
/// }
/// ```
///
/// ## Topics
///
/// ### Configuration
/// - ``configure(apiKey:)``
/// - ``configure(_:)``
/// - ``SpendOwlConfiguration``
///
/// ### User Identity
/// - ``setUserId(_:)``
/// - ``clearUserId()``
///
/// ### Attribution
/// - ``attribution()``
/// - ``attribution(completion:)``
/// - ``AttributionResult``
/// - ``AttributionStatus``
///
/// ### Debugging
/// - ``enableLogging``
/// - ``logLevel``
/// - ``isConfigured``
///
@available(iOS 15.0, macOS 12.0, *)
public final class SpendOwl: @unchecked Sendable {
    // MARK: - Singleton

    /// The shared SpendOwl instance.
    ///
    /// You don't need to access this directly. Use the static methods instead.
    public static let shared = SpendOwl()

    // MARK: - Public Properties

    /// Enables or disables debug logging.
    ///
    /// When enabled, SpendOwl logs attribution and purchase events to the Xcode console.
    /// Only active in DEBUG builds.
    ///
    /// ```swift
    /// SpendOwl.enableLogging = true
    /// ```
    ///
    /// - Note: Logging is disabled by default. Enable only during development.
    public static var enableLogging: Bool {
        get { Logger.level != .none }
        set { Logger.level = newValue ? .debug : .none }
    }

    /// The current log level for more granular control.
    ///
    /// Available levels:
    /// - `.none`: No logging (default)
    /// - `.error`: Only errors
    /// - `.info`: Errors and important events
    /// - `.debug`: All messages including debug info
    ///
    /// ```swift
    /// SpendOwl.logLevel = .debug
    /// ```
    public static var logLevel: Logger.Level {
        get { Logger.level }
        set { Logger.level = newValue }
    }

    // MARK: - Private Properties

    private var configuration: SpendOwlConfiguration?
    private var apiClient: APIClient?
    private var attributionService: AttributionService?
    private var purchaseTracker: PurchaseTracker?
    /// Optional developer-supplied identifier from ``setUserId(_:)``. Sent as
    /// `externalUserId` metadata; never used as the attribution/purchase linkage
    /// key (that is always the stable anonymous SpendOwl ID).
    private var externalUserId: String?

    private let lock = NSLock()

    private init() {}

    // MARK: - Configuration

    /// Configures the SpendOwl SDK with your API key.
    ///
    /// Call this method once during app launch, typically in your `App.init()` or
    /// `application(_:didFinishLaunchingWithOptions:)`.
    ///
    /// ```swift
    /// SpendOwl.configure(apiKey: "spendowl_live_xxx")
    /// ```
    ///
    /// After configuration:
    /// - Attribution is automatically tracked
    /// - Purchases are automatically tracked via StoreKit
    ///
    /// - Parameter apiKey: Your SpendOwl API key from the dashboard.
    /// - Important: Call this method only once. Subsequent calls are ignored.
    public static func configure(apiKey: String) {
        configure(SpendOwlConfiguration(apiKey: apiKey))
    }

    /// Configures the SpendOwl SDK with custom options.
    ///
    /// Use this method when you need to customize network settings:
    ///
    /// ```swift
    /// let config = SpendOwlConfiguration(
    ///     apiKey: "your-api-key",
    ///     timeoutInterval: 30,
    ///     maxRetries: 5
    /// )
    /// SpendOwl.configure(config)
    /// ```
    ///
    /// - Parameter configuration: The configuration options.
    /// - Important: Call this method only once. Subsequent calls are ignored.
    public static func configure(_ configuration: SpendOwlConfiguration) {
        shared.lock.lock()
        defer { shared.lock.unlock() }

        guard shared.configuration == nil else {
            Logger.log("SpendOwl already configured, ignoring", level: .info)
            return
        }

        shared.configuration = configuration
        let client = APIClient(configuration: configuration)
        shared.apiClient = client
        shared.attributionService = AttributionService(apiClient: client)
        shared.purchaseTracker = PurchaseTracker(apiClient: client, externalUserId: shared.externalUserId)

        Logger.log(
            "SpendOwl SDK v\(Self.sdkVersion) configured (key: \(APIClient.sanitizedKey(configuration.apiKey)))",
            level: .info
        )

        // Always track attribution for ROAS calculation. Wrapped in a background-task
        // assertion so a quick backgrounding right after configure() doesn't suspend
        // the request before the install can be recorded.
        Task {
            let bgTask = await BackgroundTaskAssertion.begin(name: "SpendOwl.Attribution")
            await shared.trackAttributionInternal(completion: nil)
            await bgTask.end()
        }

        // Always track purchases for ROAS calculation
        shared.purchaseTracker?.startObserving()
        Logger.log("Purchase tracking started", level: .info)
    }

    // MARK: - User Identity

    /// Associates your own user identifier with this device's events.
    ///
    /// Call this after the user logs in or registers. The identifier is sent as
    /// `externalUserId` metadata so you can later look this user up and see their
    /// per-campaign performance (revenue, renewals) in the dashboard.
    ///
    /// ```swift
    /// // After successful login
    /// SpendOwl.setUserId(user.id)
    /// ```
    ///
    /// - Parameter userId: Your internal user identifier (e.g., database ID, UUID).
    /// - Note: This does NOT change how attribution and purchases are linked —
    ///   that always uses a stable, device-scoped anonymous SpendOwl ID, so
    ///   linkage works correctly even when you set this late (e.g. after login)
    ///   or not at all. It is attached as additional reporting metadata only.
    ///
    ///   Attribution is sent once per install, as soon as you call `configure()`. If you
    ///   already know the user at launch, call this before `configure()` so the attribution
    ///   record carries the identifier too. Set later, it is attached to purchase events
    ///   from then on, but may be missing from the attribution record.
    public static func setUserId(_ userId: String) {
        shared.lock.lock()
        shared.externalUserId = userId
        shared.purchaseTracker?.setExternalUserId(userId)
        shared.lock.unlock()

        Logger.log("External user ID set: \(userId.prefix(8))...", level: .info)
    }

    /// Clears the current user ID.
    ///
    /// Call this when the user logs out to stop associating events with their account.
    ///
    /// ```swift
    /// // On logout
    /// SpendOwl.clearUserId()
    /// ```
    public static func clearUserId() {
        shared.lock.lock()
        shared.externalUserId = nil
        shared.purchaseTracker?.setExternalUserId(nil)
        shared.lock.unlock()

        Logger.log("User ID cleared", level: .info)
    }

    // MARK: - Attribution

    /// Fetches attribution data using a completion handler.
    ///
    /// Attribution is automatically fetched when you call `configure()`. Use this
    /// method to receive its result. It is safe to call immediately after `configure()`:
    /// a fetch that is still running is joined, not repeated.
    ///
    /// ```swift
    /// SpendOwl.attribution { result in
    ///     switch result {
    ///     case .success(let attribution):
    ///         if attribution.status == .attributed {
    ///             print("Campaign: \(attribution.campaignName ?? "unknown")")
    ///         }
    ///     case .failure(let error):
    ///         print("Error: \(error)")
    ///     }
    /// }
    /// ```
    ///
    /// - Parameter completion: Called with the attribution result. May be called on any queue.
    public static func attribution(completion: ((Result<AttributionResult, SpendOwlError>) -> Void)? = nil) {
        Task {
            await shared.trackAttributionInternal(completion: completion)
        }
    }

    /// Fetches attribution data asynchronously.
    ///
    /// Attribution is automatically fetched when you call `configure()`. Use this
    /// method to access its result. It is safe to call immediately after `configure()`:
    /// a fetch that is still running is joined, not repeated. Once attribution has
    /// succeeded, the cached result is returned.
    ///
    /// ```swift
    /// Task {
    ///     do {
    ///         let attribution = try await SpendOwl.attribution()
    ///         switch attribution.status {
    ///         case .attributed:
    ///             print("From campaign: \(attribution.campaignName ?? "unknown")")
    ///         case .organic:
    ///             print("Organic install")
    ///         case .unknown:
    ///             print("Attribution pending")
    ///         }
    ///     } catch {
    ///         print("Attribution error: \(error)")
    ///     }
    /// }
    /// ```
    ///
    /// - Returns: The attribution result containing campaign, ad group, and keyword data.
    /// - Throws: ``SpendOwlError`` if attribution fails, or `CancellationError` if the
    ///   calling task is cancelled while waiting.
    public static func attribution() async throws -> AttributionResult {
        try await shared.attributionInternal()
    }

    // MARK: - Internal

    private func trackAttributionInternal(completion: ((Result<AttributionResult, SpendOwlError>) -> Void)?) async {
        do {
            let result = try await attributionInternal()
            completion?(.success(result))
        } catch let error as SpendOwlError {
            Logger.log("Attribution failed: \(error)", level: .error)
            completion?(.failure(error))
        } catch {
            Logger.log("Attribution failed: \(error)", level: .error)
            completion?(.failure(.unknown(error)))
        }
    }

    private func attributionInternal() async throws -> AttributionResult {
        let (attributionService, externalUserId) = attributionContext()
        guard let service = attributionService else {
            throw SpendOwlError.notConfigured
        }

        // Linkage identity is ALWAYS the stable device-scoped anonymous ID, so
        // attribution and purchases match regardless of if/when the developer
        // sets a user ID. The developer-set ID rides along as externalUserId
        // metadata only.
        let linkageUserId = KeychainHelper.shared.getOrCreateAnonymousId()
        return try await service.fetchAttribution(
            userId: linkageUserId,
            externalUserId: externalUserId
        )
    }

    private func attributionContext() -> (service: AttributionService?, externalUserId: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (attributionService, externalUserId)
    }
}

// MARK: - Public Properties

@available(iOS 15.0, macOS 12.0, *)
extension SpendOwl {
    /// Returns `true` if the SDK is configured and ready to use.
    ///
    /// ```swift
    /// if SpendOwl.isConfigured {
    ///     // SDK is ready
    /// }
    /// ```
    public static var isConfigured: Bool {
        shared.lock.lock()
        defer { shared.lock.unlock() }
        return shared.configuration != nil
    }

    /// The current SDK version.
    public static var sdkVersion: String {
        spendOwlVersion
    }
}
