//
//  AppLifecycleObserver.swift
//  SpendOwl
//
//  Copyright (c) 2024-2026 SpendOwl. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
#if canImport(UIKit) && os(iOS)
    import UIKit
#endif

/// Calls a handler whenever the app becomes active or enters the background.
///
/// These are the two moments a purchase the SDK was not told about is worth looking for:
///
/// - **Active**, rather than "will enter foreground", because a system sheet over the app
///   makes it inactive without sending it to the background. The app becoming active again
///   is the earliest sign that a payment sheet has closed.
///   The purchase may not be in the history yet at that point. StoreKit's confirmation alert
///   makes the app active once more when dismissed, by which time it is.
/// - **Background**, because it is the last chance to report a purchase before the app is
///   suspended, possibly for good.
///
/// On platforms other than iOS there is nothing to observe and the handler never runs.
final class AppLifecycleObserver: @unchecked Sendable {
    private let center: NotificationCenter
    private let names: [Notification.Name]
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default, names: [Notification.Name] = AppLifecycleObserver.defaultNames) {
        self.center = center
        self.names = names
    }

    deinit {
        tokens.forEach(center.removeObserver)
    }

    /// Starts observing. Does nothing if already started.
    func start(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard tokens.isEmpty else { return }
        tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in handler() }
        }
    }

    /// Stops observing. ``start(_:)`` can be called again afterwards.
    func stop() {
        lock.lock()
        defer { lock.unlock() }
        tokens.forEach(center.removeObserver)
        tokens = []
    }

    static var defaultNames: [Notification.Name] {
        #if canImport(UIKit) && os(iOS)
            [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification]
        #else
            []
        #endif
    }
}
