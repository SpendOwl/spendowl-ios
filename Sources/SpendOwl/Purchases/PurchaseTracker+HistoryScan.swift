//
//  PurchaseTracker+HistoryScan.swift
//  SpendOwl
//
//  Copyright (c) 2024-2026 SpendOwl. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
import StoreKit

@available(iOS 15.0, macOS 12.0, *)
extension PurchaseTracker {
    /// One pass of the safety net: sends what is still queued, then scans the history.
    /// Sequential, so a failed send from earlier is retried before new events join it.
    func flushAndScanHistory() async {
        await sendEnqueuedEvents()
        await scanAllTransactions()
    }

    /// Number of new transactions to accumulate before flushing mid-scan. Keeps the
    /// persistent `EventQueue` (capped at 100) from overflowing on large histories.
    private static let scanFlushBatchSize = 50

    /// Scans `Transaction.all` as a safety net for missed purchases.
    ///
    /// `Transaction.all` returns more than `currentEntitlements` — it includes expired
    /// subscriptions and non-consumables the customer no longer owns — but it is **not**
    /// a complete history. A consumable disappears from it as soon as the app calls
    /// `finish()` on it, which apps typically do the moment they grant the content. So
    /// this scan recovers subscriptions and non-consumables reliably and finished
    /// consumables not at all. On iOS 18+ the host app can opt back in by setting
    /// `SKIncludeConsumableInAppPurchaseHistory`; ``ConsumableHistory`` logs a warning
    /// during development when it hasn't.
    ///
    /// Refunded/revoked entries are included but harmless: the SDK only sends the
    /// attribution↔transaction link, never price or revocation state (those arrive via
    /// App Store Server Notifications on the backend).
    ///
    /// New events are batched and flushed every ``scanFlushBatchSize`` transactions so
    /// the bounded `EventQueue` never overflows on long-lived customers; a final flush
    /// drains the remainder. Dedup makes re-reading history on every
    /// scan cheap and the backend is idempotent.
    private func scanAllTransactions() async {
        Logger.log("Scanning transaction history", level: .debug)
        var count = 0
        for await result in Transaction.all {
            guard !Task.isCancelled else { return }
            switch result {
            case let .verified(transaction):
                if enqueueTransaction(transaction) {
                    count += 1
                    // Flush periodically so a large backlog never overflows the queue.
                    if count.isMultiple(of: Self.scanFlushBatchSize) {
                        await sendEnqueuedEvents()
                    }
                }
            case let .unverified(_, error):
                Logger.log("Unverified transaction: \(error)", level: .error)
            }
        }
        if count > 0 {
            Logger.log("Scanned \(count) new transaction(s), sending batch", level: .debug)
            await sendEnqueuedEvents()
        }
    }
}
