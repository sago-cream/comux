import XCTest
@testable import Comux

final class ModelTests: XCTestCase {
    func testOfflineResetAdvancesToNextAvailableWindow() throws {
        func window(_ time: String, available: Bool = true, id: String = "legacy-weekly") -> UsageWindow {
            UsageWindow(id: id, durationSeconds: 604800, available: available, label: "30-day window",
                        usedMinutes: 1, limitMinutes: 1, usedPercentage: 100, resetsAt: time)
        }
        let first = window("2026-07-01T00:00:00Z")
        let second = window("2026-07-02T00:00:00Z")
        let windows = [second, window("invalid"), first, window("2026-07-01T01:00:00Z", available: false)]
        let start = try XCTUnwrap(parseISO8601Date(first.resetsAt))
        let end = try XCTUnwrap(parseISO8601Date(second.resetsAt))
        XCTAssertEqual(nextUsageReset(windows, after: start.addingTimeInterval(-1)), start)
        XCTAssertEqual(nextUsageReset(windows, after: start), end)
        XCTAssertNil(nextUsageReset(windows, after: end))
        XCTAssertEqual(first.durationSeconds, 30 * 86400)
        XCTAssertEqual(window("", id: "server").durationSeconds, 604800)
    }

    func testLegacySnapshotDecodesIntoGenericUsageWindows() throws {
        let data = Data(
            """
            {
              "accountId": "person@example.com::personal",
              "label": "Person",
              "email": "person@example.com",
              "workspaceLabel": "Personal",
              "plan": "Codex Pro",
              "source": "test",
              "lastSyncedAt": "2026-07-18T00:00:00Z",
              "weeklyWindow": {
                "available": true,
                "label": "Weekly window",
                "usedMinutes": 10,
                "limitMinutes": 100,
                "usedPercentage": 10,
                "resetsAt": "2026-07-25T00:00:00Z"
              },
              "rollingWindow": {
                "available": false,
                "label": "Rolling 5-hour window",
                "usedMinutes": 0,
                "limitMinutes": 0,
                "usedPercentage": 0,
                "resetsAt": ""
              }
            }
            """.utf8
        )

        let snapshot = try JSONDecoder().decode(AccountSnapshot.self, from: data)

        XCTAssertEqual(snapshot.accountId, "person@example.com::personal")
        XCTAssertEqual(snapshot.usageWindows.count, 2)
        XCTAssertEqual(snapshot.longHorizonWindow?.id, "legacy-weekly")
        XCTAssertEqual(snapshot.longHorizonWindow?.durationSeconds, 7 * 24 * 60 * 60)
        XCTAssertEqual(snapshot.shortHorizonWindow?.id, "legacy-rolling")
    }

    func testGenericSnapshotRoundTripPreservesServerWindows() throws {
        let shortWindow = UsageWindow(
            id: "primary",
            scope: .shortHorizon,
            durationSeconds: 3 * 60 * 60,
            available: true,
            label: "3-hour window",
            usedMinutes: 30,
            limitMinutes: 180,
            usedPercentage: 16.7,
            resetsAt: "2026-07-18T03:00:00Z"
        )
        let longWindow = UsageWindow(
            id: "secondary",
            scope: .longHorizon,
            durationSeconds: 30 * 24 * 60 * 60,
            available: true,
            label: "30-day window",
            usedMinutes: 100,
            limitMinutes: 1_000,
            usedPercentage: 10,
            resetsAt: "2026-08-17T00:00:00Z"
        )
        let snapshot = AccountSnapshot(
            accountId: "person@example.com::personal",
            label: "Person",
            email: "person@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: true,
            lastSyncedAt: "2026-07-18T00:00:00Z",
            usageWindows: [shortWindow, longWindow],
            resetCredits: CodexResetCredits(
                availableCount: 2,
                nextExpiresAt: nil,
                updatedAt: "2026-07-18T00:00:00Z"
            )
        )

        let decoded = try JSONDecoder().decode(
            AccountSnapshot.self,
            from: JSONEncoder().encode(snapshot)
        )

        XCTAssertEqual(decoded.usageWindows, [shortWindow, longWindow])
        XCTAssertEqual(decoded.primaryUsageWindow.id, "secondary")
        XCTAssertEqual(decoded.accountId, snapshot.accountId)
        XCTAssertEqual(resetCreditsCountText(for: decoded.resetCredits), "2 resets available")
    }

    func testFiveHourWindowUsesDurationThenAnExactLabelToken() {
        func window(_ label: String, hours: Int? = nil) -> UsageWindow {
            UsageWindow(
                durationSeconds: hours.map { $0 * 3600 },
                available: true, label: label, usedMinutes: 0, limitMinutes: 100,
                usedPercentage: 0, resetsAt: ""
            )
        }

        let longer = [window("15-hour window"), window("25h"), window("1.5h")]
        for item in longer {
            XCTAssertNil(windowDuration(for: item), item.label)
            XCTAssertEqual(displayWindowLabel(for: item), item.label)
        }
        for valid in [window("Rolling 5-hour window"), window("5H"), window("Primary", hours: 5)] {
            let snapshot = AccountSnapshot(
                accountId: "account", label: "Account", email: "person@example.com",
                workspaceId: nil, workspaceLabel: "", plan: "Codex Pro", source: "test",
                systemAuthProfileId: nil, isCurrentSystemAccount: true, lastSyncedAt: "",
                usageWindows: longer + [window("5h", hours: 15), valid]
            )
            XCTAssertEqual(snapshot.fiveHourWindow, valid)
            XCTAssertEqual(windowDuration(for: valid), 18_000)
            XCTAssertEqual(displayWindowLabel(for: valid), "5h")
        }
    }

    func testPrimaryWindowPrefersAvailableLongHorizon() {
        let availableWeekly = UsageWindow(
            id: "weekly",
            scope: .longHorizon,
            durationSeconds: 7 * 24 * 60 * 60,
            available: true,
            label: "Weekly window",
            usedMinutes: 10,
            limitMinutes: 100,
            usedPercentage: 10,
            resetsAt: "2026-07-25T00:00:00Z"
        )
        let unavailableMonthly = UsageWindow(
            id: "monthly",
            scope: .longHorizon,
            durationSeconds: 30 * 24 * 60 * 60,
            available: false,
            label: "30-day window",
            usedMinutes: 0,
            limitMinutes: 0,
            usedPercentage: 0,
            resetsAt: ""
        )
        let snapshot = AccountSnapshot(
            accountId: "person@example.com::personal",
            label: "Person",
            email: "person@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            plan: "Codex Pro",
            source: "test",
            systemAuthProfileId: nil,
            isCurrentSystemAccount: true,
            lastSyncedAt: "2026-07-18T00:00:00Z",
            usageWindows: [unavailableMonthly, availableWeekly]
        )

        XCTAssertEqual(snapshot.primaryUsageWindow.id, "weekly")
    }
}
