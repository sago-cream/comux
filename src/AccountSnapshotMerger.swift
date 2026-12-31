import Foundation

struct AccountSnapshotMerger {
    func merge(
        existing: CachePayload,
        incoming: [AccountSnapshot],
        systemStateWasRefreshed: Bool = false,
        now: Date = Date()
    ) -> CachePayload {
        var existingByIdentity: [String: AccountSnapshot] = [:]

        for account in existing.accounts {
            let prior = existingByIdentity[account.accountId]
            existingByIdentity[account.accountId] = self.preferredStoredSnapshot(prior, candidate: account)
        }

        var activeIdentity: String?
        var readings: [String: BatchReadings] = [:]

        for (index, snapshot) in incoming.enumerated() {
            let mergedSnapshot = self.mergedIncomingSnapshot(
                snapshot,
                existingSnapshots: existingByIdentity,
                pending: incoming[(index + 1)...],
                readings: &readings,
                now: now
            )
            existingByIdentity[mergedSnapshot.accountId] = mergedSnapshot

            if mergedSnapshot.isCurrentSystemAccount == true {
                activeIdentity = mergedSnapshot.accountId
            }
        }

        let retained = self.discardingSupersededSystemSnapshots(
            Array(existingByIdentity.values),
            incoming: incoming
        )
        var mergedAccounts = retained.filter { account in
            guard let seat = self.uniqueFallbackSeat(for: account, in: retained) else { return true }
            if activeIdentity == account.accountId {
                activeIdentity = seat.accountId
            }
            return false
        }

        if let activeIdentity {
            mergedAccounts = mergedAccounts.map { account in
                self.snapshot(
                    from: account,
                    isCurrentSystemAccount: account.accountId == activeIdentity
                )
            }
        } else if systemStateWasRefreshed {
            mergedAccounts = mergedAccounts.map { account in
                self.snapshot(
                    from: account,
                    isCurrentSystemAccount: false
                )
            }
        }

        mergedAccounts.sort { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }

        return CachePayload(
            meta: CacheMeta(
                source: "native-swift-cache"
            ),
            accounts: mergedAccounts
        )
    }

    private func mergedIncomingSnapshot(
        _ incoming: AccountSnapshot,
        existingSnapshots: [String: AccountSnapshot],
        pending: ArraySlice<AccountSnapshot>,
        readings: inout [String: BatchReadings],
        now: Date
    ) -> AccountSnapshot {
        let fallback = self.uniqueFallbackSeat(for: incoming, in: existingSnapshots.values, pending: pending)
        // A fallback can target a different workspace. Keep its metadata and
        // inherited usage isolated from readings for the original account ID.
        var batch = fallback == nil ? readings[incoming.accountId] ?? BatchReadings() : BatchReadings()
        batch.record(incoming, now: now)
        if fallback == nil {
            readings[incoming.accountId] = batch
        }
        guard let existing = fallback ?? existingSnapshots[incoming.accountId] else {
            return incoming
        }

        let shouldPreserveSeatMetadata = self.shouldPreserveCachedSeatMetadata(
            existing: existing,
            incoming: incoming
        )

        return AccountSnapshot(
            accountId: shouldPreserveSeatMetadata ? existing.accountId : incoming.accountId,
            label: incoming.label,
            email: incoming.email,
            workspaceId: shouldPreserveSeatMetadata ? existing.workspaceId : incoming.workspaceId,
            workspaceLabel: shouldPreserveSeatMetadata ? existing.workspaceLabel : incoming.workspaceLabel,
            plan: shouldPreserveSeatMetadata ? existing.plan : incoming.plan,
            source: incoming.source,
            systemAuthProfileId: incoming.systemAuthProfileId ?? existing.systemAuthProfileId,
            isCurrentSystemAccount: incoming.isCurrentSystemAccount,
            lastSyncedAt: batch.lastSyncedAt,
            usageWindows: batch.windows?.usageWindows ?? existing.usageWindows,
            resetCredits: batch.credits?.resetCredits ?? existing.resetCredits
        )
    }

