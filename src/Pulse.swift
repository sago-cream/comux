import CryptoKit
import Foundation
import SwiftUI

enum RefreshFreshnessPolicy {
    static let menuMaximumAge: TimeInterval = 30

    static func shouldRefresh(
        lastCompletedAt: Date?,
        now: Date,
        maximumAge: TimeInterval
    ) -> Bool {
        guard let lastCompletedAt else {
            return true
        }

        return now.timeIntervalSince(lastCompletedAt) >= maximumAge
    }
}

enum RefreshRequestKind {
    case passive
    case stateChange
}

enum RefreshCoalescingPolicy {
    static func shouldQueueFollowUp(
        isSyncing: Bool,
        requestKind: RefreshRequestKind
    ) -> Bool {
        isSyncing && requestKind == .stateChange
    }
}

enum RefreshPublicationPolicy {
    static func shouldPublish(
        snapshotCount: Int,
        systemStateWasRefreshed: Bool
    ) -> Bool {
        systemStateWasRefreshed || snapshotCount > 0
    }
}

enum RefreshConcurrencyPolicy {
    static let maximumConcurrentFetches = 3
}

struct RefreshRetryBackoff {
    private(set) var nextDelay: TimeInterval = 1

    mutating func takeDelay() -> TimeInterval {
        let delay = nextDelay
        nextDelay = min(nextDelay * 2, 120)
        return delay
    }

    mutating func reset() {
        nextDelay = 1
    }
}

// The menu never needs access to cookies or endpoint URLs.
struct ImportedSource: Identifiable, Equatable {
    let id: String
    let title: String
    private let credentialFingerprint: SHA256.Digest

    init(_ config: AccountConfig) {
        id = config.id
        credentialFingerprint = SHA256.hash(data: Data(config.chatGPTCookie.utf8))
        title = [config.email, config.workspaceLabel, config.id].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

@MainActor
final class PulseCoordinator: ObservableObject {
    @Published var cache = CachePayload(
        meta: CacheMeta(
            source: "native-swift-cache"
        ),
        accounts: []
    ) {
        didSet { scheduleResetNotification() }
    }
    @Published private(set) var removableAccountIDs = Set<String>()

    @Published private(set) var importedSources: [ImportedSource] = []
    @Published var storageError: String?
    private let locks: ManualUsageLockStore?
    private let cacheStore: CacheStore
    private let durableStore: DurableStoreCoordinator
    private let authURL: URL

    private let systemFetch: (@MainActor (SystemAuthIdentity) async throws -> [AccountSnapshot])?
    private let cookieFetch: (@MainActor (AccountConfig) async throws -> AccountSnapshot)?

    init(
        durableStore: DurableStoreCoordinator = .shared,
        authURL: URL = ComuxPaths.codexAuth,
        systemFetch: (@MainActor (SystemAuthIdentity) async throws -> [AccountSnapshot])? = nil,
        cookieFetch: (@MainActor (AccountConfig) async throws -> AccountSnapshot)? = nil
    ) {
        self.systemFetch = systemFetch
        self.cookieFetch = cookieFetch
        locks = durableStore === DurableStoreCoordinator.shared ? .shared : nil
        self.durableStore = durableStore
        self.cacheStore = CacheStore(durableStore: durableStore)
        self.authURL = authURL
    }

    private let snapshotMerger = AccountSnapshotMerger()
    private let authenticatedSession = CodexAuthenticatedSession.shared
    private var hasLoadedCache = false
    private var hasStarted = false
    private var isSyncing = false
    nonisolated(unsafe) private var syncTimer: Timer?
    nonisolated(unsafe) private var authMonitorSource: DispatchSourceFileSystemObject?
    private var discoveryTask: Task<Void, Never>?
    private var retryAfter: Date?
    private var workspaceCooldowns = WorkspaceCooldowns()
    private var lastObservedAuthSignature: AuthFileSignature?
    private var lastSyncCompletedAt: Date?
    nonisolated(unsafe) private var resetTimer: Timer?
    private(set) var cookieTask: Task<Void, Never>?
    private var cookieCooldowns = WorkspaceCooldowns()
    private var liveKeys = Set<String>()
    private var authRetryTask: Task<Void, Never>?
    private var authRetryBackoff = RefreshRetryBackoff()
    private var needsSyncAfterCurrent = false
    private var removalSuppressions = AccountRemovalSuppressions()

    func start() {
        guard !self.hasStarted else {
            return
        }

        self.hasStarted = true
        self.loadCacheIfNeeded()
        self.lastObservedAuthSignature = self.currentAuthFileSignature()
        self.startAuthFileMonitor()

        Task {
            await self.syncNow()
        }

        self.syncTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.syncNow()
            }
        }
    }

