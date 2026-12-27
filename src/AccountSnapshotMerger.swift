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

        var seatsByProfile: [String?: Set<String>]?
        lazy var formatter = ISO8601DateFormatter()
        for snapshot in incoming {
            var cached = existingByIdentity[snapshot.accountId]
            if self.isBrokenSeatFallbackSnapshot(snapshot) {
                // Failed refreshes can reuse a workspace from an earlier update in this batch.
                if seatsByProfile == nil {
                    seatsByProfile = [:]
                    for account in existingByIdentity.values where self.isWorkspaceSeat(account) {
                        let profile = normalizedSystemAuthProfileID(account.systemAuthProfileId)
                        seatsByProfile?[profile, default: []].insert(account.accountId)
                    }
                }
                let profile = normalizedSystemAuthProfileID(snapshot.systemAuthProfileId)
                if let seats = seatsByProfile?[profile], let first = seats.first {
                    if seats.count == 1 {
                        cached = existingByIdentity[first]
                    } else {
                        // max keeps the first equal timestamp. Preserve the original dictionary
                        // traversal for multiple seats, including when all dates are invalid.
                        cached = existingByIdentity.values.lazy.filter { seats.contains($0.accountId) }.max {
                            (formatter.date(from: $0.lastSyncedAt) ?? .distantPast)
                                < (formatter.date(from: $1.lastSyncedAt) ?? .distantPast)
                        } ?? cached
                    }
                }
            }

            let mergedSnapshot = self.mergedIncomingSnapshot(snapshot, existing: cached)
            let previous = existingByIdentity.updateValue(mergedSnapshot, forKey: mergedSnapshot.accountId)
            if seatsByProfile != nil {
                if let previous {
                    let profile = normalizedSystemAuthProfileID(previous.systemAuthProfileId)
                    seatsByProfile?[profile]?.remove(previous.accountId)
                }
                if self.isWorkspaceSeat(mergedSnapshot) {
                    let profile = normalizedSystemAuthProfileID(mergedSnapshot.systemAuthProfileId)
                    seatsByProfile?[profile, default: []].insert(mergedSnapshot.accountId)
                }
            }

            if mergedSnapshot.isCurrentSystemAccount == true {
                activeIdentity = mergedSnapshot.accountId
            }
        }

        var mergedAccounts = self.collapsedBrokenSystemSnapshots(
            in: self.discardingSupersededSystemSnapshots(
                Array(existingByIdentity.values),
                incoming: incoming
            )
        )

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
        existing: AccountSnapshot?
    ) -> AccountSnapshot {
        guard let existing else {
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

    private func isWorkspaceSeat(_ account: AccountSnapshot) -> Bool {
        guard account.source == "live system auth",
              AccountIdentity.resolvedWorkspaceID(accountId: account.accountId, workspaceId: account.workspaceId) != nil
        else {
            return false
        }
        let label = normalizedWorkspaceLabel(account.workspaceLabel, plan: account.plan)
        return !label.isEmpty && label != "Personal"
    }

    private func shouldPreserveCachedSeatMetadata(
        existing: AccountSnapshot,
        incoming: AccountSnapshot
    ) -> Bool {
        guard incoming.source == "live system auth", self.isWorkspaceSeat(existing) else {
            return false
        }

        let incomingWorkspace = normalizedWorkspaceLabel(
            incoming.workspaceLabel,
            plan: incoming.plan
        )
        let incomingWorkspaceID = AccountIdentity.resolvedWorkspaceID(
            accountId: incoming.accountId,
            workspaceId: incoming.workspaceId
        )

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

    private func collapsedBrokenSystemSnapshots(
        in accounts: [AccountSnapshot]
    ) -> [AccountSnapshot] {
        var workspaceProfiles: Set<String>?
        return accounts.filter { candidate in
            guard self.isBrokenSeatFallbackSnapshot(candidate),
                  let profile = normalizedSystemAuthProfileID(candidate.systemAuthProfileId)
            else {
                return true
            }
            if workspaceProfiles == nil {
                workspaceProfiles = Set(accounts.lazy.filter(self.isWorkspaceSeat).compactMap {
                    normalizedSystemAuthProfileID($0.systemAuthProfileId)
                })
            }
            return workspaceProfiles?.contains(profile) != true
        }
    }

    private func snapshotRecency(_ account: AccountSnapshot) -> Date {
        ISO8601DateFormatter().date(from: account.lastSyncedAt) ?? .distantPast
    }

    private enum SeatKey: Hashable {
        case email(String, workspace: String?)
        case profile(String, workspace: String?)
    }

    private func supersessionKeys(for account: AccountSnapshot, incoming: Bool) -> [SeatKey] {
        guard account.source == "live system auth" else { return [] }
        var slot = AccountIdentity.resolvedWorkspaceID(
            accountId: account.accountId,
            workspaceId: account.workspaceId
        )?.lowercased()
        // Rotated user IDs share a personal slot. Only a scoped incoming seat can win it.
        if slot == nil || slot?.hasPrefix("user-") == true {
            guard (!incoming || slot != nil), isPersonalPlan(account.plan),
                  normalizedWorkspaceLabel(account.workspaceLabel, plan: account.plan) == "Personal"
            else { return [] }
            slot = nil
        }

        var keys: [SeatKey] = [.email(AccountIdentity.normalizedEmail(account.email), workspace: slot)]
        if let profile = normalizedSystemAuthProfileID(account.systemAuthProfileId) {
            keys.append(.profile(profile, workspace: slot))
        }
        return keys
    }

    private func discardingSupersededSystemSnapshots(
        _ accounts: [AccountSnapshot],
        incoming: [AccountSnapshot]
    ) -> [AccountSnapshot] {
        var candidates: [SeatKey: [AccountSnapshot]] = [:]
        for account in incoming {
            for key in self.supersessionKeys(for: account, incoming: true) {
                candidates[key, default: []].append(account)
            }
        }
        guard !candidates.isEmpty else { return accounts }

        return accounts.filter { existing in
            !self.supersessionKeys(for: existing, incoming: false).contains { key in
                candidates[key]?.contains { candidate in
                    candidate.accountId != existing.accountId
                        && self.candidateWinsSystemSnapshot(candidate, existing: existing)
                } == true
            }
        }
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
