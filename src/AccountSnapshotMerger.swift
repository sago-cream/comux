import Foundation

struct AccountSnapshotMerger {
    func merge(
        existing: CachePayload,
        incoming: [AccountSnapshot],
        systemStateWasRefreshed: Bool = false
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
                existingSnapshots: Array(existingByIdentity.values),
                pending: incoming[(index + 1)...]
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
        existingSnapshots: [AccountSnapshot],
        pending: ArraySlice<AccountSnapshot>
    ) -> AccountSnapshot {
        let fallback = self.uniqueFallbackSeat(for: incoming, in: existingSnapshots, pending: pending)
        guard let existing = fallback ?? existingSnapshots.first(where: { $0.accountId == incoming.accountId }) else {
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
            lastSyncedAt: incoming.lastSyncedAt,
            usageWindows: self.preferredUsageWindows(
                current: existing.usageWindows,
                candidate: incoming.usageWindows
            ),
            resetCredits: incoming.resetCredits ?? existing.resetCredits
        )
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

    private func uniqueFallbackSeat(
        for incoming: AccountSnapshot,
        in accounts: [AccountSnapshot],
        pending: ArraySlice<AccountSnapshot> = []
    ) -> AccountSnapshot? {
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

    private func preferredUsageWindows(
        current: [UsageWindow],
        candidate: [UsageWindow]
    ) -> [UsageWindow] {
        candidate.contains(where: \.available) ? candidate : current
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

    private func shouldDiscardSupersededSystemSnapshot(
        _ existing: AccountSnapshot,
        incoming: [AccountSnapshot]
    ) -> Bool {
        guard existing.source == "live system auth" else {
            return false
        }

        let incomingForSameSeat = incoming.filter {
            $0.source == "live system auth"
                && self.hasSameEmail($0, existing)
        }

        guard !incomingForSameSeat.isEmpty else {
            return false
        }

        return incomingForSameSeat.contains { candidate in
            candidate.accountId != existing.accountId
                && self.clearlySupersedesSystemSnapshot(candidate, existing: existing)
        }
    }

    private func discardingSupersededSystemSnapshots(
        _ accounts: [AccountSnapshot],
        incoming: [AccountSnapshot]
    ) -> [AccountSnapshot] {
        accounts.filter {
            !self.shouldDiscardSupersededSystemSnapshot($0, incoming: incoming)
        }
    }

    private func clearlySupersedesSystemSnapshot(
        _ candidate: AccountSnapshot,
        existing: AccountSnapshot
    ) -> Bool {
        guard candidate.source == "live system auth",
              self.candidateWinsSystemSnapshot(candidate, existing: existing)
        else {
            return false
        }

        let existingWorkspaceSlot = self.systemWorkspaceSlot(for: existing)
        let candidateWorkspaceSlot = self.systemWorkspaceSlot(for: candidate)

        if let existingWorkspaceSlot,
           !existingWorkspaceSlot.hasPrefix("user-") {
            return candidateWorkspaceSlot == existingWorkspaceSlot
        }

        guard let candidateWorkspaceSlot,
              candidateWorkspaceSlot.hasPrefix("user-")
        else {
            return false
        }

        let existingWorkspace = normalizedWorkspaceLabel(
            existing.workspaceLabel,
            plan: existing.plan
        )
        let candidateWorkspace = normalizedWorkspaceLabel(
            candidate.workspaceLabel,
            plan: candidate.plan
        )

        return existingWorkspace == "Personal"
            && candidateWorkspace == "Personal"
            && isPersonalPlan(existing.plan)
            && isPersonalPlan(candidate.plan)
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