    deinit {
        self.cookieTask?.cancel()
        self.syncTimer?.invalidate()
        self.resetTimer?.invalidate()
        self.authRetryTask?.cancel()
        self.authMonitorSource?.cancel()
        self.discoveryTask?.cancel()
    }

    private func scheduleResetNotification() {
        resetTimer?.invalidate()
        let windows = cache.accounts.flatMap(\.usageWindows)
        guard let date = nextUsageReset(windows, after: Date()) else { return }
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.objectWillChange.send()
                self?.scheduleResetNotification()
            }
        }
        resetTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func syncNow(requestKind: RefreshRequestKind = .passive) async {
        if requestKind == .stateChange {
            authRetryTask?.cancel()
            authRetryTask = nil
        }
        if self.isSyncing {
            if RefreshCoalescingPolicy.shouldQueueFollowUp(
                isSyncing: true,
                requestKind: requestKind
            ) {
                self.needsSyncAfterCurrent = true
            }
            return
        }

        repeat {
            self.needsSyncAfterCurrent = false
            self.isSyncing = true
            await self.performSyncNow()
            self.lastSyncCompletedAt = Date()
            self.isSyncing = false
        } while self.needsSyncAfterCurrent
    }

    func syncIfMenuCacheIsStale(now: Date = Date()) async {
        guard RefreshFreshnessPolicy.shouldRefresh(
            lastCompletedAt: self.lastSyncCompletedAt,
            now: now,
            maximumAge: RefreshFreshnessPolicy.menuMaximumAge
        ) else {
            return
        }

        await self.syncNow()
    }

    private func loadCacheIfNeeded() {
        guard !hasLoadedCache else { return }
        let stored: CachePayload
        do {
            stored = try cacheStore.load { locks?.reconcile(from: $0, to: $1) }
            storageError = nil
        } catch {
            storageError = "Couldn’t load saved accounts. Comux will retry. " + error.localizedDescription
            return
        }
        cache = stored
        removableAccountIDs = AccountRemovalResolver.removableAccountIDs(for: stored.accounts)
        hasLoadedCache = true
    }

    private func performSyncNow() async {
        loadCacheIfNeeded()
        guard hasLoadedCache else { return }
        self.removalSuppressions.beginRefresh()
        var incomingSnapshots: [AccountSnapshot] = []
        var didRefreshSystemState = false

        let signature = currentAuthFileSignature()
        if signature != lastObservedAuthSignature {
            resetAuthRefreshRetry()
            lastObservedAuthSignature = signature
        }
        let identity = try? loadSystemIdentity()
        if cache.accounts.contains(where: { $0.isCurrentSystemAccount == true && identity?.matchesCurrent($0) != true }) {
            publishMergedSnapshots([], systemStateWasRefreshed: true)
        }

        if let retryAfter, retryAfter > Date() {
            scheduleAuthRefreshRetryIfNeeded()
        } else {
            do {
                let systemRefresh = try await self.buildSystemSnapshotRefresh()
                self.resetAuthRefreshRetry()
                incomingSnapshots.append(contentsOf: systemRefresh)
                didRefreshSystemState = true
            } catch {
                if SystemRefreshErrorPolicy.shouldTreatAsRefreshedSystemState(error) {
                    self.resetAuthRefreshRetry()
                    didRefreshSystemState = true
                    self.removalSuppressions.clearSystemAuthSuppressions()
                } else {
                    retryAfter = (error as? RefreshThrottle)?.until
                    self.scheduleAuthRefreshRetryIfNeeded()
                }
            }
        }

        guard signature == currentAuthFileSignature(), !needsSyncAfterCurrent else {
            resetAuthRefreshRetry()
            needsSyncAfterCurrent = true
            return
        }
        if didRefreshSystemState { liveKeys = Set(incomingSnapshots.map(\.accountId)) }
        if RefreshPublicationPolicy.shouldPublish(
            snapshotCount: incomingSnapshots.count,
            systemStateWasRefreshed: didRefreshSystemState
        ) {
            self.publishMergedSnapshots(
                incomingSnapshots,
                systemStateWasRefreshed: didRefreshSystemState
            )
        }
        // Cookie latency must not hold the system refresh or its next timer tick.
        guard cookieTask == nil else { return }
        do {
            let configs = try durableStore.loadConfig(fallback: .default).accounts
            importedSources = configs.map(ImportedSource.init)
            guard !configs.isEmpty else { return }
            cookieTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.cookieTask = nil }
                await self.refreshCookies(configs)
            }
        } catch {
            storageError = "Couldn’t load imported accounts. " + error.localizedDescription
        }
    }

    private func refreshCookies(_ requests: [AccountConfig]) async {
        let results = try? await BoundedConcurrency.map(
            requests, limit: RefreshConcurrencyPolicy.maximumConcurrentFetches
        ) { [self] config in
            await self.cookieResult(config)
        }
        guard !Task.isCancelled, let results else { return }
        do {
            let current = try durableStore.loadConfig(fallback: .default).accounts
            var snapshots: [AccountSnapshot] = []
            for (config, result) in zip(requests, results) {
                guard let snapshot = result, current.contains(config),
                      !removalSuppressions.shouldDiscardReply(snapshot, requestedBy: config) else { continue }
                let key = snapshot.accountId
                if config.snapshotKey != key {
                    guard try durableStore.bindCookieSource(config, to: key) else { continue }
                }
                guard !liveKeys.contains(key), !cache.accounts.contains(where: {
                    $0.accountId == key && $0.isCurrentSystemAccount == true
                }) else { continue }
                snapshots.append(snapshot)
            }
            if !snapshots.isEmpty { publishMergedSnapshots(snapshots) }
        } catch {
            storageError = "Couldn’t save imported account sources. " + error.localizedDescription
        }
    }

    private func cookieResult(_ config: AccountConfig) async -> AccountSnapshot? {
        guard cookieCooldowns.allows(config.id) else { return nil }
        do { return try await buildCookieSnapshot(for: config) }
        catch let limit as RefreshThrottle {
            cookieCooldowns.deferRequests(config.id, until: limit.until)
        } catch {}
        return nil

    }

    func stopImport(_ source: ImportedSource) {
        do {
            let configs = try durableStore.loadConfig(fallback: .default).accounts
            guard let selected = configs.first(where: { ImportedSource($0) == source }) else {
                importedSources = configs.map(ImportedSource.init)
                storageError = "The imported source changed. Select it again to remove it."
                return
            }
            try durableStore.removeImport(selected)
            storageError = nil
            cookieTask?.cancel()
            importedSources = configs.filter { $0.id != source.id }.map(ImportedSource.init)
        } catch {
            storageError = "Couldn’t remove the imported source. " + error.localizedDescription
        }
    }

    func isRemovable(_ account: AccountSnapshot) -> Bool {
        self.removableAccountIDs.contains(account.accountId)
    }

    func removeAccount(_ account: AccountSnapshot) throws {
        let existingConfig = try durableStore.loadConfig(fallback: .default)
        let removal = AccountRemovalResolver.remove(
            account,
            from: self.cache,
            config: existingConfig
        )

        guard removal.cache.accounts.count != self.cache.accounts.count
            || removal.config.accounts.count != existingConfig.accounts.count
        else {
            return
        }

        try self.durableStore.saveCacheAndConfig(
            cache: removal.cache,
            config: removal.config,
            event: "account.remove"
        )

        cookieTask?.cancel()
        importedSources = removal.config.accounts.map(ImportedSource.init)
        self.removalSuppressions.suppressRemoval(of: account)
        self.cache = removal.cache
        self.removableAccountIDs = AccountRemovalResolver.removableAccountIDs(
            for: removal.cache.accounts
        )
    }

    private func buildSystemSnapshotRefresh() async throws -> [AccountSnapshot] {
        guard let identity = try self.loadSystemIdentity() else {
            self.removalSuppressions.clearSystemAuthSuppressions()
            return []
        }

        if let systemFetch { return try await systemFetch(identity) }
        let currentUsage = try await self.fetchUsagePayload(
            accessToken: identity.accessToken,
            cookieHeader: nil,
            usageEndpoint: "https://chatgpt.com/backend-api/wham/usage",
            accountHeader: identity.accountId
        )
        try UsageIdentity.validate(currentUsage, email: identity.email, workspace: identity.accountId)
        let currentWorkspaceAccountID = self.normalizeWorkspaceAccountID(
            (currentUsage["account_id"] as? String) ?? identity.accountId
        )
        let apiUsageWindows = UsageWindowPayloadParser.parse(
            rateLimit: currentUsage["rate_limit"] as? [String: Any]
        )
        let currentWorkspaceAccountHeader = (currentUsage["account_id"] as? String)
            ?? identity.accountId
        async let preferredCurrentRateLimits = self.readCurrentRateLimits(
            apiUsageWindows: apiUsageWindows,
            accessToken: identity.accessToken,
            accountHeader: currentWorkspaceAccountHeader
        )
        let workspaceItems = try await self.fetchWorkspaceItems(
            accessToken: identity.accessToken,
            cookieHeader: nil,
            accountHeader: identity.accountId ?? currentWorkspaceAccountID
        )
        let currentRateLimits = await preferredCurrentRateLimits

        var indexedSnapshots: [(Int, AccountSnapshot)] = []
        var remoteWorkspaceItems: [(Int, WorkspaceItem)] = []

        for (index, workspaceItem) in workspaceItems.enumerated() {
            let workspaceAccountID = AccountIdentity.trimmedWorkspaceID(workspaceItem.id)
            guard self.normalizeWorkspaceAccountID(workspaceAccountID) == currentWorkspaceAccountID else {
                remoteWorkspaceItems.append((index, workspaceItem))
                continue
            }

            let snapshot = try self.normalizeUsage(
                currentUsage,
                label: identity.name ?? currentUsage["email"] as? String ?? identity.email ?? "Current system account",
                email: currentUsage["email"] as? String ?? identity.email ?? "Unknown account",
                workspaceID: workspaceItem.id,
                workspaceLabel: self.resolveWorkspaceName(
                    currentUsage,
                    workspaceItem: workspaceItem,
                    identity: identity
                ),
                plan: self.displayPlan(currentUsage["plan_type"] as? String ?? identity.planType),
                source: "live system auth",
                systemAuthProfileID: normalizedSystemAuthProfileID(identity.subject ?? identity.email),
                isCurrentSystemAccount: true,
                resetCredits: currentRateLimits.resetCredits,
                preferredUsageWindows: currentRateLimits.usageWindows
            )
            indexedSnapshots.append((index, snapshot))
        }

        let remoteSnapshots = try await BoundedConcurrency.mapSuccessful(
            remoteWorkspaceItems,
            limit: RefreshConcurrencyPolicy.maximumConcurrentFetches
        ) { [self] indexedWorkspace in
            let (index, workspaceItem) = indexedWorkspace
            return (
                index,
                try await self.buildRemoteWorkspaceSnapshot(
                    workspaceItem,
                    identity: identity
                )
            )
        }
        indexedSnapshots.append(contentsOf: remoteSnapshots.compactMap { index, snapshot in
            snapshot.map { (index, $0) }
        })

        var snapshots = indexedSnapshots
            .sorted { $0.0 < $1.0 }
            .map(\.1)

        if snapshots.allSatisfy({ $0.isCurrentSystemAccount != true }) {
            snapshots.append(
                try self.buildCurrentSystemSnapshot(
                    currentUsage,
                    identity: identity,
                    resetCredits: currentRateLimits.resetCredits,
                    preferredUsageWindows: currentRateLimits.usageWindows
                )
            )
        }

        return snapshots
    }

    private func buildRemoteWorkspaceSnapshot(
        _ workspaceItem: WorkspaceItem,
        identity: SystemAuthIdentity
    ) async throws -> AccountSnapshot? {
        let workspaceAccountID = AccountIdentity.trimmedWorkspaceID(workspaceItem.id)
        guard workspaceCooldowns.allows(workspaceItem.id) else { return nil }
        let rawUsage: [String: Any]
        do {
            rawUsage = try await self.fetchUsagePayload(
                accessToken: identity.accessToken,
                cookieHeader: nil,
                usageEndpoint: "https://chatgpt.com/backend-api/wham/usage",
                accountHeader: workspaceAccountID
            )
        } catch let throttle as RefreshThrottle {
            workspaceCooldowns.deferRequests(workspaceItem.id, until: throttle.until)
            return nil
        }
        try UsageIdentity.validate(rawUsage, email: identity.email, workspace: workspaceAccountID)
        let resetCredits = try? await self.fetchRateLimitResetCredits(
            accessToken: identity.accessToken,
            cookieHeader: nil,
            usageEndpoint: nil,
            accountHeader: workspaceAccountID
        )

        return try self.normalizeUsage(
            rawUsage,
            label: identity.name ?? rawUsage["email"] as? String ?? identity.email ?? "Current system account",
            email: rawUsage["email"] as? String ?? identity.email ?? "Unknown account",
            workspaceID: workspaceItem.id,
            workspaceLabel: self.resolveWorkspaceName(
                rawUsage,
                workspaceItem: workspaceItem,
                identity: identity
            ),
            plan: self.displayPlan(rawUsage["plan_type"] as? String ?? identity.planType),
            source: "live system auth",
            systemAuthProfileID: normalizedSystemAuthProfileID(identity.subject ?? identity.email),
            isCurrentSystemAccount: false,
            resetCredits: resetCredits
        )
    }

    private func readCurrentRateLimits(
        apiUsageWindows: [UsageWindow],
        accessToken: String,
        accountHeader: String?
    ) async -> CodexRateLimitsSnapshot {
        let apiResetCredits = try? await self.fetchRateLimitResetCredits(
            accessToken: accessToken,
            cookieHeader: nil,
            usageEndpoint: nil,
            accountHeader: accountHeader
        )
        let appServer = CodexRateLimitsSourceResolver.needsAppServer(
            apiUsageWindows: apiUsageWindows
        )
            ? await CodexAppServerRateLimitsReader.read()
            : nil

        return CodexRateLimitsSourceResolver.resolve(
            apiUsageWindows: apiUsageWindows,
            apiResetCredits: apiResetCredits,
            appServer: appServer
        )
    }

    private func buildCurrentSystemSnapshot(
        _ currentUsage: [String: Any],
        identity: SystemAuthIdentity,
        resetCredits: CodexResetCredits?,
        preferredUsageWindows: [UsageWindow]?
    ) throws -> AccountSnapshot {
        let plan = self.displayPlan(currentUsage["plan_type"] as? String ?? identity.planType)
        let workspaceLabel = self.resolveWorkspaceLabel(
            payload: currentUsage,
            fallback: ""
        )
        let workspaceID = AccountIdentity.preferredStorageWorkspaceID(
            workspaceId: currentUsage["account_id"] as? String,
            fallbackAccountId: identity.accountId
        )

        return try self.normalizeUsage(
            currentUsage,
            label: identity.name ?? currentUsage["email"] as? String ?? identity.email ?? "Current system account",
            email: currentUsage["email"] as? String ?? identity.email ?? "Unknown account",
            workspaceID: workspaceID,
            workspaceLabel: workspaceLabel,
            plan: plan,
            source: "live system auth",
            systemAuthProfileID: normalizedSystemAuthProfileID(identity.subject ?? identity.email),
            isCurrentSystemAccount: true,
            resetCredits: resetCredits,
            preferredUsageWindows: preferredUsageWindows
        )
    }

    private func buildCookieSnapshot(for account: AccountConfig) async throws -> AccountSnapshot {
        if let cookieFetch { return try await cookieFetch(account) }
        let accessToken = try await self.fetchAccessToken(for: account)
        let rawUsage = try await self.fetchUsagePayload(
            accessToken: accessToken,
            cookieHeader: account.chatGPTCookie,
            usageEndpoint: account.usageEndpoint ?? "https://chatgpt.com/backend-api/wham/usage",
            accountHeader: account.accountHeader
        )
        try UsageIdentity.validate(rawUsage, email: account.email, workspace: account.accountHeader)
        let workspaceAccountID = AccountIdentity.trimmedWorkspaceID(account.accountHeader)
            ?? AccountIdentity.trimmedWorkspaceID(rawUsage["account_id"] as? String)
        let workspaceLabel = (try? await self.fetchWorkspaceLabel(
            accessToken: accessToken,
            cookieHeader: account.chatGPTCookie,
            workspaceAccountID: workspaceAccountID
        )) ?? account.workspaceLabel
        let resetCredits = try? await self.fetchRateLimitResetCredits(
            accessToken: accessToken,
            cookieHeader: account.chatGPTCookie,
            usageEndpoint: account.usageEndpoint,
            accountHeader: workspaceAccountID
        )

        return try self.normalizeUsage(
            rawUsage,
            label: account.label,
            email: account.email,
            workspaceID: workspaceAccountID,
            workspaceLabel: workspaceLabel,
            plan: self.displayPlan(rawUsage["plan_type"] as? String) == "Codex"
                ? account.plan
                : self.displayPlan(rawUsage["plan_type"] as? String),
            source: account.source ?? "native cookie sync",
            systemAuthProfileID: nil,
            isCurrentSystemAccount: false,
            resetCredits: resetCredits
        )
    }

    private func loadSystemIdentity() throws -> SystemAuthIdentity? {
        guard FileManager.default.fileExists(atPath: authURL.path(percentEncoded: false)) else {
            return nil
        }

        let data = try Data(contentsOf: authURL)
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = payload["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String
        else {
            throw PulseError.invalidAuthFile
        }

        let idToken = tokens["id_token"] as? String
        let idTokenClaims = idToken.flatMap(self.decodeJWTClaims)
        let planClaims = idTokenClaims?["https://api.openai.com/auth"] as? [String: Any]

        return SystemAuthIdentity(
            accessToken: accessToken,
            accountId: tokens["account_id"] as? String,
            email: idTokenClaims?["email"] as? String,
            name: idTokenClaims?["name"] as? String,
            planType: planClaims?["chatgpt_plan_type"] as? String,
            organizationTitles: self.resolveOrganizationTitles(from: planClaims),
            subject: idTokenClaims?["sub"] as? String
        )
    }

    private func decodeJWTClaims(_ token: String) -> [String: Any]? {
        let components = token.split(separator: ".")
        guard components.count > 1 else {
            return nil
        }

        var payload = String(components[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = payload.count % 4

        if padding > 0 {
            payload += String(repeating: "=", count: 4 - padding)
        }

        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        return object
    }

    private func fetchAccessToken(for account: AccountConfig) async throws -> String {
        guard let sessionURL = URL(string: account.sessionEndpoint ?? "https://chatgpt.com/api/auth/session") else {
            throw PulseError.invalidSessionToken
        }
        var request = URLRequest(url: sessionURL)
        request.setValue(account.chatGPTCookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://chatgpt.com", forHTTPHeaderField: "Origin")

        let (data, response) = try await self.authenticatedSession.data(for: request)
        try RefreshThrottle.check(response)
        let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let user = payload?["user"] as? [String: Any] {
            try UsageIdentity.validate(user, email: account.email, workspace: nil)
        }
        let accessToken = payload?["accessToken"] as? String

        guard let accessToken, !accessToken.isEmpty else {
            throw PulseError.invalidSessionToken
        }

        return accessToken
    }

    private func fetchUsagePayload(
        accessToken: String,
        cookieHeader: String?,
        usageEndpoint: String,
        accountHeader: String?
    ) async throws -> [String: Any] {
        guard let url = URL(string: usageEndpoint) else { throw PulseError.invalidUsageResponse }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }

        if let accountHeader, !accountHeader.isEmpty {
            request.setValue(accountHeader, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        let (data, response) = try await self.authenticatedSession.data(for: request)
        try RefreshThrottle.check(response)
        return try UsagePayloadParser.parse(
            data: data,
            response: response
        )
    }

    private func fetchRateLimitResetCredits(
        accessToken: String,
        cookieHeader: String?,
        usageEndpoint: String?,
        accountHeader: String?
    ) async throws -> CodexResetCredits {
        var request = URLRequest(
            url: URL(string: self.rateLimitResetCreditsEndpoint(from: usageEndpoint))!,
            timeoutInterval: 4
        )
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Comux", forHTTPHeaderField: "User-Agent")
        request.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
        request.setValue("Codex Desktop", forHTTPHeaderField: "originator")

        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }

        if let accountHeader, !accountHeader.isEmpty {
            request.setValue(accountHeader, forHTTPHeaderField: "ChatGPT-Account-ID")
        }

        let (data, response) = try await self.authenticatedSession.data(for: request)
        return try ResetCreditsPayloadParser.parse(
            data: data,
            response: response
        )
    }

    private func rateLimitResetCreditsEndpoint(from usageEndpoint: String?) -> String {
        let fallback = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
        guard let usageEndpoint,
              var components = URLComponents(string: usageEndpoint)
        else {
            return fallback
        }

        if components.path.hasSuffix("/wham/usage") {
            components.path = components.path.replacingOccurrences(
                of: "/wham/usage",
                with: "/wham/rate-limit-reset-credits"
            )
            return components.url?.absoluteString ?? fallback
        }

        return fallback
    }

    private func fetchWorkspaceItems(
        accessToken: String,
        cookieHeader: String?,
        accountHeader: String?
    ) async throws -> [WorkspaceItem] {
        let request = WorkspaceLabelResolver.workspaceListRequest(
            accessToken: accessToken,
            cookieHeader: cookieHeader,
            accountHeader: accountHeader
        )
        let (data, response) = try await self.authenticatedSession.data(for: request)
        try RefreshThrottle.check(response)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PulseError.workspaceListUnavailable
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            throw PulseError.workspaceListUnavailable
        }

        let payload = try JSONDecoder().decode(WorkspaceIdentity.self, from: data)
        return payload.items
    }

    private func fetchWorkspaceLabel(
        accessToken: String,
        cookieHeader: String?,
        workspaceAccountID: String?
    ) async throws -> String? {
        let workspaceItems = try await self.fetchWorkspaceItems(
            accessToken: accessToken,
            cookieHeader: cookieHeader,
            accountHeader: workspaceAccountID
        )
        return WorkspaceLabelResolver.resolve(
            workspaceItems: workspaceItems,
            workspaceAccountID: workspaceAccountID,
            normalizeWorkspaceAccountID: self.normalizeWorkspaceAccountID
        )
    }

    private func normalizeUsage(
        _ payload: [String: Any],
        label: String,
        email: String,
        workspaceID: String?,
        workspaceLabel: String,
        plan: String,
        source: String,
        systemAuthProfileID: String?,
        isCurrentSystemAccount: Bool,
        resetCredits: CodexResetCredits?,
        preferredUsageWindows: [UsageWindow]? = nil
    ) throws -> AccountSnapshot {
        let parsedUsageWindows = UsageWindowPayloadParser.parse(
            rateLimit: payload["rate_limit"] as? [String: Any]
        )
        let usageWindows: [UsageWindow]
        if let preferredUsageWindows, !preferredUsageWindows.isEmpty {
            usageWindows = preferredUsageWindows
        } else {
            usageWindows = parsedUsageWindows
        }
        let now = ISO8601DateFormatter().string(from: Date())
        let resolvedWorkspaceLabel = self.resolveWorkspaceLabel(
            payload: payload,
            fallback: workspaceLabel
        )
        let displayWorkspaceLabel = normalizedWorkspaceLabel(
            resolvedWorkspaceLabel,
            plan: plan
        )
        let resolvedPlan = normalizedPlanLabel(
            plan,
            workspaceLabel: displayWorkspaceLabel
        )
        let snapshotKey = AccountIdentity.storageKey(
            email: email,
            workspaceId: workspaceID,
            workspaceLabel: resolvedWorkspaceLabel
        )

        return AccountSnapshot(
            accountId: snapshotKey,
            label: label,
            email: email,
            workspaceId: workspaceID,
            workspaceLabel: resolvedWorkspaceLabel,
            plan: resolvedPlan,
            source: source,
            systemAuthProfileId: systemAuthProfileID,
            isCurrentSystemAccount: isCurrentSystemAccount,
            lastSyncedAt: now,
            usageWindows: usageWindows,
            resetCredits: resetCredits
        )
    }

    private func resolveWorkspaceLabel(
        payload: [String: Any],
        fallback: String
    ) -> String {
        let directCandidates = [
            "workspace_name",
            "workspaceName",
            "team_workspace_name",
            "teamWorkspaceName",
            "current_workspace_name",
            "currentWorkspaceName",
            "organization_name",
            "organizationName",
            "account_organization",
            "accountOrganization"
        ]

        for key in directCandidates {
            if let value = payload[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }

        let nestedCandidates = [
            "workspace",
            "current_workspace",
            "team",
            "organization",
            "account",
            "identity",
            "subscription"
        ]

        for key in nestedCandidates {
            guard let nested = payload[key] as? [String: Any] else {
                continue
            }

            for nestedKey in [
                "name",
                "title",
                "workspace_name",
                "display_name",
                "organization_name",
                "account_organization"
            ] {
                if let value = nested[nestedKey] as? String,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
            }
        }

        return fallback
    }

    private func resolveOrganizationTitles(from authClaims: [String: Any]?) -> [String] {
        guard let organizations = authClaims?["organizations"] as? [[String: Any]] else {
            return []
        }

        return organizations.compactMap { organization in
            for key in ["title", "name", "display_name"] {
                if let value = organization[key] as? String {
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return trimmed
                    }
                }
            }

            return nil
        }
    }

    private func defaultWorkspaceLabel(for identity: SystemAuthIdentity, plan: String?) -> String {
        if isPersonalPlan(self.displayPlan(plan)) {
            return "Personal"
        }

        if let organizationTitle = identity.organizationTitles.first(where: {
            $0.caseInsensitiveCompare("Personal") != .orderedSame
        }) {
            return organizationTitle
        }

        return "Personal"
    }

    private func resolveWorkspaceName(
        _ payload: [String: Any],
        workspaceItem: WorkspaceItem?,
        identity: SystemAuthIdentity
    ) -> String {
        let fallbackName = workspaceItem?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let payloadPlan = payload["plan_type"] as? String ?? identity.planType
        let fallback = fallbackName.isEmpty
            ? self.defaultWorkspaceLabel(for: identity, plan: payloadPlan)
            : fallbackName

        return self.resolveWorkspaceLabel(
            payload: payload,
            fallback: fallback
        )
    }

    private func normalizeWorkspaceAccountID(_ value: String?) -> String? {
        AccountIdentity.trimmedWorkspaceID(value)?.lowercased()
    }

    private func displayPlan(_ rawPlan: String?) -> String {
        guard let rawPlan, !rawPlan.isEmpty else {
            return "Codex"
        }

        return "Codex \(rawPlan.prefix(1).uppercased())\(rawPlan.dropFirst())"
    }

    private func publishMergedSnapshots(
        _ snapshots: [AccountSnapshot],
        systemStateWasRefreshed: Bool = false
    ) {
        let unsuppressedSnapshots = snapshots.filter {
            !self.removalSuppressions.shouldSuppress($0)
        }
        let merged = self.snapshotMerger.merge(
            existing: self.cache,
            incoming: unsuppressedSnapshots,
            systemStateWasRefreshed: systemStateWasRefreshed
        )

        do {
            if let locks {
                try locks.reconcile(from: cache.accounts, to: merged.accounts) {
                    try cacheStore.save(merged)
                }
            } else {
                try cacheStore.save(merged)
            }
            storageError = nil
        } catch {
            storageError = "Couldn’t save refreshed accounts. " + error.localizedDescription
            // Never leave an obsolete current indicator visible after logout.
            if systemStateWasRefreshed {
                cache = snapshotMerger.merge(existing: cache, incoming: [], systemStateWasRefreshed: true)
            }
            return
        }
        self.cache = merged
        self.removableAccountIDs = AccountRemovalResolver.removableAccountIDs(
            for: merged.accounts
        )
    }

    private func resetAuthRefreshRetry() {
        self.authRetryTask?.cancel()
        self.authRetryTask = nil
        self.authRetryBackoff.reset()
        retryAfter = nil
    }

    private func scheduleAuthRefreshRetryIfNeeded() {
        guard self.authRetryTask == nil else {
            return
        }

        // Keep the first retry fast for session transitions, then back off
        // during outages instead of refreshing every account once a second.
        let delay = min(86400, max(self.authRetryBackoff.takeDelay(), retryAfter?.timeIntervalSinceNow ?? 0))
        self.authRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.authRetryTask = nil
            await self.syncNow()
        }
    }

    private func startAuthFileMonitor() {
        let authDirectoryURL = authURL.deletingLastPathComponent()
        let directoryPath = authDirectoryURL.path(percentEncoded: false)
        let fileDescriptor = open(directoryPath, O_EVTONLY)

        guard fileDescriptor >= 0 else {
            discoveryTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.startAuthFileMonitor()
            }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: DispatchQueue.main
        )

        source.setEventHandler { [weak self] in
            guard let self, let monitor = self.authMonitorSource else { return }
            if !monitor.data.intersection([.delete, .rename]).isEmpty {
                monitor.cancel()
                self.authMonitorSource = nil
                self.startAuthFileMonitor()
            }
            self.authFileChangedIfNeeded()
        }
        source.setCancelHandler { close(fileDescriptor) }
        self.authMonitorSource = source
        source.resume()
        authFileChangedIfNeeded()
    }

    private func authFileChangedIfNeeded() {
        let signature = currentAuthFileSignature()
        guard signature != lastObservedAuthSignature else { return }
        lastObservedAuthSignature = signature
        resetAuthRefreshRetry()
        Task { @MainActor in await self.syncNow(requestKind: .stateChange) }
    }

    private func currentAuthFileSignature() -> AuthFileSignature? {
        let authPath = authURL.path(percentEncoded: false)

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: authPath) else {
            return nil
        }

        let modificationDate = attributes[.modificationDate] as? Date ?? .distantPast
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0

        return AuthFileSignature(
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            modificationDate: modificationDate,
            size: size
        )
    }
}

