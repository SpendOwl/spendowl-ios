//
//  HistoryRescanTests.swift
//  SpendOwl
//
//  Copyright (c) 2024-2026 SpendOwl. All rights reserved.
//  Licensed under the MIT License.
//

@testable import SpendOwl
import XCTest

/// Covers what makes the SDK look at the transaction history again within a session.
///
/// `Transaction.all` is empty in a unit-test host, so these verify the trigger, the
/// one-pass-at-a-time guarantee and the dedup a rescan relies on, not StoreKit itself.
@available(iOS 15.0, macOS 12.0, *)
final class HistoryRescanTests: XCTestCase {
    private let trigger = Notification.Name("HistoryRescanTests.trigger")

    override func setUp() {
        super.setUp()
        Defaults.shared.reset()
    }

    override func tearDown() {
        Defaults.shared.reset()
        super.tearDown()
    }

    // MARK: - CoalescingTask

    func testRequestsDuringAPassCostOneExtraPass() async {
        let task = CoalescingTask()
        let probe = PassProbe()
        let pass: @Sendable () async -> Void = { await probe.run() }

        task.request(pass)
        await probe.waitForPasses(started: 1)
        for _ in 0 ..< 5 {
            task.request(pass)
        }
        await probe.releaseOne()
        await probe.waitForPasses(started: 2)
        await probe.releaseOne()
        await probe.waitForPasses(finished: 2)
        await settle()

        let started = await probe.started
        let maxConcurrent = await probe.maxConcurrent
        XCTAssertEqual(started, 2, "five requests during a pass must be served by one more")
        XCTAssertEqual(maxConcurrent, 1, "passes must never overlap")
    }

    /// The background-task assertion is released when this run ends, so it must outlast the
    /// extra pass and not just the one in flight when the request was made.
    func testReturnedRunFinishesAfterTheExtraPass() async {
        let task = CoalescingTask()
        let probe = PassProbe()

        task.request { await probe.run() }
        await probe.waitForPasses(started: 1)
        let run = task.request { await probe.run() }
        await probe.releaseOne()
        await probe.releaseOne()
        await run.value

        let finished = await probe.finished
        XCTAssertEqual(finished, 2)
    }

    func testRequestAfterAPassRunsAgain() async {
        let task = CoalescingTask()
        let probe = PassProbe()

        for expected in 1 ... 3 {
            task.request { await probe.run() }
            await probe.waitForPasses(started: expected)
            await probe.releaseOne()
            await probe.waitForPasses(finished: expected)
            await settle()
        }
    }

    func testCancelDropsThePendingRerunAndAllowsARestart() async {
        let task = CoalescingTask()
        let old = PassProbe()
        let new = PassProbe()

        task.request { await old.run() }
        await old.waitForPasses(started: 1)
        task.request { await old.run() }
        task.cancel()

        // Started while the cancelled pass is still winding down, which must not end it.
        task.request { await new.run() }
        await new.waitForPasses(started: 1)
        await old.releaseOne()
        await old.waitForPasses(finished: 1)
        await settle()

        task.request { await new.run() }
        await new.releaseOne()
        await new.waitForPasses(started: 2)
        await new.releaseOne()

        let oldPasses = await old.started
        XCTAssertEqual(oldPasses, 1, "a rerun requested before cancel must not happen")
    }

    // MARK: - AppLifecycleObserver

    func testObserverStopsAndRestarts() {
        let center = NotificationCenter()
        let observer = AppLifecycleObserver(center: center, names: [trigger])
        let count = Counter()

        observer.start { count.increment() }
        observer.start { count.increment() } // must not register twice
        center.post(name: trigger, object: nil)
        XCTAssertEqual(count.value, 1)

        observer.stop()
        center.post(name: trigger, object: nil)
        XCTAssertEqual(count.value, 1, "no events after stop")

        observer.start { count.increment() }
        center.post(name: trigger, object: nil)
        XCTAssertEqual(count.value, 2)
    }

    // MARK: - PurchaseTracker

