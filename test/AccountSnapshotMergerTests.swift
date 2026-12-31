import XCTest
@testable import Comux

final class AccountSnapshotMergerTests: XCTestCase {
    func testPartialWorkspaceRefreshUpdatesCurrentUsageAndPreservesFailedWorkspaceHistory() async throws {
        let cachedCurrent = self.makeSnapshot(
            accountId: "person@example.com::personal-workspace",
            email: "person@example.com",
            workspaceId: "personal-workspace",
            workspaceLabel: "Personal",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1",
            weeklyUsedPercentage: 30
        )
        let cachedRemote = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1",
            weeklyUsedPercentage: 64
        )
        let refreshedCurrent = self.makeSnapshot(
            accountId: cachedCurrent.accountId,
            email: cachedCurrent.email,
            workspaceId: cachedCurrent.workspaceId,
            workspaceLabel: cachedCurrent.workspaceLabel,
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1",
            lastSyncedAt: "2026-05-28T01:00:00Z",
            weeklyUsedPercentage: 11
        )
        let remoteSnapshots: [AccountSnapshot] = try await BoundedConcurrency.mapSuccessful(
            [cachedRemote],
            limit: RefreshConcurrencyPolicy.maximumConcurrentFetches
        ) { _ in
            throw PulseError.invalidUsageResponse
        }

