import Foundation
import XCTest
@testable import Comux

final class RefreshInteractionTests: XCTestCase {
    @MainActor
    private func fixture(_ body: @MainActor (DurableStoreCoordinator, URL, AccountSnapshot) async throws -> Void) async throws {
        let key = UUID().uuidString
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer {
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: home)
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let auth = home.appendingPathComponent("auth.json")
        try Data(#"{"tokens":{"access_token":"fixture","account_id":"org-a"}}"#.utf8).write(to: auth)
        let store = DurableStoreCoordinator(paths: ComuxPaths(home: home), defaults: defaults)
        let system = AccountSnapshot(accountId: "a@example.test::org-a", label: "System", email: "a@example.test",
            workspaceId: "org-a", workspaceLabel: "A", plan: "Team", source: "live system auth",
            systemAuthProfileId: "a", isCurrentSystemAccount: true, lastSyncedAt: "",
            usageWindows: [UsageWindow(available: true, label: "Weekly", usedMinutes: 20, limitMinutes: 100,
                                       usedPercentage: 20, resetsAt: "")])
        try await body(store, auth, system)
    }

    @MainActor
    func testMatchingCookieCannotReplaceCurrentUsageEvenWhenItFinishesLast() async throws {
        try await fixture { store, auth, system in
            let config = AccountConfig(id: "local", label: "Cookie", email: system.email, workspaceLabel: "A",
                plan: "Team", color: "", chatGPTCookie: "fixture", source: nil, sessionEndpoint: nil,
                usageEndpoint: nil, accountHeader: "org-a")
            let empty = CachePayload(meta: CacheMeta(source: "fixture"), accounts: [])
            try store.saveCacheAndConfig(cache: empty, config: PulseConfig(pollIntervalSeconds: 300,
                accounts: [config]), event: "fixture")
            weak var active: PulseCoordinator?
            var systemRequests = 0
            let coordinator = PulseCoordinator(durableStore: store, authURL: auth, systemFetch: { _ in
                systemRequests += 1
                return [system]
            }, cookieFetch: { _ in
                // System usage must already be durable while cookie work is outstanding.
                XCTAssertEqual(try store.loadCache(fallback: empty).accounts.first?.source, system.source)
                // Simulate the next polling tick before this request completes.
                await active?.syncNow()
                XCTAssertEqual(systemRequests, 2)
                return AccountSnapshot(accountId: system.accountId, label: "Cookie", email: system.email,
                    workspaceId: "org-a", workspaceLabel: "A", plan: "Team", source: "native cookie sync",
                    systemAuthProfileId: nil, isCurrentSystemAccount: false, lastSyncedAt: "",
                    usageWindows: [UsageWindow(available: true, label: "Weekly", usedMinutes: 99,
                                               limitMinutes: 100, usedPercentage: 99, resetsAt: "")])
            })
            active = coordinator
            await coordinator.syncNow()
            await coordinator.cookieTask?.value
            XCTAssertEqual(try store.loadConfig(fallback: .default).accounts.first?.snapshotKey, system.accountId)
            let current = try XCTUnwrap(coordinator.cache.accounts.first)
            XCTAssertEqual(current.isCurrentSystemAccount, true)
            XCTAssertEqual(current.primaryUsageWindow.usedPercentage, 20)
            XCTAssertEqual(coordinator.cache.accounts.count, 1)
        }
    }

    @MainActor
    func testLogoutDuringSystemFetchDiscardsLateReplyBeforeSaving() async throws {
        try await fixture { store, auth, system in
            let empty = CachePayload(meta: CacheMeta(source: "fixture"), accounts: [])
            let coordinator = PulseCoordinator(durableStore: store, authURL: auth, systemFetch: { _ in
                try FileManager.default.removeItem(at: auth)
                await Task.yield()
                return [system]
            })
            await coordinator.syncNow()
            XCTAssertFalse(FileManager.default.fileExists(atPath: auth.path))
            XCTAssertTrue(coordinator.cache.accounts.isEmpty)
            XCTAssertTrue(try store.loadCache(fallback: empty).accounts.isEmpty)
        }
    }

    @MainActor
    func testPassiveRefreshDuringThrottleDoesNotRetryOrSelectStaleAccount() async throws {
        try await fixture { store, auth, system in
            let cached = CachePayload(meta: CacheMeta(source: "fixture"), accounts: [system])
            try store.saveCache(cached, event: "fixture")
            try Data(#"{"tokens":{"access_token":"fixture-b","account_id":"org-b"}}"#.utf8).write(to: auth)
            var requests = 0
            let coordinator = PulseCoordinator(durableStore: store, authURL: auth, systemFetch: { _ in
                requests += 1
                throw RefreshThrottle(until: Date().addingTimeInterval(300))
            })
            await coordinator.syncNow()
            await coordinator.syncNow()
            XCTAssertEqual(requests, 1)
            let reloaded = try store.loadCache(fallback: cached)
            XCTAssertEqual(reloaded.accounts.map(\.accountId), [system.accountId])
            XCTAssertEqual(reloaded.accounts.first?.isCurrentSystemAccount, false)
        }
    }
}