    // Concurrent fetches replay in configuration order. Only the raw batch tells
    // us which refresh supplied each value. A stored sync time can also describe
    // a partial refresh that inherited older windows or credits.
    private struct BatchReadings {
        var lastSyncedAt = ""
        var windows: AccountSnapshot?
        var credits: AccountSnapshot?

        mutating func record(_ snapshot: AccountSnapshot, now: Date) {
            func replaces(_ previous: String?) -> Bool {
                guard let previous, !previous.isEmpty,
                      let prior = parseISO8601Date(previous),
                      let next = parseISO8601Date(snapshot.lastSyncedAt)
                else { return true }
                return next >= prior || prior > now
            }

            if replaces(lastSyncedAt) {
                lastSyncedAt = snapshot.lastSyncedAt
            }
            if snapshot.usageWindows.contains(where: \.available), replaces(windows?.lastSyncedAt) {
                windows = snapshot
            }
            if snapshot.resetCredits != nil, replaces(credits?.lastSyncedAt) {
                credits = snapshot
            }
        }
    }

    private func preferredStoredSnapshot(
        _ current: AccountSnapshot?,
        candidate: AccountSnapshot
    ) -> AccountSnapshot {
        guard let current else {
            return candidate
        }

        let currentDate = ISO8601DateFormatter().date(from: current.lastSyncedAt) ?? .distantPast
        let candidateDate = ISO8601DateFormatter().date(from: candidate.lastSyncedAt) ?? .distantPast
        let newest = candidateDate >= currentDate ? candidate : current

        return self.snapshot(
            from: newest,
            isCurrentSystemAccount: newest.isCurrentSystemAccount
        )
    }

    private func uniqueFallbackSeat<Accounts: Collection>(
        for incoming: AccountSnapshot,
        in accounts: Accounts,
        pending: ArraySlice<AccountSnapshot> = []
    ) -> AccountSnapshot? where Accounts.Element == AccountSnapshot {
        guard self.isBrokenSeatFallbackSnapshot(incoming),
              let profile = normalizedSystemAuthProfileID(incoming.systemAuthProfileId)
        else {
            return nil
        }

        func matches(_ account: AccountSnapshot) -> Bool {
            account.source == "live system auth"
                && normalizedSystemAuthProfileID(account.systemAuthProfileId) == profile
                && self.hasSameEmail(account, incoming)
                && self.shouldPreserveCachedSeatMetadata(existing: account, incoming: incoming)
        }

        // Cache replay may encounter another matching workspace later in the batch.
        guard let match = accounts.first(where: matches),
              !accounts.contains(where: { $0.accountId != match.accountId && matches($0) }),
              !pending.contains(where: { $0.accountId != match.accountId && matches($0) })
        else {
            return nil
        }
        return match
    }

    private func shouldPreserveCachedSeatMetadata(
        existing: AccountSnapshot,
        incoming: AccountSnapshot
    ) -> Bool {
        guard existing.source == "live system auth",
              incoming.source == "live system auth"
        else {
            return false
        }

        let existingWorkspace = normalizedWorkspaceLabel(
            existing.workspaceLabel,
            plan: existing.plan
        )
        let incomingWorkspace = normalizedWorkspaceLabel(
            incoming.workspaceLabel,
            plan: incoming.plan
        )
        let existingWorkspaceID = AccountIdentity.resolvedWorkspaceID(
            accountId: existing.accountId,
            workspaceId: existing.workspaceId
        )
        let incomingWorkspaceID = AccountIdentity.resolvedWorkspaceID(
            accountId: incoming.accountId,
            workspaceId: incoming.workspaceId
        )

        guard existingWorkspaceID != nil,
              !existingWorkspace.isEmpty,
              existingWorkspace != "Personal"
        else {
            return false
        }

        return incomingWorkspaceID == nil
            || incomingWorkspace.isEmpty
            || incomingWorkspace == "Personal"
            || !incoming.weeklyWindow.available
    }

