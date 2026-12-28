import Foundation
import SwiftUI

final class CacheStore {
    private let durableStore: DurableStoreCoordinator

    init(durableStore: DurableStoreCoordinator) {
        self.durableStore = durableStore
    }
    private let snapshotMerger = AccountSnapshotMerger()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    func load(afterMigration: ([AccountSnapshot], [AccountSnapshot]) -> Void) throws -> CachePayload {
        let payload = try self.durableStore.loadCache(
            fallback: self.emptyPayload()
        )

        let migratedPayload = self.compactLoadedAccounts(
            in: self.migrateLegacyAccounts(in: payload)
        )
        let migratedData = try? self.encoder.encode(migratedPayload)
        let originalData = try? self.encoder.encode(payload)

        if migratedData != originalData {
            try self.save(migratedPayload)
            afterMigration(payload.accounts, migratedPayload.accounts)
        }

        return migratedPayload
    }

    func save(_ payload: CachePayload) throws {
        try self.durableStore.saveCache(
            payload,
            event: "cache.save"
        )
    }

    private func emptyPayload() -> CachePayload {
        CachePayload(
            meta: CacheMeta(
                source: "native-swift-cache"
            ),
            accounts: []
        )
    }

    private func migrateLegacyAccounts(in payload: CachePayload) -> CachePayload {
        var accountsByIdentity: [String: AccountSnapshot] = [:]

        for account in payload.accounts {
            let normalizedAccount = self.normalizedAccountIdentity(
                for: account
            )
            let prior = accountsByIdentity[normalizedAccount.accountId]
            accountsByIdentity[normalizedAccount.accountId] = self.preferredAccountSnapshot(
                current: prior,
                candidate: normalizedAccount
            )
        }

        let migratedAccounts = accountsByIdentity.values.sorted {
            $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending
        }

        return CachePayload(
            meta: CacheMeta(
                source: payload.meta.source
            ),
            accounts: migratedAccounts
        )
    }

    private func compactLoadedAccounts(in payload: CachePayload) -> CachePayload {
        self.snapshotMerger.merge(
            existing: CachePayload(
                meta: CacheMeta(source: payload.meta.source),
                accounts: []
            ),
            incoming: payload.accounts,
            systemStateWasRefreshed: false
        )
    }

    private func normalizedAccountIdentity(
        for account: AccountSnapshot
    ) -> AccountSnapshot {
        let identity = AccountIdentity.key(for: account)

        return AccountSnapshot(
            accountId: identity.storageKey,
            label: account.label,
            email: account.email,
            workspaceId: identity.workspaceSlot,
            workspaceLabel: account.workspaceLabel,
            plan: account.plan,
            source: account.source,
            systemAuthProfileId: account.systemAuthProfileId,
            isCurrentSystemAccount: account.isCurrentSystemAccount,
            lastSyncedAt: account.lastSyncedAt,
            usageWindows: account.usageWindows,
            resetCredits: account.resetCredits
        )
    }

    private func preferredAccountSnapshot(
        current: AccountSnapshot?,
        candidate: AccountSnapshot
    ) -> AccountSnapshot {
        guard let current else {
            return candidate
        }

        let currentDate = ISO8601DateFormatter().date(from: current.lastSyncedAt) ?? .distantPast
        let candidateDate = ISO8601DateFormatter().date(from: candidate.lastSyncedAt) ?? .distantPast
        return candidateDate >= currentDate ? candidate : current
    }
}

final class DisplayNameStore: ObservableObject {
    @Published private(set) var displayNames: [String: String]

    private let durableStore = DurableStoreCoordinator.shared

    init(displayNames: [String: String]? = nil) {
        self.displayNames = displayNames ?? (try? self.durableStore.loadDisplayNames()) ?? [:]
    }

    private func persistDisplayNames(_ displayNames: [String: String]) {
        self.displayNames = displayNames
        try? self.durableStore.saveDisplayNames(
            displayNames,
            event: "display_names.save"
        )
    }

    private func normalizedEmail(for account: AccountSnapshot) -> String {
        AccountIdentity.normalizedEmail(account.email)
    }

