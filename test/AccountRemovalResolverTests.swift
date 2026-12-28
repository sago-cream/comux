import XCTest
@testable import Comux

final class AccountRemovalResolverTests: XCTestCase {
    func testRemovingWorkspaceKeepsSameNamedRawLabel() {
        let email = "a@example.test"
        let id = makeSnapshot(accountId: email + "::org-a", email: email,
            workspaceId: "org-a", workspaceLabel: "Engineering", source: "live system auth")
        let label = makeSnapshot(accountId: "legacy", email: email,
            workspaceId: nil, workspaceLabel: "org-a", source: "native cookie sync")
        let config = makeConfig(id: "legacy", email: email, workspaceLabel: "org-a", accountHeader: nil)
        let result = AccountRemovalResolver.remove(id, from: CachePayload(meta: CacheMeta(source: "test"),
            accounts: [id, label]), config: PulseConfig(pollIntervalSeconds: 300, accounts: [config]))
        XCTAssertEqual(result.cache.accounts.map(\.accountId), ["legacy"])
        XCTAssertEqual(result.config.accounts.map(\.id), ["legacy"])
    }

    func testCacheOnlySystemAccountIsRemovable() {
        let account = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth"
        )

        let removableIDs = AccountRemovalResolver.removableAccountIDs(
            for: [account]
        )

