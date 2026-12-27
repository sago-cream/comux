import XCTest
@testable import Comux

final class FormatTests: XCTestCase {
    func testISO8601ParsingSupportsWholeSecondsAndFractionalSecondsWithOffsets() throws {
        let epoch: TimeInterval = 1_793_793_600
        let cases: [(String, TimeInterval)] = [
            ("2026-11-04T12:00:00Z", 0),
            ("2026-11-04T12:00:00.1Z", 0.1),
            ("2026-11-04T12:00:00.123456Z", 0.123456),
            ("2026-11-04T20:00:00+08:00", 0),
            ("2026-11-04T20:00:00.123+08:00", 0.123),
            ("2026-11-04T04:00:00-08:00", 0),
        ]

        for (value, fraction) in cases {
            let date = try XCTUnwrap(parseISO8601Date(value), value)
            XCTAssertEqual(date.timeIntervalSince1970, epoch + fraction, accuracy: 0.001, value)
        }
    }

    func testInvalidISO8601DatesKeepUnavailableCountdownFallback() {
        for value in ["", "invalid", "2026-11-04"] {
            XCTAssertNil(parseISO8601Date(value), value)
            XCTAssertEqual(formatCountdown(value), "n/a")
        }
    }

    func testUnavailableUsageWindowShowsNoSeatText() {
        let window = UsageWindow(
            available: false,
            label: "Weekly window",
            usedMinutes: 0,
            limitMinutes: 0,
            usedPercentage: 0,
            resetsAt: ""
        )

        XCTAssertEqual(percentageText(for: window), "No seat")
        XCTAssertEqual(resetPaceText(for: window), "No usage access")
    }

    func testExhaustedUsageWindowShowsUsedUpPaceText() {
        let resetDate = Date().addingTimeInterval(7 * 24 * 60 * 60)
        let window = UsageWindow(
            available: true,
            label: "Weekly window",
            usedMinutes: 120,
            limitMinutes: 100,
            usedPercentage: 120,
            resetsAt: ISO8601DateFormatter().string(from: resetDate)
        )

        XCTAssertEqual(percentageText(for: window), "0%")
        XCTAssertTrue(resetPaceText(for: window).hasPrefix("Used up • Resets in "))
        XCTAssertFalse(resetPaceText(for: window).contains("-100%"))
    }

    func testUsageHeadlineCombinesRemainingWithCurrentMinusExpected() {
        let now = ISO8601DateFormatter().date(from: "2026-07-18T00:00:00Z")!
        let window = UsageWindow(
            id: "weekly",
            scope: .longHorizon,
            durationSeconds: 7 * 24 * 60 * 60,
            available: true,
            label: "Weekly window",
            usedMinutes: 20,
            limitMinutes: 100,
            usedPercentage: 20,
            resetsAt: "2026-07-23T00:00:00Z"
        )

        XCTAssertEqual(usageHeadlineText(for: window, now: now), "80% (+9%)")
    }

    func testFreshUsageWindowOmitsVarianceAndShowsFreshResetState() {
        let now = ISO8601DateFormatter().date(from: "2026-07-18T00:00:00Z")!
        let window = UsageWindow(
            id: "weekly",
            scope: .longHorizon,
            durationSeconds: 7 * 24 * 60 * 60,
            available: true,
            label: "Weekly window",
            usedMinutes: 0,
            limitMinutes: 100,
            usedPercentage: 0,
            resetsAt: "2026-07-17T00:00:00Z"
        )

        XCTAssertEqual(usageHeadlineText(for: window, now: now), "100%")
        XCTAssertEqual(usageWindowResetText(for: window, now: now), "Fresh")
    }

    func testFullUsageWindowOmitsVarianceBeforeItsReset() {
        let now = ISO8601DateFormatter().date(from: "2026-07-18T00:00:00Z")!
        let window = UsageWindow(
            id: "weekly",
            scope: .longHorizon,
            durationSeconds: 7 * 24 * 60 * 60,
            available: true,
            label: "Weekly window",
            usedMinutes: 0,
            limitMinutes: 100,
            usedPercentage: 0,
            resetsAt: "2026-07-24T00:00:00Z"
        )

        XCTAssertEqual(usageHeadlineText(for: window, now: now), "100%")
        XCTAssertEqual(usageWindowResetText(for: window, now: now), "Resets in 6d 0h")
    }