        let merged = AccountSnapshotMerger().merge(
            existing: CachePayload(meta: CacheMeta(source: "test"), accounts: [cachedCurrent, cachedRemote]),
            incoming: [refreshedCurrent] + remoteSnapshots,
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 2)
        let remote = try XCTUnwrap(merged.accounts.first(where: { $0.id == cachedRemote.id }))
        XCTAssertEqual(remote.usageWindows, cachedRemote.usageWindows)
        XCTAssertEqual(remote.lastSyncedAt, cachedRemote.lastSyncedAt)
        XCTAssertEqual(remote.workspaceId, cachedRemote.workspaceId)
        XCTAssertEqual(remote.isCurrentSystemAccount, false)
        let current = try XCTUnwrap(merged.accounts.first(where: { $0.isCurrentSystemAccount == true }))
        XCTAssertEqual(current.id, cachedCurrent.id)
        XCTAssertEqual(remainingPercentage(for: current.weeklyWindow), 89)
        XCTAssertEqual(current.lastSyncedAt, refreshedCurrent.lastSyncedAt)
    }

    func testTransientCookieOnlyRefreshPreservesCurrentSystemSeat() {
        let merger = AccountSnapshotMerger()
        let existingActive = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1"
        )
        let cookieSnapshot = self.makeSnapshot(
            accountId: "person@example.com::cookie-seat",
            email: "person@example.com",
            workspaceId: nil,
            workspaceLabel: "Cookie Seat",
            source: "native cookie sync",
            isCurrentSystemAccount: false
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [existingActive]
            ),
            incoming: [cookieSnapshot],
            systemStateWasRefreshed: false
        )

        XCTAssertEqual(merged.accounts.count, 2)
        XCTAssertEqual(
            merged.accounts.first(where: { $0.accountId == existingActive.accountId })?.isCurrentSystemAccount,
            true
        )
    }

    func testRefreshedEmptySystemStateClearsCurrentSystemSeat() {
        let merger = AccountSnapshotMerger()
        let existingActive = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [existingActive]
            ),
            incoming: [],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 1)
        XCTAssertEqual(merged.accounts[0].isCurrentSystemAccount, false)
    }

    func testMissingProfilesDoNotLinkAnUnrelatedWorkspaceToAFailedRefresh() throws {
        let workspace = self.makeSnapshot(
            accountId: "a@example.com::workspace-a",
            email: "a@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth",
            isCurrentSystemAccount: true
        )
        let fallback = self.makeSnapshot(
            accountId: "b@example.com",
            email: "b@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            source: "live system auth",
            isCurrentSystemAccount: true,
            weeklyAvailable: false
        )

        let merged = AccountSnapshotMerger().merge(
            existing: CachePayload(meta: CacheMeta(source: "test"), accounts: [workspace]),
            incoming: [fallback],
            systemStateWasRefreshed: true
        )

        let preserved = try XCTUnwrap(merged.accounts.first { $0.accountId == workspace.accountId })
        XCTAssertEqual(preserved.email, workspace.email)
        XCTAssertEqual(preserved.isCurrentSystemAccount, false)
        let current = try XCTUnwrap(merged.accounts.first { $0.isCurrentSystemAccount == true })
        XCTAssertEqual(current.accountId, fallback.accountId)
        XCTAssertNil(current.workspaceId)
        XCTAssertFalse(current.weeklyWindow.available)
    }

    func testSharedProfileCannotMoveOrDiscardAnotherEmailsWorkspace() throws {
        let original = self.makeSnapshot(
            accountId: "a@example.com::org-a", email: "a@example.com",
            workspaceId: "org-a", workspaceLabel: "Team",
            source: "live system auth", isCurrentSystemAccount: false,
            systemAuthProfileId: "shared", weeklyUsedMinutes: 71
        )
        for slot in [nil, "org-a"] as [String?] {
            let incoming = self.makeSnapshot(
                accountId: slot.map { "b@example.com::" + $0 } ?? "b@example.com",
                email: "b@example.com", workspaceId: slot, workspaceLabel: slot == nil ? "" : "Team",
                plan: slot == nil ? "Codex Free" : "Codex Team",
                source: "live system auth", isCurrentSystemAccount: true,
                systemAuthProfileId: " SHARED ", weeklyAvailable: slot != nil, rollingAvailable: slot != nil
            )
            // Cache compaction replays saved snapshots in label order.
            for batch in [[original, incoming], [incoming, original]] {
                let result = AccountSnapshotMerger().merge(
                    existing: CachePayload(meta: CacheMeta(source: "test"), accounts: []),
                    incoming: batch
                )
                let saved = try XCTUnwrap(result.accounts.first { $0.accountId == original.accountId })
                XCTAssertEqual(saved.email, original.email)
                XCTAssertEqual(saved.weeklyWindow.usedMinutes, 71)
                let active = try XCTUnwrap(result.accounts.first { $0.isCurrentSystemAccount == true })
                XCTAssertEqual(active.accountId, incoming.accountId)
                XCTAssertEqual(active.weeklyWindow.available, slot != nil)
            }
        }
    }

    func testAmbiguousFallbackKeepsBothWorkspacesAndUnscopedHistory() {
        let seats = ["org-a", "org-b"].map { id in
            self.makeSnapshot(
                accountId: "a@example.com::" + id, email: "a@example.com",
                workspaceId: id, workspaceLabel: "Team",
                source: "live system auth", isCurrentSystemAccount: false, systemAuthProfileId: "shared"
            )
        }
        let fallback = self.makeSnapshot(
            accountId: "a@example.com", email: "a@example.com", workspaceId: nil,
            workspaceLabel: "", plan: "Codex Free", source: "live system auth",
            isCurrentSystemAccount: true, systemAuthProfileId: "shared", weeklyAvailable: false
        )
        let result = AccountSnapshotMerger().merge(
            existing: CachePayload(meta: CacheMeta(source: "test"), accounts: seats),
            incoming: [fallback]
        )
        XCTAssertEqual(result.accounts.count, 3)
        XCTAssertEqual(result.accounts.first { $0.isCurrentSystemAccount == true }?.accountId, fallback.accountId)

        let replay = AccountSnapshotMerger().merge(
            existing: CachePayload(meta: CacheMeta(source: "test"), accounts: []),
            incoming: [seats[0], fallback, seats[1]]
        )
        XCTAssertEqual(Set(replay.accounts.map(\.accountId)), Set(result.accounts.map(\.accountId)))
    }

    func testUniqueWorkspaceRetainsCurrentStatusInEitherReplayOrder() {
        let seat = self.makeSnapshot(
            accountId: "a@example.test::org-a", email: "a@example.test",
            workspaceId: "org-a", workspaceLabel: "Team", source: "live system auth",
            isCurrentSystemAccount: false, systemAuthProfileId: "profile", weeklyUsedMinutes: 71
        )
        let failed = self.makeSnapshot(
            accountId: "a@example.test", email: " A@EXAMPLE.TEST ",
            workspaceId: nil, workspaceLabel: "", plan: "Codex Free", source: "live system auth",
            isCurrentSystemAccount: true, systemAuthProfileId: "PROFILE",
            weeklyAvailable: false, rollingAvailable: false
        )
        for batch in [[failed, seat], [seat, failed]] {
            let result = AccountSnapshotMerger().merge(
                existing: CachePayload(meta: CacheMeta(source: "test"), accounts: []),
                incoming: batch
            )
            XCTAssertEqual(result.accounts.map(\.accountId), [seat.accountId])
            XCTAssertEqual(result.accounts.first?.isCurrentSystemAccount, true)
            XCTAssertEqual(result.accounts.first?.weeklyWindow.usedMinutes, 71)
        }
    }

    func testSeatSwapFallbackPreservesWorkspaceBackedMetadata() {
        let merger = AccountSnapshotMerger()
        let existingWorkspaceSeat = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1",
            weeklyAvailable: true
        )
        let incomingFallbackSeat = self.makeSnapshot(
            accountId: "person@example.com::personal",
            email: "person@example.com",
            workspaceId: nil,
            workspaceLabel: "Personal",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1",
            weeklyAvailable: false
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [existingWorkspaceSeat]
            ),
            incoming: [incomingFallbackSeat],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 1)
        XCTAssertEqual(merged.accounts[0].accountId, existingWorkspaceSeat.accountId)
        XCTAssertEqual(merged.accounts[0].workspaceId, existingWorkspaceSeat.workspaceId)
        XCTAssertEqual(merged.accounts[0].workspaceLabel, existingWorkspaceSeat.workspaceLabel)
        XCTAssertEqual(merged.accounts[0].isCurrentSystemAccount, true)
    }

    func testCoexistingSameEmailWorkspaceSeatsRemainDistinct() {
        let merger = AccountSnapshotMerger()
        let workspaceA = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1"
        )
        let workspaceB = self.makeSnapshot(
            accountId: "person@example.com::workspace-b",
            email: "person@example.com",
            workspaceId: "workspace-b",
            workspaceLabel: "Workspace B",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: []
            ),
            incoming: [workspaceA, workspaceB],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 2)
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == workspaceA.accountId }))
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == workspaceB.accountId }))
    }

    func testSameEmailNoWorkspaceWorkspaceAndNoSeatWorkspaceAccountsCoexist() {
        let merger = AccountSnapshotMerger()
        let noWorkspace = self.makeSnapshot(
            accountId: "orangesagocream@gmail.com",
            email: "orangesagocream@gmail.com",
            workspaceId: nil,
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1"
        )
        let workspace = self.makeSnapshot(
            accountId: "orangesagocream@gmail.com::workspace-a",
            email: "orangesagocream@gmail.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            plan: "Codex Team",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1"
        )
        let noUsageWorkspace = self.makeSnapshot(
            accountId: "orangesagocream@gmail.com::8ccae9fa-c4dc-4d0b-bfb6-8cf230d7e084",
            email: "orangesagocream@gmail.com",
            workspaceId: "8ccae9fa-c4dc-4d0b-bfb6-8cf230d7e084",
            workspaceLabel: "Kiwi",
            plan: "Codex Self_serve_business_usage_based",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "google-oauth2|111509752519153701574",
            weeklyAvailable: false,
            weeklyUsedMinutes: 0,
            weeklyLimitMinutes: 0,
            weeklyUsedPercentage: 0,
            weeklyResetsAt: "",
            rollingAvailable: false,
            rollingUsedMinutes: 0,
            rollingLimitMinutes: 0,
            rollingUsedPercentage: 0,
            rollingResetsAt: ""
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: []
            ),
            incoming: [noWorkspace, workspace, noUsageWorkspace],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 3)
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == noWorkspace.accountId }))
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == workspace.accountId }))
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == noUsageWorkspace.accountId }))
        XCTAssertEqual(
            merged.accounts.first(where: { $0.accountId == noUsageWorkspace.accountId })?.weeklyWindow.limitMinutes,
            0
        )
        XCTAssertEqual(
            merged.accounts.first(where: { $0.accountId == noUsageWorkspace.accountId })?.rollingWindow.available,
            false
        )
    }

    func testStaleWorkspaceSeatLossPreservesCachedUsageWindows() {
        let merger = AccountSnapshotMerger()
        let existingSeatedWorkspace = self.makeSnapshot(
            accountId: "orangesagocream@gmail.com::8ccae9fa-c4dc-4d0b-bfb6-8cf230d7e084",
            email: "orangesagocream@gmail.com",
            workspaceId: "8ccae9fa-c4dc-4d0b-bfb6-8cf230d7e084",
            workspaceLabel: "Kiwi",
            plan: "Codex Team",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "google-oauth2|111509752519153701574",
            lastSyncedAt: "2026-05-28T08:00:00Z",
            weeklyAvailable: true,
            weeklyUsedMinutes: 7762,
            weeklyLimitMinutes: 10080,
            weeklyUsedPercentage: 77,
            weeklyResetsAt: "2026-05-31T01:23:17Z",
            rollingAvailable: true,
            rollingUsedMinutes: 204,
            rollingLimitMinutes: 300,
            rollingUsedPercentage: 68,
            rollingResetsAt: "2026-05-26T06:41:51Z"
        )
        let staleSeatLoss = self.makeSnapshot(
            accountId: existingSeatedWorkspace.accountId,
            email: existingSeatedWorkspace.email,
            workspaceId: existingSeatedWorkspace.workspaceId,
            workspaceLabel: existingSeatedWorkspace.workspaceLabel,
            plan: "Codex Self_serve_business_usage_based",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: existingSeatedWorkspace.systemAuthProfileId,
            lastSyncedAt: "2026-05-29T08:00:00Z",
            weeklyAvailable: false,
            weeklyUsedMinutes: 0,
            weeklyLimitMinutes: 0,
            weeklyUsedPercentage: 0,
            weeklyResetsAt: "",
            rollingAvailable: false,
            rollingUsedMinutes: 0,
            rollingLimitMinutes: 0,
            rollingUsedPercentage: 0,
            rollingResetsAt: ""
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [existingSeatedWorkspace]
            ),
            incoming: [staleSeatLoss],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 1)
        XCTAssertEqual(merged.accounts[0].accountId, existingSeatedWorkspace.accountId)
        XCTAssertEqual(merged.accounts[0].lastSyncedAt, staleSeatLoss.lastSyncedAt)
        XCTAssertEqual(merged.accounts[0].plan, existingSeatedWorkspace.plan)
        XCTAssertEqual(merged.accounts[0].weeklyWindow.available, true)
        XCTAssertEqual(merged.accounts[0].weeklyWindow.usedMinutes, 7762)
        XCTAssertEqual(merged.accounts[0].weeklyWindow.limitMinutes, 10080)
        XCTAssertEqual(merged.accounts[0].weeklyWindow.resetsAt, "2026-05-31T01:23:17Z")
        XCTAssertEqual(merged.accounts[0].rollingWindow.available, true)
        XCTAssertEqual(merged.accounts[0].rollingWindow.usedMinutes, 204)
        XCTAssertEqual(merged.accounts[0].rollingWindow.limitMinutes, 300)
        XCTAssertEqual(merged.accounts[0].rollingWindow.resetsAt, "2026-05-26T06:41:51Z")
    }

    func testStablePersonalWorkspaceSupersedesStaleUnscopedPersonalSystemSeat() {
        let merger = AccountSnapshotMerger()
        let stalePersonal = self.makeSnapshot(
            accountId: "person@example.com",
            email: "person@example.com",
            workspaceId: nil,
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1"
        )
        let currentPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-abc",
            email: "person@example.com",
            workspaceId: "user-abc",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [stalePersonal]
            ),
            incoming: [currentPersonal],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.map(\.accountId), [currentPersonal.accountId])
        XCTAssertEqual(merged.accounts[0].isCurrentSystemAccount, true)
    }

    func testLoadedPersonalAliasCompactionKeepsNewerScopedPersonalSeat() {
        let merger = AccountSnapshotMerger()
        let stalePersonal = self.makeSnapshot(
            accountId: "person@example.com",
            email: "person@example.com",
            workspaceId: nil,
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1",
            lastSyncedAt: "2026-05-26T00:00:00Z"
        )
        let scopedPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-abc",
            email: "person@example.com",
            workspaceId: "user-abc",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1",
            lastSyncedAt: "2026-05-29T00:00:00Z"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: []
            ),
            incoming: [stalePersonal, scopedPersonal],
            systemStateWasRefreshed: false
        )

        XCTAssertEqual(merged.accounts.map(\.accountId), [scopedPersonal.accountId])
        XCTAssertEqual(merged.accounts[0].weeklyWindow.usedMinutes, scopedPersonal.weeklyWindow.usedMinutes)
    }

    func testWorkspaceBackedTeamSeatDoesNotSupersedeUnscopedPersonalSystemSeat() {
        let merger = AccountSnapshotMerger()
        let personal = self.makeSnapshot(
            accountId: "person@example.com",
            email: "person@example.com",
            workspaceId: nil,
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1"
        )
        let team = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            plan: "Codex Team",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [personal]
            ),
            incoming: [team],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 2)
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == personal.accountId }))
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == team.accountId }))
    }

    func testRotatedPersonalWorkspaceIDSupersedesOlderPersonalSystemSeat() {
        let merger = AccountSnapshotMerger()
        let oldPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-old",
            email: "person@example.com",
            workspaceId: "user-old",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1",
            lastSyncedAt: "2026-05-27T00:00:00Z"
        )
        let currentPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-new",
            email: "person@example.com",
            workspaceId: "user-new",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1",
            lastSyncedAt: "2026-05-28T00:00:00Z"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [oldPersonal]
            ),
            incoming: [currentPersonal],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.map(\.accountId), [currentPersonal.accountId])
    }

    func testPersonalSystemSeatCanSupersedeAfterProfileIDFormatChanges() {
        let merger = AccountSnapshotMerger()
        let oldPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-old",
            email: "person@example.com",
            workspaceId: "user-old",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "old-provider|profile-1",
            lastSyncedAt: "2026-05-27T00:00:00Z"
        )
        let currentPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-new",
            email: "person@example.com",
            workspaceId: "user-new",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "new-provider|profile-1",
            lastSyncedAt: "2026-05-28T00:00:00Z"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [oldPersonal]
            ),
            incoming: [currentPersonal],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.map(\.accountId), [currentPersonal.accountId])
    }

    func testNewerNonCurrentPersonalSnapshotDoesNotSupersedeCurrentSystemSeat() {
        let merger = AccountSnapshotMerger()
        let currentPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-current",
            email: "person@example.com",
            workspaceId: "user-current",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: true,
            systemAuthProfileId: "profile-1",
            lastSyncedAt: "2026-05-27T00:00:00Z"
        )
        let newerNonCurrentPersonal = self.makeSnapshot(
            accountId: "person@example.com::user-newer",
            email: "person@example.com",
            workspaceId: "user-newer",
            workspaceLabel: "",
            plan: "Codex Free",
            source: "live system auth",
            isCurrentSystemAccount: false,
            systemAuthProfileId: "profile-1",
            lastSyncedAt: "2026-05-28T00:00:00Z"
        )

        let merged = merger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: "test"),
                accounts: [currentPersonal]
            ),
            incoming: [newerNonCurrentPersonal],
            systemStateWasRefreshed: true
        )

        XCTAssertEqual(merged.accounts.count, 2)
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == currentPersonal.accountId }))
        XCTAssertNotNil(merged.accounts.first(where: { $0.accountId == newerNonCurrentPersonal.accountId }))
    }

    func testSupersessionRequiresSameEmailAndWorkspace() {
        func seat(_ id: String, _ email: String, _ profile: String, _ workspace: String = "org-a",
                  source: String = "live system auth") -> AccountSnapshot {
            self.makeSnapshot(
                accountId: id, email: email, workspaceId: workspace, workspaceLabel: "Dev",
                source: source, isCurrentSystemAccount: id == "new", systemAuthProfileId: profile
            )
        }

        let history = [
            seat("by-profile", "old@example.com", " P "),
            seat("by-email", " A@example.com ", "old"),
            seat("other", "a@example.com", "p", "org-b"),
            seat("unrelated", "b@example.com", "q"),
            seat("cookie", "a@example.com", "p", source: "cookie"),
        ]
        let result = AccountSnapshotMerger().merge(
            existing: CachePayload(meta: CacheMeta(source: "test"), accounts: history),
            incoming: [seat("new", "a@example.com", "p", "ORG-A")]
        )

        XCTAssertEqual(Set(result.accounts.map(\.accountId)), ["new", "by-profile", "other", "unrelated", "cookie"])
    }

    func testFailedRefreshTracksProfileReassignmentWithinBatch() {
        func update(_ id: String, _ profile: String, workspace: String? = nil) -> AccountSnapshot {
            self.makeSnapshot(
                accountId: id, email: "a@example.com", workspaceId: workspace,
                workspaceLabel: workspace == nil ? "Personal" : "Dev",
                source: "live system auth", isCurrentSystemAccount: false,
                systemAuthProfileId: profile, weeklyAvailable: workspace != nil,
                rollingAvailable: workspace != nil
            )
        }

        let result = AccountSnapshotMerger().merge(
            existing: CachePayload(meta: CacheMeta(source: "test"), accounts: [
                update("seat", "old", workspace: "org-a"),
            ]),
            incoming: [
                update("first-failure", "old"),
                update("seat", "new", workspace: "org-a"),
                update("old-failure", "old"),
                update("new-failure", "new"),
            ]
        )

        XCTAssertEqual(Set(result.accounts.map(\.accountId)), ["seat", "old-failure"])
        XCTAssertEqual(result.accounts.first { $0.accountId == "seat" }?.systemAuthProfileId, "new")
    }

    func testTiedFallbackPreservesEveryAmbiguousSeat() {
        for timestamp in ["bad", "2026-01-01T00:00:00Z"] {
            for count in 2...16 {
                let history = (0..<count).map { index in
                    makeSnapshot(
                        accountId: "seat-\(index)", email: "a@example.invalid", workspaceId: "org-\(index)",
                        workspaceLabel: "Team", source: "live system auth", isCurrentSystemAccount: false,
                        systemAuthProfileId: "p", lastSyncedAt: timestamp
                    )
                }
                let failed = makeSnapshot(
                    accountId: "failed", email: "a@example.invalid", workspaceId: nil,
                    workspaceLabel: "Personal", source: "live system auth", isCurrentSystemAccount: true,
                    systemAuthProfileId: "p", weeklyAvailable: false, rollingAvailable: false
                )
                let result = AccountSnapshotMerger().merge(
                    existing: CachePayload(meta: CacheMeta(source: "test"), accounts: history),
                    incoming: [failed]
                )
                XCTAssertEqual(Set(result.accounts.map(\.accountId)), Set(history.map(\.accountId) + ["failed"]))
                XCTAssertEqual(result.accounts.filter { $0.isCurrentSystemAccount == true }.map(\.accountId), ["failed"])
            }
        }
    }

    func testEarlyResetSurvivesOutOfOrderUsageAndStillUpdatesSystemState() throws {
        let now = try XCTUnwrap(parseISO8601Date("2026-01-01T00:00:00Z"))
        func row(_ id: String, used: Int, days: Int, synced: String, current: Bool) -> AccountSnapshot {
            let duration = days * 86_400
            let windows = UsageWindowPayloadParser.parse(rateLimit: ["primary_window": [
                "limit_window_seconds": duration,
                "used_percent": used,
                "reset_at": now.timeIntervalSince1970 + Double(duration),
            ]])
            return AccountSnapshot(
                accountId: id, label: id, email: "\(id)@example.invalid", workspaceId: nil,
                workspaceLabel: "", plan: "Plus", source: "live system auth", systemAuthProfileId: nil,
                isCurrentSystemAccount: current, lastSyncedAt: synced, usageWindows: windows,
                resetCredits: CodexResetCredits(availableCount: current ? 1 : 0, nextExpiresAt: nil, updatedAt: synced)
            )
        }
        let old = row("seat", used: 100, days: 7, synced: "2025-12-31T23:59:59.900Z", current: true)
        let bonus = row("seat", used: 0, days: 30, synced: "2026-01-01T08:00:00+08:00", current: false)
        let peer = row("peer", used: 40, days: 7, synced: bonus.lastSyncedAt, current: false)
        for incoming in [[old, bonus], [bonus, old]] {
            let result = AccountSnapshotMerger().merge(
                existing: CachePayload(meta: CacheMeta(source: "test"), accounts: [peer]),
                incoming: incoming, systemStateWasRefreshed: true, now: now
            )
            let sorted = sortedAccountsByHeadroom(result.accounts, clock: { now }) { $0.label }
            XCTAssertEqual(sorted.map(\.accountId), ["seat", "peer"])
            let seat = try XCTUnwrap(result.accounts.first { $0.accountId == "seat" })
            XCTAssertEqual(seat.lastSyncedAt, bonus.lastSyncedAt)
            XCTAssertEqual(seat.usageWindows, bonus.usageWindows)
            XCTAssertEqual(seat.resetCredits, bonus.resetCredits)
            XCTAssertEqual(usageHeadlineText(for: seat.primaryUsageWindow, now: now), "100%")
            XCTAssertEqual(seat.isCurrentSystemAccount, true)
        }
    }

    func testUnavailableRefreshCannotMakeInheritedUsageLookNewer() throws {
        func reading(_ second: Int, used: Double?) -> AccountSnapshot {
            makeSnapshot(
                accountId: "seat", email: "seat@example.invalid", workspaceId: nil,
                workspaceLabel: "", source: "native cookie sync", isCurrentSystemAccount: false,
                lastSyncedAt: "2026-05-28T00:00:0\(second)Z",
                weeklyAvailable: used != nil, weeklyUsedPercentage: used ?? 0, rollingAvailable: false
            )
        }
        let now = try XCTUnwrap(parseISO8601Date("2026-05-28T00:00:04Z"))
        let first = reading(1, used: 100)
        let refill = reading(2, used: 0)
        let missing = reading(3, used: nil)
        let cached = CachePayload(meta: CacheMeta(source: "test"), accounts: [first])
        let merger = AccountSnapshotMerger()
        for batch in [[missing, refill], [refill, missing], [first, missing, refill], [refill, missing, first]] {
            let result = merger.merge(existing: cached, incoming: batch, now: now)
            XCTAssertEqual(result.accounts.first?.usageWindows, refill.usageWindows)
            XCTAssertEqual(result.accounts.first?.lastSyncedAt, missing.lastSyncedAt)
        }
        let partial = merger.merge(existing: cached, incoming: [missing])
        XCTAssertEqual(partial.accounts.first?.usageWindows, first.usageWindows)
        XCTAssertEqual(partial.accounts.first?.lastSyncedAt, missing.lastSyncedAt)
        let recovered = merger.merge(existing: partial, incoming: [refill])
        XCTAssertEqual(recovered.accounts.first?.usageWindows, refill.usageWindows)
    }

    func testEqualUnknownOrClockCorrectedSyncTimesKeepIncomingUsage() throws {
        let now = try XCTUnwrap(parseISO8601Date("2026-05-28T00:00:00Z"))
        for (stamp, clock) in [
            ("2026-05-28T08:00:00+08:00", now),
            ("unknown", now),
            ("2026-05-27T23:59:59Z", now.addingTimeInterval(-1)),
        ] {
            let existing = makeSnapshot(
                accountId: "seat", email: "seat@example.invalid", workspaceId: nil,
                workspaceLabel: "", source: "fixture", isCurrentSystemAccount: false
            )
            let incoming = makeSnapshot(
                accountId: existing.accountId, email: existing.email, workspaceId: nil,
                workspaceLabel: "", source: "fixture", isCurrentSystemAccount: false,
                lastSyncedAt: stamp, weeklyUsedPercentage: 95
            )
            let result = AccountSnapshotMerger().merge(
                existing: CachePayload(meta: CacheMeta(source: "test"), accounts: []),
                incoming: [existing, incoming], now: clock
            )
            XCTAssertEqual(result.accounts.first?.usageWindows, incoming.usageWindows)
        }
    }

    private func makeSnapshot(
        accountId: String,
        email: String,
        workspaceId: String?,
        workspaceLabel: String,
        plan: String = "Codex Team",
        source: String,
        isCurrentSystemAccount: Bool?,
        systemAuthProfileId: String? = nil,
        lastSyncedAt: String = "2026-05-28T00:00:00Z",
        weeklyAvailable: Bool = true,
        weeklyUsedMinutes: Int = 10,
        weeklyLimitMinutes: Int = 100,
        weeklyUsedPercentage: Double = 10,
        weeklyResetsAt: String = "2026-05-29T00:00:00Z",
        rollingAvailable: Bool = true,
        rollingUsedMinutes: Int = 5,
        rollingLimitMinutes: Int = 50,
        rollingUsedPercentage: Double = 10,
        rollingResetsAt: String = "2026-05-28T05:00:00Z"
    ) -> AccountSnapshot {
        AccountSnapshot(
            accountId: accountId,
            label: email,
            email: email,
            workspaceId: workspaceId,
            workspaceLabel: workspaceLabel,
            plan: plan,
            source: source,
            systemAuthProfileId: systemAuthProfileId,
            isCurrentSystemAccount: isCurrentSystemAccount,
            lastSyncedAt: lastSyncedAt,
            weeklyWindow: UsageWindow(
                available: weeklyAvailable,
                label: "Weekly window",
                usedMinutes: weeklyUsedMinutes,
                limitMinutes: weeklyLimitMinutes,
                usedPercentage: weeklyUsedPercentage,
                resetsAt: weeklyResetsAt
            ),
            rollingWindow: UsageWindow(
                available: rollingAvailable,
                label: "Rolling 5-hour window",
                usedMinutes: rollingUsedMinutes,
                limitMinutes: rollingLimitMinutes,
                usedPercentage: rollingUsedPercentage,
                resetsAt: rollingResetsAt
            )
        )
    }
}
