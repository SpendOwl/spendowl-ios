//
//  CoalescingTask.swift
//  SpendOwl
//
//  Copyright (c) 2024-2026 SpendOwl. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation

/// Runs an async operation one pass at a time, however often it is requested.
///
/// A request made while a pass is running is not dropped: the pass may already have read
/// past the state that prompted the request. It is remembered and served by one more pass
/// afterwards, so any number of requests during a pass cost a single extra one.
final class CoalescingTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var rerunRequested = false
    /// Identifies the current run, so that one winding down after ``cancel()`` cannot
    /// clear or extend a run started since.
    private var generation = 0

    /// Runs `operation` now, or once more after the pass in flight.
    ///
    /// The extra pass repeats the operation already running, so callers sharing an instance
    /// must always request the same work.
    ///
    /// - Returns: The run serving this request. It finishes after the extra pass, if any, so
    ///   awaiting it means the requested work is done and not merely the pass in flight.
    @discardableResult
    func request(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }

        if let task {
            rerunRequested = true
            return task
        }

        generation += 1
        let current = generation
        let run = Task { [weak self] in
            repeat {
                await operation()
            } while self?.shouldRunAgain(generation: current) ?? false
        }
        task = run
        return run
    }

    /// Cancels the pass in flight and forgets any requested rerun.
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        task?.cancel()
        task = nil
        rerunRequested = false
        generation += 1
    }

    /// Consumes a pending rerun, or marks the run finished. Deciding both under one lock
    /// means a request can never land between the last check and the run ending.
    private func shouldRunAgain(generation finished: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard finished == generation else { return false }
        if rerunRequested {
            rerunRequested = false
            return true
        }
        task = nil
        return false
    }
}