    func testResetCreditsSplitCountFromNextExpiry() {
        let now = ISO8601DateFormatter().date(from: "2026-07-18T00:00:00Z")!
        let resetCredits = CodexResetCredits(
            availableCount: 2,
            nextExpiresAt: "2026-07-20T03:00:00Z",
            updatedAt: "2026-07-18T00:00:00Z"
        )

        XCTAssertEqual(resetCreditsCountText(for: resetCredits), "2 resets available")
        XCTAssertEqual(
            resetCreditsExpiryText(for: resetCredits, now: now),
            "Next reset expires in 2d 3h"
        )
        XCTAssertEqual(resetCreditsCountText(for: nil), "Resets unavailable")
        XCTAssertEqual(
            resetCreditsCountText(
                for: CodexResetCredits(
                    availableCount: 0,
                    nextExpiresAt: nil,
                    updatedAt: now.ISO8601Format()
                )
            ),
            "No resets available"
        )
        XCTAssertNil(resetCreditsExpiryText(for: nil, now: now))
    }

    func testThirtyDayUsageWindowAlignsPaceWithMonthlyReset() {
        let resetDate = Date().addingTimeInterval(24 * 24 * 60 * 60)
        let window = UsageWindow(
            available: true,
            label: "30-day window",
            usedMinutes: 8_640,
            limitMinutes: 43_200,
            usedPercentage: 20,
            resetsAt: ISO8601DateFormatter().string(from: resetDate)
        )

        XCTAssertEqual(displayWindowLabel(for: window), "30d")
        XCTAssertEqual(percentageText(for: window), "80%")
        XCTAssertEqual(currentExpectationDelta(for: window), 0)
    }

    func testPrimaryWindowExhaustionHidesShortHorizonLockCountdown() {
        let account = AccountSnapshot(
            accountId: "used-up",
            label: "Used Up",
            email: "used-up@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: true,
            lastSyncedAt: "2026-06-15T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 100,
                limitMinutes: 100,
                usedPercentage: 100,
                resetsAt: "2099-06-22T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 100,
                limitMinutes: 100,
                usedPercentage: 100,
                resetsAt: "2099-06-15T05:00:00Z"
            )
        )