    private func isBrokenSeatFallbackSnapshot(_ account: AccountSnapshot) -> Bool {
        guard account.source == "live system auth" else {
            return false
        }

        let workspaceID = AccountIdentity.resolvedWorkspaceID(
            accountId: account.accountId,
            workspaceId: account.workspaceId
        )
        let workspace = normalizedWorkspaceLabel(
            account.workspaceLabel,
            plan: account.plan
        )

        return workspaceID == nil
            && workspace == "Personal"
            && !account.weeklyWindow.available
    }

    private func snapshotRecency(_ account: AccountSnapshot) -> Date {
        ISO8601DateFormatter().date(from: account.lastSyncedAt) ?? .distantPast
    }

    private struct SeatKey: Hashable {
        let email: String
        let workspace: String?
    }

    private func supersessionKey(for account: AccountSnapshot, incoming: Bool) -> SeatKey? {
        guard account.source == "live system auth" else { return nil }
        let email = AccountIdentity.normalizedEmail(account.email)
        guard !email.isEmpty else { return nil }

        let slot = self.systemWorkspaceSlot(for: account)
        if let slot, !slot.hasPrefix("user-") {
            return SeatKey(email: email, workspace: slot)
        }
        // A scoped personal seat may supersede a rotated or unscoped personal record.
        guard (!incoming || slot != nil), isPersonalPlan(account.plan),
              normalizedWorkspaceLabel(account.workspaceLabel, plan: account.plan) == "Personal"
        else { return nil }
        return SeatKey(email: email, workspace: nil)
    }

    private func discardingSupersededSystemSnapshots(
        _ accounts: [AccountSnapshot],
        incoming: [AccountSnapshot]
    ) -> [AccountSnapshot] {
        var candidates: [SeatKey: [AccountSnapshot]] = [:]
        for account in incoming {
            if let key = self.supersessionKey(for: account, incoming: true) {
                candidates[key, default: []].append(account)
            }
        }
        guard !candidates.isEmpty else { return accounts }

        return accounts.filter { existing in
            guard let key = self.supersessionKey(for: existing, incoming: false),
                  let matches = candidates[key] else { return true }
            return !matches.contains { candidate in
                candidate.accountId != existing.accountId
                    && self.candidateWinsSystemSnapshot(candidate, existing: existing)
            }
        }
    }

    private func hasSameEmail(_ lhs: AccountSnapshot, _ rhs: AccountSnapshot) -> Bool {
        let email = AccountIdentity.normalizedEmail(lhs.email)
        return !email.isEmpty && email == AccountIdentity.normalizedEmail(rhs.email)
    }

    private func candidateWinsSystemSnapshot(
        _ candidate: AccountSnapshot,
        existing: AccountSnapshot
    ) -> Bool {
        if candidate.isCurrentSystemAccount == true,
           existing.isCurrentSystemAccount != true {
            return true
        }

        if candidate.isCurrentSystemAccount != existing.isCurrentSystemAccount {
            return false
        }

        return self.snapshotRecency(candidate) > self.snapshotRecency(existing)
    }

    private func systemWorkspaceSlot(for account: AccountSnapshot) -> String? {
        AccountIdentity.key(for: account).workspaceSlot
    }

    private func snapshot(
        from account: AccountSnapshot,
        isCurrentSystemAccount: Bool?
    ) -> AccountSnapshot {
        AccountSnapshot(
            accountId: account.accountId,
            label: account.label,
            email: account.email,
            workspaceId: account.workspaceId,
            workspaceLabel: account.workspaceLabel,
            plan: account.plan,
            source: account.source,
            systemAuthProfileId: account.systemAuthProfileId,
            isCurrentSystemAccount: isCurrentSystemAccount,
            lastSyncedAt: account.lastSyncedAt,
            usageWindows: account.usageWindows,
            resetCredits: account.resetCredits
        )
    }
}