    /// The reported bug: nothing looked for purchases again until the next launch.
    func testLifecycleEventTriggersAPassUntilStopped() async {
        let center = NotificationCenter()
        let tracker = makeTracker(lifecycle: AppLifecycleObserver(center: center, names: [trigger]))
        tracker.startObserving()
        await settle() // let the launch pass finish with nothing to send

        XCTAssertTrue(tracker.enqueueForTesting(transactionId: "tx-1"))
        await settle()
        XCTAssertEqual(tracker.pendingCountForTesting, 1, "nothing may be sent without a trigger")

        center.post(name: trigger, object: nil)
        let sent = await eventually { tracker.pendingCountForTesting == 0 }
        XCTAssertTrue(sent, "a lifecycle event must run a pass in the same session")
        XCTAssertEqual(Defaults.shared.sentTransactionIds, ["tx-1"])

        tracker.stopObserving()
        XCTAssertTrue(tracker.enqueueForTesting(transactionId: "tx-2"))
        center.post(name: trigger, object: nil)
        await settle()
        XCTAssertEqual(tracker.pendingCountForTesting, 1, "a stopped tracker must ignore lifecycle events")
    }

    /// A send already in flight when the app is backgrounded may still fail. Asking to send
    /// meanwhile must wait for it and try again, not return because one is running.
    func testSendRequestedDuringAFailingSendIsRetried() async {
        FailingFirstProtocol.reset()
        let tracker = makeTracker(protocolClass: FailingFirstProtocol.self)
        XCTAssertTrue(tracker.enqueueForTesting(transactionId: "tx-1"))

        let inFlight = Task { await tracker.flushForTesting() }
        let started = await eventually { FailingFirstProtocol.requests.value == 1 }
        XCTAssertTrue(started, "precondition: the first send is in flight")
        await tracker.flushForTesting()

        XCTAssertEqual(tracker.pendingCountForTesting, 0, "the event must have been sent on return")
        XCTAssertEqual(FailingFirstProtocol.requests.value, 2)
        await inFlight.value
    }

    /// A history longer than the persisted cap would otherwise be partly re-sent by every
    /// rescan, each one evicting the ids the next would then send again.
    func testIdEvictedFromTheSentListIsNotResentInTheSameSession() {
        let tracker = makeTracker()
        tracker.markSentForTesting((0 ... 1000).map { "tx-\($0)" })
        XCTAssertFalse(Defaults.shared.sentTransactionIds.contains("tx-0"), "precondition: evicted by the cap")

        XCTAssertFalse(tracker.enqueueForTesting(transactionId: "tx-0"))
    }

    // MARK: - Helpers

    private func makeTracker(
        lifecycle: AppLifecycleObserver = AppLifecycleObserver(),
        protocolClass: AnyClass = AcceptingEventsProtocol.self
    ) -> PurchaseTracker {
        let configuration = SpendOwlConfiguration(
            apiKey: "test",
            // swiftlint:disable:next force_unwrapping
            baseURL: URL(string: "http://\(AcceptingEventsProtocol.host)/api")!,
            timeoutInterval: 1,
            maxRetries: 1
        )
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [protocolClass]
        let client = APIClient(configuration: configuration, sessionConfiguration: session)
        return PurchaseTracker(apiClient: client, lifecycle: lifecycle)
    }

    /// Gives work that should *not* happen a chance to happen.
    private func settle() async {
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0 ..< 250 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }
}

/// An operation whose passes block until released, recording how many ran and overlapped.
private actor PassProbe {
    private(set) var started = 0
    private(set) var finished = 0
    private(set) var maxConcurrent = 0
    private var permits = 0

    func run() async {
        started += 1
        maxConcurrent = max(maxConcurrent, started - finished)
        // `Task.sleep` returns at once when cancelled, so yield to keep the loop fair.
        while permits == 0 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            await Task.yield()
        }
        permits -= 1
        finished += 1
    }

    func releaseOne() {
        permits += 1
    }

    func waitForPasses(started: Int = 0, finished: Int = 0, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 2500 {
            if self.started >= started, self.finished >= finished { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("timed out: started \(self.started), finished \(self.finished)", file: file, line: line)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        count = 0
    }
}

/// Accepts every events request without a server.
private class AcceptingEventsProtocol: URLProtocol {
    static let host = "events.invalid"

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"received":1,"processed":1}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Fails the first request after a delay that leaves time to ask for another send, then
/// accepts the rest.
private final class FailingFirstProtocol: AcceptingEventsProtocol {
    static let requests = Counter()

    static func reset() {
        requests.reset()
    }

    override func startLoading() {
        Self.requests.increment()
        guard Self.requests.value == 1 else { return super.startLoading() }
        Thread.sleep(forTimeInterval: 0.3)
        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
    }
}
