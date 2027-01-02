//
//  BackgroundTaskAssertion.swift
//  SpendOwl
//
//  Copyright (c) 2024-2026 SpendOwl. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
#if canImport(UIKit) && os(iOS)
    import UIKit
#endif

// Wraps `UIApplication.beginBackgroundTask(...)` so a short-running async task
// can ask the OS for a few extra seconds before it is suspended.
//
// Used around the work that races the app being backgrounded:
//
// 1. The first-launch attribution send, so the request has a chance to complete
//    even if the user backgrounds the app within seconds of `SpendOwl.configure()`.
// 2. Purchase event sends, because the moment right after a purchase completes is
//    when the user is most likely to leave the app.
// 3. Transaction history scans, which have to find a purchase before it can be sent.
//
// The expiration handler ends the task immediately to avoid the OS terminating
// the app, and the explicit `end()` is idempotent so it is safe to call from
// the completion path even if the OS already expired us.
//
// On non-iOS platforms (macOS, etc.) this is a no-op.
#if canImport(UIKit) && os(iOS)
    @MainActor
    final class BackgroundTaskAssertion {
        private var identifier: UIBackgroundTaskIdentifier = .invalid

        private init() {}

        static func begin(name: String) -> BackgroundTaskAssertion {
            let assertion = BackgroundTaskAssertion()
            assertion.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak assertion] in
                Logger.log("Background task '\(name)' expired before completion", level: .info)
                assertion?.end()
            }
            return assertion
        }

        /// Begins an assertion before returning, for use in an app lifecycle notification
        /// handler. Hopping to the main actor first would let the handler return with nothing
        /// held, and the app could be suspended before the hop happens.
        ///
        /// Only call this once the app is running: `UIApplication.shared` may not exist yet
        /// during `App.init()`, where the SDK is usually configured.
        ///
        /// - Returns: `nil` when called off the main thread, where it cannot be done
        ///   synchronously. Use ``begin(name:)`` then.
        nonisolated static func beginImmediately(name: String) -> BackgroundTaskAssertion? {
            guard Thread.isMainThread else { return nil }
            return MainActor.assumeIsolated { begin(name: name) }
        }

        func end() {
            guard identifier != .invalid else { return }
            let id = identifier
            identifier = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }
#else
    final class BackgroundTaskAssertion: Sendable {
        private init() {}

        static func begin(name _: String) async -> BackgroundTaskAssertion {
            BackgroundTaskAssertion()
        }

        static func beginImmediately(name _: String) -> BackgroundTaskAssertion? {
            BackgroundTaskAssertion()
        }

        func end() async {}
    }
#endif