private struct AuthFileSignature: Equatable {
    let inode: UInt64?
    let modificationDate: Date
    let size: Int64
}

struct AccountRemovalSuppressions {
    private var systemAuthIdentities = Set<String>()
    private var removedThisRefresh = Set<String>()

    mutating func beginRefresh() {
        self.removedThisRefresh.removeAll()
    }

    mutating func suppressRemoval(of account: AccountSnapshot) {
        let identity = AccountRemovalResolver.identity(for: account)
        self.removedThisRefresh.insert(identity)
        guard AccountRemovalResolver.shouldSuppressRefreshAfterRemoval(account) else {
            return
        }

        self.systemAuthIdentities.insert(identity)
    }

    func shouldDiscardReply(_ snapshot: AccountSnapshot, requestedBy account: AccountConfig) -> Bool {
        guard !self.removedThisRefresh.isEmpty else { return false }
        return self.removedThisRefresh.contains(AccountIdentity.key(for: account).storageKey)
            || self.removedThisRefresh.contains(AccountRemovalResolver.identity(for: snapshot))
    }

    mutating func clearSystemAuthSuppressions() {
        self.systemAuthIdentities.removeAll()
    }

    func shouldSuppress(_ account: AccountSnapshot) -> Bool {
        AccountRemovalResolver.shouldSuppressRefreshAfterRemoval(account)
            && self.systemAuthIdentities.contains(AccountRemovalResolver.identity(for: account))
    }
}

enum AccountRemovalResolver {
    private static let liveSystemAuthSource = "live system auth"

    static func identity(for account: AccountSnapshot) -> String {
        AccountIdentity.key(for: account).storageKey
    }

    static func shouldSuppressRefreshAfterRemoval(_ account: AccountSnapshot) -> Bool {
        account.source == self.liveSystemAuthSource
    }

    static func removableAccountIDs(for accounts: [AccountSnapshot]) -> Set<String> {
        Set(accounts.map(\.accountId))
    }

    static func remove(
        _ account: AccountSnapshot,
        from cache: CachePayload,
        config: PulseConfig
    ) -> (cache: CachePayload, config: PulseConfig) {
        let removedIdentity = identity(for: account)
        let filteredConfigAccounts = config.accounts.filter {
            $0.removalKey != removedIdentity
        }
        let filteredAccounts = cache.accounts.filter { candidate in
            candidate.accountId != account.accountId && identity(for: candidate) != removedIdentity
        }

        return (
            cache: CachePayload(
                meta: CacheMeta(source: cache.meta.source),
                accounts: filteredAccounts
            ),
            config: PulseConfig(
                pollIntervalSeconds: config.pollIntervalSeconds,
                accounts: filteredConfigAccounts
            )
        )
    }
}