    func editableDisplayName(for account: AccountSnapshot) -> String {
        let email = self.normalizedEmail(for: account)
        guard !email.isEmpty else {
            return ""
        }

        return self.displayNames[email]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func displayName(for account: AccountSnapshot) -> String {
        let displayName = self.editableDisplayName(for: account)
        return displayName.isEmpty ? account.label : displayName
    }

    func saveDisplayNames(_ values: [String: String], for accounts: [AccountSnapshot]) {
        guard var nextDisplayNames = try? self.durableStore.loadDisplayNames() else { return }

        for account in accounts {
            let email = self.normalizedEmail(for: account)
            let trimmed = values[account.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            guard !email.isEmpty else {
                continue
            }

            if !trimmed.isEmpty {
                nextDisplayNames[email] = trimmed
            } else {
                nextDisplayNames.removeValue(forKey: email)
            }
        }

        self.persistDisplayNames(nextDisplayNames)
    }

    func removeDisplayName(for account: AccountSnapshot) {
        guard var nextDisplayNames = try? self.durableStore.loadDisplayNames() else { return }
        let email = self.normalizedEmail(for: account)

        if !email.isEmpty {
            nextDisplayNames.removeValue(forKey: email)
        }

        self.persistDisplayNames(nextDisplayNames)
    }
}

@MainActor
final class ManualUsageLockStore: ObservableObject {
    static let shared = ManualUsageLockStore()
    @Published private(set) var deadlines: [String: Double]
    private let defaults: UserDefaults
    private static let defaultsKey = "manualFiveHourLocks"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.deadlines = defaults.dictionary(forKey: Self.defaultsKey) as? [String: Double] ?? [:]
    }

    func reconcile(from previous: [AccountSnapshot], to accounts: [AccountSnapshot],
                   afterSaving save: () throws -> Void) rethrows {
        try save()
        reconcile(from: previous, to: accounts)
    }

    func reconcile(from previous: [AccountSnapshot], to accounts: [AccountSnapshot]) {
        guard !deadlines.isEmpty else { return }
        var updated = deadlines
        let keys = Set(accounts.map { AccountIdentity.key(for: $0).storageKey })
        for old in previous {
            let identity = AccountIdentity.key(for: old)
            let label = old.workspaceLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let legacy = (identity.normalizedEmail.isEmpty ? "workspace" : identity.normalizedEmail) + "::" + label
            if identity.workspaceSlot == nil, old.accountId == legacy, !label.isEmpty, !keys.contains(legacy),
               let deadline = updated.removeValue(forKey: legacy) {
                updated[identity.storageKey] = max(updated[identity.storageKey] ?? 0, deadline)
            }
            guard !keys.contains(identity.storageKey), let deadline = updated[identity.storageKey],
                  old.source == "live system auth", isPersonalPlan(old.plan),
                  normalizedWorkspaceLabel(old.workspaceLabel, plan: old.plan) == "Personal",
                  identity.workspaceSlot?.hasPrefix("user-") != false,
                  !identity.normalizedEmail.isEmpty,
                  let profile = normalizedSystemAuthProfileID(old.systemAuthProfileId) else { continue }
            let targets = accounts.filter { candidate in
                let key = AccountIdentity.key(for: candidate)
                return candidate.source == old.source && key.normalizedEmail == identity.normalizedEmail
                    && key.workspaceSlot?.hasPrefix("user-") == true && isPersonalPlan(candidate.plan)
                    && normalizedWorkspaceLabel(candidate.workspaceLabel, plan: candidate.plan) == "Personal"
                    && normalizedSystemAuthProfileID(candidate.systemAuthProfileId) == profile
            }
            guard targets.count == 1, let target = targets.first else { continue }
            let key = AccountIdentity.key(for: target).storageKey
            updated.removeValue(forKey: identity.storageKey)
            updated[key] = max(updated[key] ?? 0, deadline)
        }
        if updated != deadlines {
            deadlines = updated
            defaults.set(updated, forKey: Self.defaultsKey)
        }
    }

    func deadline(for account: AccountSnapshot, now: Date = Date()) -> Date? {
        guard let epoch = deadlines[AccountIdentity.key(for: account).storageKey],
              epoch > now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: epoch)
    }

    func availableReset(for account: AccountSnapshot, now: Date = Date()) -> Date? {
        guard let window = account.fiveHourWindow,
              let reset = parseISO8601Date(window.resetsAt), reset > now else { return nil }
        return reset
    }

    func lock(_ account: AccountSnapshot, now: Date = Date()) {
        guard let reset = availableReset(for: account, now: now) else { return }
        deadlines = deadlines.filter { $0.value > now.timeIntervalSince1970 }
        deadlines[AccountIdentity.key(for: account).storageKey] = reset.timeIntervalSince1970
        defaults.set(deadlines, forKey: Self.defaultsKey)
    }

    func unlock(_ account: AccountSnapshot) {
        deadlines.removeValue(forKey: AccountIdentity.key(for: account).storageKey)
        defaults.set(deadlines, forKey: Self.defaultsKey)
    }
}