        XCTAssertFalse(shouldShowShortHorizonLock(for: account))
        XCTAssertTrue(isAccountUsageLocked(account))
    }

    func testShortHorizonLockStillShowsWhenPrimaryUsageRemains() {
        let account = AccountSnapshot(
            accountId: "session-locked",
            label: "Short Window Locked",
            email: "session-locked@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: true,
            lastSyncedAt: "2026-06-15T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 40,
                limitMinutes: 100,
                usedPercentage: 40,
                resetsAt: "2099-06-22T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 100,
                limitMinutes: 100,
                usedPercentage: 100,
                resetsAt: "2099-06-15T05:00:00Z"
            )
        )

        XCTAssertTrue(shouldShowShortHorizonLock(for: account))
        XCTAssertTrue(isAccountUsageLocked(account))
    }

    func testAccountLockIgnoresUnavailableAndResetFiveHourWindows() {
        for (available, usedPercent, resetAt) in [
            (true, 75.0, "2099-06-15T05:00:00Z"),
            (false, 100.0, "2099-06-15T05:00:00Z"),
            (true, 100.0, "2000-06-15T05:00:00Z"),
        ] {
            let account = AccountSnapshot(
                accountId: "account", label: "Account", email: "account@example.com",
                workspaceId: nil, workspaceLabel: "Personal", plan: "Codex Pro",
                source: "test", systemAuthProfileId: nil, isCurrentSystemAccount: false,
                lastSyncedAt: "2026-06-15T00:00:00Z",
                weeklyWindow: UsageWindow(
                    available: true, label: "Weekly window", usedMinutes: 40,
                    limitMinutes: 100, usedPercentage: 40, resetsAt: "2099-06-22T00:00:00Z"
                ),
                rollingWindow: UsageWindow(
                    available: available, label: "Rolling 5-hour window", usedMinutes: Int(usedPercent),
                    limitMinutes: 100, usedPercentage: usedPercent, resetsAt: resetAt
                )
            )

            XCTAssertFalse(isAccountUsageLocked(account))
            XCTAssertFalse(shouldShowShortHorizonLock(for: account))
        }
    }

    func testMenuBarUsageTextAutomaticallyUsesFiveHourWindowWhenPresent() {
        let topAccount = AccountSnapshot(
            accountId: "top",
            label: "Top",
            email: "top@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: true,
            lastSyncedAt: "2026-06-12T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 70,
                limitMinutes: 100,
                usedPercentage: 70,
                resetsAt: "2099-06-19T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 35,
                limitMinutes: 100,
                usedPercentage: 35,
                resetsAt: "2099-06-12T05:00:00Z"
            )
        )
        let lowerRankedAccount = AccountSnapshot(
            accountId: "lower",
            label: "Lower",
            email: "lower@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: false,
            lastSyncedAt: "2026-06-12T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 80,
                limitMinutes: 100,
                usedPercentage: 80,
                resetsAt: "2099-06-18T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 10,
                limitMinutes: 100,
                usedPercentage: 10,
                resetsAt: "2099-06-12T05:00:00Z"
            )
        )

        let accounts = [lowerRankedAccount, topAccount]
        XCTAssertEqual(menuBarUsageText(from: accounts), "65% (-35%)")
        XCTAssertEqual(menuBarUsageText(from: accounts, period: .weekly), "30% (-70%)")
        XCTAssertEqual(menuBarUsageText(from: accounts, period: .fiveHours), "65% (-35%)")
    }

    func testMenuBarUsageTextFallsBackToWeeklyWhenFiveHourWindowIsMissing() {
        let weekly = UsageWindow(
            id: "weekly",
            scope: .longHorizon,
            durationSeconds: 7 * 24 * 60 * 60,
            available: true,
            label: "Weekly window",
            usedMinutes: 25,
            limitMinutes: 100,
            usedPercentage: 25,
            resetsAt: "2099-06-19T00:00:00Z"
        )
        let account = AccountSnapshot(
            accountId: "weekly-only",
            label: "Weekly Only",
            email: "weekly@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: true,
            lastSyncedAt: "2026-06-12T00:00:00Z",
            usageWindows: [weekly]
        )

        XCTAssertEqual(menuBarUsageText(from: [account]), "75% (-25%)")
        XCTAssertFalse(shouldShowShortHorizonLock(for: account))
    }

    func testMenuBarUsageTextPrefersCurrentSystemPrimaryWindow() {
        let staleTopRankedAccount = AccountSnapshot(
            accountId: "stale",
            label: "Stale",
            email: "stale@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: false,
            lastSyncedAt: "2026-06-12T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 10,
                limitMinutes: 100,
                usedPercentage: 10,
                resetsAt: "2099-06-19T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 100,
                limitMinutes: 100,
                usedPercentage: 100,
                resetsAt: "2026-06-12T05:00:00Z"
            )
        )
        let currentAccount = AccountSnapshot(
            accountId: "current",
            label: "Current",
            email: "current@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: true,
            lastSyncedAt: "2026-06-13T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 40,
                limitMinutes: 100,
                usedPercentage: 40,
                resetsAt: "2099-06-19T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 72,
                limitMinutes: 100,
                usedPercentage: 72,
                resetsAt: "2099-06-12T05:00:00Z"
            )
        )

        XCTAssertEqual(menuBarUsageText(from: [staleTopRankedAccount, currentAccount]), "28% (-72%)")
    }

    func testMenuBarUsageTextHidesWhenNoAccountIsCurrent() {
        let loggedOutAccount = AccountSnapshot(
            accountId: "logged-out",
            label: "Logged Out",
            email: "logged-out@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: false,
            lastSyncedAt: "2026-06-13T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 40,
                limitMinutes: 100,
                usedPercentage: 40,
                resetsAt: "2099-06-19T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 25,
                limitMinutes: 100,
                usedPercentage: 25,
                resetsAt: "2099-06-12T05:00:00Z"
            )
        )
        let historicalAccount = AccountSnapshot(
            accountId: "historical",
            label: "Historical",
            email: "historical@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: nil,
            lastSyncedAt: "2026-06-12T00:00:00Z",
            weeklyWindow: UsageWindow(
                available: true,
                label: "Weekly window",
                usedMinutes: 10,
                limitMinutes: 100,
                usedPercentage: 10,
                resetsAt: "2099-06-19T00:00:00Z"
            ),
            rollingWindow: UsageWindow(
                available: true,
                label: "Rolling 5-hour window",
                usedMinutes: 5,
                limitMinutes: 100,
                usedPercentage: 5,
                resetsAt: "2099-06-12T05:00:00Z"
            )
        )

        XCTAssertNil(menuBarUsageText(from: [loggedOutAccount, historicalAccount]))
    }
}