        XCTAssertEqual(removableIDs, Set([account.accountId]))
    }

    func testRemovingCacheOnlySystemAccountFiltersCacheAndKeepsConfig() {
        let removed = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth"
        )
        let retained = self.makeSnapshot(
            accountId: "other@example.com::workspace-b",
            email: "other@example.com",
            workspaceId: "workspace-b",
            workspaceLabel: "Workspace B",
            source: "live system auth"
        )
        let configAccount = self.makeConfig(
            id: "cookie-account",
            email: "cookie@example.com",
            workspaceLabel: "Cookie Workspace",
            accountHeader: "cookie-workspace"
        )
        let cache = CachePayload(
            meta: CacheMeta(source: "test"),
            accounts: [removed, retained]
        )
        let config = PulseConfig(
            pollIntervalSeconds: 300,
            accounts: [configAccount]
        )

        let result = AccountRemovalResolver.remove(
            removed,
            from: cache,
            config: config
        )

        XCTAssertEqual(result.cache.accounts.map(\.accountId), [retained.accountId])
        XCTAssertEqual(result.config.accounts.map(\.id), [configAccount.id])
    }

    func testRemovingCookieAccountFiltersMatchingConfig() {
        let account = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "native cookie sync"
        )
        let configAccount = self.makeConfig(
            id: "legacy-cookie-id",
            email: "person@example.com",
            workspaceLabel: "Workspace A",
            accountHeader: "workspace-a"
        )
        let cache = CachePayload(
            meta: CacheMeta(source: "test"),
            accounts: [account]
        )
        let config = PulseConfig(
            pollIntervalSeconds: 300,
            accounts: [configAccount]
        )

        let result = AccountRemovalResolver.remove(
            account,
            from: cache,
            config: config
        )

        XCTAssertTrue(result.cache.accounts.isEmpty)
        XCTAssertTrue(result.config.accounts.isEmpty)
    }

    func testRemovalClearsDuplicateConfigsOnlyForTheDeletedWorkspace() {
        let removed = self.makeSnapshot(
            accountId: "a@example.test::org-a", email: "a@example.test",
            workspaceId: "org-a", workspaceLabel: "Team", source: "native cookie sync"
        )
        let config = PulseConfig(pollIntervalSeconds: 300, accounts: [
            self.makeConfig(id: "one", email: removed.email, workspaceLabel: "Team", accountHeader: "org-a"),
            self.makeConfig(id: "two", email: " A@example.test ", workspaceLabel: "Old", accountHeader: "ORG-A"),
            self.makeConfig(id: "other", email: removed.email, workspaceLabel: "Team", accountHeader: "org-b"),
            self.makeConfig(id: "peer", email: "b@example.test", workspaceLabel: "Team", accountHeader: "org-a"),
        ])
        let result = AccountRemovalResolver.remove(
            removed, from: CachePayload(meta: CacheMeta(source: "test"), accounts: [removed]), config: config
        )
        XCTAssertEqual(result.config.accounts.map(\.id), ["other", "peer"])
    }

    func testLateReplyIsRejectedByOriginalOrReturnedWorkspaceUntilNextRefresh() {
        func seat(_ id: String) -> AccountSnapshot {
            self.makeSnapshot(
                accountId: "a@example.test::" + id, email: "a@example.test",
                workspaceId: id, workspaceLabel: "Team", source: "native cookie sync"
            )
        }
        func config(_ id: String) -> AccountConfig {
            self.makeConfig(id: id, email: "a@example.test", workspaceLabel: "Team", accountHeader: id)
        }

        var suppressions = AccountRemovalSuppressions()
        suppressions.beginRefresh()
        suppressions.suppressRemoval(of: seat("org-a"))
        suppressions.clearSystemAuthSuppressions()
        XCTAssertTrue(suppressions.shouldDiscardReply(seat("org-a"), requestedBy: config("org-a")))
        XCTAssertTrue(suppressions.shouldDiscardReply(seat("org-b"), requestedBy: config("org-a")))
        XCTAssertTrue(suppressions.shouldDiscardReply(seat("org-a"), requestedBy: config("org-b")))
        XCTAssertFalse(suppressions.shouldDiscardReply(seat("org-b"), requestedBy: config("org-b")))

        suppressions.beginRefresh()
        XCTAssertFalse(suppressions.shouldDiscardReply(seat("org-a"), requestedBy: config("org-a")))
    }

    func testSystemAccountRemovalSuppressesRefreshUntilSystemAuthLoss() {
        let account = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "live system auth"
        )
        var suppressions = AccountRemovalSuppressions()

        suppressions.suppressRemoval(of: account)

        XCTAssertTrue(suppressions.shouldSuppress(account))

        suppressions.clearSystemAuthSuppressions()

        XCTAssertFalse(suppressions.shouldSuppress(account))
    }

    func testCookieAccountRemovalDoesNotSuppressLaterRefresh() {
        let account = self.makeSnapshot(
            accountId: "person@example.com::workspace-a",
            email: "person@example.com",
            workspaceId: "workspace-a",
            workspaceLabel: "Workspace A",
            source: "native cookie sync"
        )
        var suppressions = AccountRemovalSuppressions()

        suppressions.suppressRemoval(of: account)

        XCTAssertFalse(suppressions.shouldSuppress(account))
    }

    private func makeSnapshot(
        accountId: String,
        email: String,
        workspaceId: String?,
        workspaceLabel: String,
        source: String
    ) -> AccountSnapshot {
        AccountSnapshot(
            accountId: accountId,
            label: email,
            email: email,
            workspaceId: workspaceId,
            workspaceLabel: workspaceLabel,
            plan: "Codex Pro",
            source: source,
            systemAuthProfileId: nil,
            isCurrentSystemAccount: false,
            lastSyncedAt: "2026-06-15T00:00:00Z",
            weeklyWindow: self.makeWindow(),
            rollingWindow: self.makeWindow()
        )
    }

    private func makeConfig(
        id: String,
        email: String,
        workspaceLabel: String,
        accountHeader: String?
    ) -> AccountConfig {
        AccountConfig(
            id: id,
            label: email,
            email: email,
            workspaceLabel: workspaceLabel,
            plan: "Codex Pro",
            color: "blue",
            chatGPTCookie: "cookie",
            source: "native cookie sync",
            sessionEndpoint: nil,
            usageEndpoint: nil,
            accountHeader: accountHeader
        )
    }

    private func makeWindow() -> UsageWindow {
        UsageWindow(
            available: true,
            label: "Weekly window",
            usedMinutes: 10,
            limitMinutes: 100,
            usedPercentage: 10,
            resetsAt: "2099-06-15T00:00:00Z"
        )
    }
}
