import XCTest
@testable import Comux

final class RefreshRetryBackoffTests: XCTestCase {
    func testPersistentFailureRetriesBackOffToPeriodicRefreshCadence() {
        var backoff = RefreshRetryBackoff()
        XCTAssertEqual((0..<10).map { _ in backoff.takeDelay() },
                       [1, 2, 4, 8, 16, 32, 64, 120, 120, 120])
    }

    func testRecoveryRestoresFastSessionTransitionRetry() {
        var backoff = RefreshRetryBackoff()
        for _ in 0..<20 { _ = backoff.takeDelay() }
        backoff.reset()
        XCTAssertEqual(backoff.takeDelay(), 1)
        XCTAssertEqual(backoff.takeDelay(), 2)
    }
}

extension RefreshRetryBackoffTests {
    func testServerDelaySupportsSecondsAndHTTPDate() throws {
        let now = Date(timeIntervalSince1970: 0)
        for header in ["300", "Thu, 01 Jan 1970 00:05:00 GMT"] {
            let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://example.test")!,
                statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": header]))
            XCTAssertThrowsError(try RefreshThrottle.check(response, now: now)) { error in
                XCTAssertEqual((error as? RefreshThrottle)?.until, now.addingTimeInterval(300))
            }
        }
    }

    func testOfflineSwitchInvalidatesOnlyThePriorSeat() {
        let current = AccountSnapshot(accountId: "a@example.test::org-a", label: "A", email: "a@example.test",
            workspaceId: "org-a", workspaceLabel: "Team", plan: "Team", source: "live system auth",
            systemAuthProfileId: "a", isCurrentSystemAccount: true, lastSyncedAt: "", usageWindows: [])
        func matches(_ slot: String?, _ subject: String) -> Bool {
            SystemAuthIdentity(accessToken: "fixture", accountId: slot, email: current.email, name: nil,
                planType: nil, organizationTitles: [], subject: subject).matchesCurrent(current)
        }
        XCTAssertTrue(matches(nil, "a"))
        XCTAssertTrue(matches("org-a", "a"))
        XCTAssertFalse(matches("org-b", "a"))
        XCTAssertFalse(matches("org-a", "b"))
    }

    func testRemoteCooldownKeepsSiblingWorkspacesAvailable() {
        var cooldowns = WorkspaceCooldowns()
        let deadline = Date(timeIntervalSince1970: 300)
        cooldowns.deferRequests("org-a", until: deadline)
        XCTAssertFalse(cooldowns.allows("ORG-A", now: deadline.addingTimeInterval(-1)))
        XCTAssertTrue(cooldowns.allows("org-b", now: deadline.addingTimeInterval(-1)))
        XCTAssertTrue(cooldowns.allows("org-a", now: deadline))
    }
}