final class HeadroomFormatTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 0)

    private func account(
        _ id: String, used: Double, reset: String = "", plan: String = "team", available: Bool = true
    ) -> AccountSnapshot {
        let window = UsageWindow(
            id: "weekly", scope: .longHorizon, durationSeconds: 100, available: available,
            label: "Weekly", usedMinutes: 0, limitMinutes: 100, usedPercentage: used, resetsAt: reset
        )
        return AccountSnapshot(
            accountId: id, label: id, email: "\(id)@example.invalid", workspaceId: nil,
            workspaceLabel: "Dev", plan: plan, source: "test", systemAuthProfileId: nil,
            isCurrentSystemAccount: false, lastSyncedAt: "", usageWindows: [window], resetCredits: nil
        )
    }

    func testResetBetweenComparatorReadsUsesUpdatedTime() {
        let rows = [
            account("soon", used: 100, reset: "1970-01-01T00:00:01Z"),
            account("later", used: 50, reset: "1970-01-01T00:00:50Z"),
        ]
        var reads = 0
        func tick() -> Date {
            reads += 1
            return now.addingTimeInterval(reads == 1 ? 0 : 1)
        }
        let sorted = sortedAccountsByHeadroom(rows, clock: tick) { $0.label }
        XCTAssertEqual(sorted.map(\.label), ["soon", "later"])
        XCTAssertEqual(reads, 2)
    }

    func testHeadroomUsesOneResetBoundaryAndPrioritizesFullPaidAndNonemptyRows() {
        let rows = [
            account("empty", used: .greatestFiniteMagnitude),
            account("behind", used: 99, reset: "1970-01-01T00:01:40Z"),
            account("personal", used: 100, reset: "1969-12-31T23:59:59Z", plan: "Plus"),
            account("paid", used: 0, reset: "1970-01-01T00:01:40Z"),
            account("reset", used: 100, reset: "1970-01-01T00:00:00Z"),
        ]
        let sorted = sortedAccountsByHeadroom(rows, clock: { now }) { _ in
            XCTFail("No name tie-break needed")
            return ""
        }
        XCTAssertEqual(sorted.map(\.label), ["reset", "paid", "personal", "behind", "empty"])
    }

    func testHeadroomBreaksDeltaTiesByRemainingThenValidEarlierReset() {
        let rows = [
            account("invalid", used: 60, reset: "bad"),
            account("later", used: 60, reset: "1970-01-01T00:00:30Z", available: false),
            account("earlier", used: 60, reset: "1970-01-01T00:00:10Z", available: false),
            account("higher", used: 40, reset: "1970-01-01T00:00:20Z"),
            account("ahead", used: 50),
        ]
        let sorted = sortedAccountsByHeadroom(rows, clock: { now }) { $0.label }
        XCTAssertEqual(sorted.map(\.label), ["ahead", "higher", "earlier", "later", "invalid"])
    }

    func testHeadroomKeepsStableNameTiesAndResolvesEachNameOnce() {
        let rows = (0..<2000).map { account(String($0), used: 30) }
        var calls = 0
        let sorted = sortedAccountsByHeadroom(rows, clock: { now }) { row in
            calls += 1
            return row.label == "1999" ? "Alpha" : (row.label == "0" ? "beta" : "Beta")
        }
        XCTAssertEqual(calls, rows.count)
        XCTAssertEqual(sorted.map(\.label), ["1999"] + rows.dropLast().map(\.label))
    }

    func testHeadroomHandlesEmptyAndSingleRows() {
        let row = account("only", used: 0)
        for rows in [[], [row]] {
            let sorted = sortedAccountsByHeadroom(rows, clock: { now }) { _ in
                XCTFail("No comparison needed")
                return ""
            }
            XCTAssertEqual(sorted.map(\.label), rows.map(\.label))
        }
    }
}
