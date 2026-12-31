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

        for (index, snapshot) in incoming.enumerated() {
            let mergedSnapshot = self.mergedIncomingSnapshot(
                snapshot,
                existingSnapshots: existingByIdentity,
                pending: incoming[(index + 1)...],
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
        now: Date
    ) -> AccountSnapshot {
        let fallback = self.uniqueFallbackSeat(for: incoming, in: existingSnapshots.values, pending: pending)
        guard let existing = fallback ?? existingSnapshots[incoming.accountId] else {
            return incoming
        }

        let shouldPreserveSeatMetadata = self.shouldPreserveCachedSeatMetadata(
            existing: existing,
            incoming: incoming
        )

        let keepUsage = self.hasNewerUsage(existing, than: incoming, now: now)
        let usage = keepUsage ? existing : incoming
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
            lastSyncedAt: usage.lastSyncedAt,
            usageWindows: usage.usageWindows.contains(where: \.available) ? usage.usageWindows : existing.usageWindows,
            resetCredits: usage.resetCredits ?? (keepUsage ? incoming.resetCredits : existing.resetCredits)
        )
    }

    private func hasNewerUsage(_ existing: AccountSnapshot, than incoming: AccountSnapshot, now: Date) -> Bool {
        // Concurrent fetches can be replayed in configuration order. A clock correction
        // must still let a live refresh replace a future-dated cache entry.
        guard existing.accountId == incoming.accountId,
              existing.usageWindows.contains(where: \.available),
              let cached = parseISO8601Date(existing.lastSyncedAt),
              let received = parseISO8601Date(incoming.lastSyncedAt)
        else { return false }
        return cached > received && cached <= now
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
