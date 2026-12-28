import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct DisplayNamePayload: Codable {
    let schemaVersion: Int
    let updatedAt: String
    let displayNames: [String: String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case updatedAt
        case displayNames = "nicknames"
    }
}

struct StorageLogEntry: Codable {
    let id: String
    let event: String
    let status: String
    let committedAt: String
    let touchedPaths: [String]
}

final class DurableStoreCoordinator: @unchecked Sendable {
    static let shared = DurableStoreCoordinator()

    private let queue = DispatchQueue(label: "com.comux.storage", qos: .userInitiated)
    private let encoder = JSONEncoder()
    private let legacyDefaultsKey = "comux.nicknames.v1"
    private let renamedLegacyDefaultsKey = "codex" + "mux.nicknames.v1"
    private let olderLegacyDefaultsKey = "codexboard.nicknames.v1"
    private var database: OpaquePointer?

    private let paths: ComuxPaths
    private let defaults: UserDefaults

    init(paths: ComuxPaths = .standard, defaults: UserDefaults = .standard) {
        self.paths = paths
        self.defaults = defaults
    }

    deinit {
        if let database {
            sqlite3_close(database)
        }
    }

    func loadCache(fallback: @autoclosure () -> CachePayload) throws -> CachePayload {
        try self.queue.sync {
            try self.prepareDatabaseIfNeededLocked()

            let source = try self.metaValueLocked(for: "cache.source") ?? fallback().meta.source
            let accounts = try self.fetchAccountSnapshotsLocked()
            return CachePayload(
                meta: CacheMeta(source: source),
                accounts: accounts
            )
        }
    }

    func saveCache(
        _ payload: CachePayload,
        event: String
    ) throws {
        try self.queue.sync {
            try self.prepareDatabaseIfNeededLocked()
            try self.inTransactionLocked(
                event: event,
                touchedPaths: ["meta", "account_snapshots", "usage_windows"]
            ) {
                try self.replaceMetaValueLocked(payload.meta.source, for: "cache.source")
                try self.replaceAccountSnapshotsLocked(payload.accounts)
            }
        }
    }

    func loadConfig(fallback: @autoclosure () -> PulseConfig) throws -> PulseConfig {
        try self.queue.sync {
            try self.prepareDatabaseIfNeededLocked()
            let pollIntervalText = try self.metaValueLocked(for: "config.poll_interval_seconds")
            let pollInterval = pollIntervalText.flatMap(Double.init) ?? fallback().pollIntervalSeconds
            let accounts = try self.fetchAccountConfigsLocked()

            return PulseConfig(
                pollIntervalSeconds: pollInterval,
                accounts: accounts
            )
        }
    }

    // Persist the association before publishing the snapshot. Never rewrite
    // credentials from an in-flight request or recreate an absent config.
    func bindCookieSource(_ config: AccountConfig, to key: String) throws -> Bool {
        if let bound = config.snapshotKey {
            let email = AccountIdentity.normalizedEmail(config.email)
            guard AccountIdentity.trimmedWorkspaceID(config.accountHeader) == nil,
                  bound.hasPrefix("label:") || bound == email,
                  key.hasPrefix(email.isEmpty ? "workspace::" : email + "::") else { return false }
        }
        return try queue.sync {
            try prepareDatabaseIfNeededLocked()
            let statement = try prepareLocked("""
                UPDATE account_configs SET snapshot_key = ?
                WHERE id = ? AND snapshot_key IS ? AND chatgpt_cookie = ? AND email = ?;
                """)
            defer { sqlite3_finalize(statement) }
            bindText(key, to: statement, index: 1)
            bindText(config.id, to: statement, index: 2)
            bindOptionalText(config.snapshotKey, to: statement, index: 3)
            bindText(config.chatGPTCookie, to: statement, index: 4)
            bindText(config.email, to: statement, index: 5)
            try stepDoneLocked(statement)
            return sqlite3_changes(database) == 1
        }
    }

    func removeImport(_ selected: AccountConfig) throws {
        try queue.sync {
            try prepareDatabaseIfNeededLocked()
            try inTransactionLocked(event: "import.remove", touchedPaths: ["account_configs"]) {
                let statement = try prepareLocked("DELETE FROM account_configs WHERE id = ? AND chatgpt_cookie = ?;")
                defer { sqlite3_finalize(statement) }
                bindText(selected.id, to: statement, index: 1)
                bindText(selected.chatGPTCookie, to: statement, index: 2)
                try stepDoneLocked(statement)
                guard sqlite3_changes(database) == 1 else {
                    throw DatabaseError.sqlite(message: "The source changed. Refresh and try again.")
                }
            }
        }
    }

    func saveCacheAndConfig(
        cache: CachePayload,
        config: PulseConfig,
        event: String
    ) throws {
        try self.queue.sync {
            try self.prepareDatabaseIfNeededLocked()
            try self.inTransactionLocked(
                event: event,
                touchedPaths: ["meta", "account_snapshots", "usage_windows", "account_configs"]
            ) {
                try self.replaceMetaValueLocked(cache.meta.source, for: "cache.source")
                try self.replaceMetaValueLocked(String(config.pollIntervalSeconds), for: "config.poll_interval_seconds")
                try self.replaceAccountSnapshotsLocked(cache.accounts)
                try self.replaceAccountConfigsLocked(config.accounts)
            }
        }
    }

    func loadDisplayNames() throws -> [String: String] {
        try self.queue.sync {
            try self.prepareDatabaseIfNeededLocked()
            return try self.fetchDisplayNamesLocked()
        }
    }

    func saveDisplayNames(
        _ displayNames: [String: String],
        event: String
    ) throws {
        try self.queue.sync {
            try self.prepareDatabaseIfNeededLocked()
            try self.inTransactionLocked(event: event, touchedPaths: ["display_names"]) {
                try self.replaceDisplayNamesLocked(displayNames)
            }
        }
    }

    private func prepareDatabaseIfNeededLocked() throws {
        if self.database != nil {
            return
        }

        try self.copyRenamedDatabaseIfNeededLocked()

        try FileManager.default.createDirectory(
            at: paths.root,
            withIntermediateDirectories: true
        )

        var database: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX

        guard sqlite3_open_v2(
            paths.database.path(percentEncoded: false),
            &database,
            flags,
            nil
        ) == SQLITE_OK, let database else {
            let message = database.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Could not open SQLite database."
            sqlite3_close(database)
            throw DatabaseError.openFailed(message)
        }

        self.database = database

        do {
            try self.executeLocked("PRAGMA journal_mode = WAL;")
            try self.executeLocked("PRAGMA synchronous = FULL;")
            try self.executeLocked("PRAGMA foreign_keys = ON;")
            try self.executeLocked("PRAGMA busy_timeout = 5000;")
            try self.createSchemaLocked()
            try self.migrateAccountSnapshotSchemaIfNeededLocked()
            try self.migrateDisplayNameSchemaIfNeededLocked()
            try self.migrateLegacyStorageIfNeededLocked()
        } catch {
            sqlite3_close(database)
            self.database = nil
            throw error
        }
    }

    private func createSchemaLocked() throws {
        try self.executeLocked(
            """
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """
        )
        try self.executeLocked(
            """
            CREATE TABLE IF NOT EXISTS account_snapshots (
                account_id TEXT PRIMARY KEY,
                label TEXT NOT NULL,
                email TEXT NOT NULL,
                workspace_id TEXT,
                workspace_label TEXT NOT NULL,
                plan TEXT NOT NULL,
                source TEXT NOT NULL,
                system_auth_profile_id TEXT,
                is_current_system_account INTEGER,
                last_synced_at TEXT NOT NULL,
                weekly_available INTEGER NOT NULL,
                weekly_label TEXT NOT NULL,
                weekly_used_minutes INTEGER NOT NULL,
                weekly_limit_minutes INTEGER NOT NULL,
                weekly_used_percentage REAL NOT NULL,
                weekly_resets_at TEXT NOT NULL,
                rolling_available INTEGER NOT NULL,
                rolling_label TEXT NOT NULL,
                rolling_used_minutes INTEGER NOT NULL,
                rolling_limit_minutes INTEGER NOT NULL,
                rolling_used_percentage REAL NOT NULL,
                rolling_resets_at TEXT NOT NULL,
                reset_credits_available_count INTEGER,
                reset_credits_next_expires_at TEXT,
                reset_credits_updated_at TEXT
            );
            """
        )
        try self.executeLocked(
            """
            CREATE TABLE IF NOT EXISTS account_configs (
                id TEXT PRIMARY KEY,
                label TEXT NOT NULL,
                email TEXT NOT NULL,
                workspace_label TEXT NOT NULL,
                plan TEXT NOT NULL,
                color TEXT NOT NULL,
                chatgpt_cookie TEXT NOT NULL,
                source TEXT,
                session_endpoint TEXT,
                usage_endpoint TEXT,
                account_header TEXT
            );
            """
        )
        if try !columnExistsLocked(table: "account_configs", column: "snapshot_key") {
            try executeLocked("ALTER TABLE account_configs ADD COLUMN snapshot_key TEXT;")
        }
        try self.executeLocked(
            """
            CREATE TABLE IF NOT EXISTS usage_windows (
                account_id TEXT NOT NULL,
                window_id TEXT NOT NULL,
                scope TEXT NOT NULL,
                duration_seconds INTEGER,
                ordinal INTEGER NOT NULL,
                available INTEGER NOT NULL,
                label TEXT NOT NULL,
                used_minutes INTEGER NOT NULL,
                limit_minutes INTEGER NOT NULL,
                used_percentage REAL NOT NULL,
                resets_at TEXT NOT NULL,
                PRIMARY KEY (account_id, window_id),
                FOREIGN KEY (account_id) REFERENCES account_snapshots(account_id) ON DELETE CASCADE
            );
            """
        )
        try self.executeLocked(
            """
            CREATE TABLE IF NOT EXISTS display_names (
                email TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            """
        )
        try self.executeLocked(
            """
            CREATE TABLE IF NOT EXISTS storage_log (
                id TEXT PRIMARY KEY,
                event TEXT NOT NULL,
                status TEXT NOT NULL,
                committed_at TEXT NOT NULL,
                touched_paths_json TEXT NOT NULL
            );
            """
        )
    }

    private func copyRenamedDatabaseIfNeededLocked() throws {
        let fileManager = FileManager.default
        func exists(_ url: URL) throws -> Bool {
            do {
                _ = try fileManager.attributesOfItem(atPath: url.path)
                return true
            } catch CocoaError.fileReadNoSuchFile {
                return false
            }
        }
        guard try !exists(paths.database), try exists(paths.oldDatabase) else { return }

        try fileManager.createDirectory(at: paths.root, withIntermediateDirectories: true)
        // A running CodexMux can still have committed pages in its WAL.
        let scratch = paths.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: scratch) }
        let snapshot = scratch.appendingPathComponent("store.sqlite")
        try Self.backup(from: paths.oldDatabase, to: snapshot)
        // Publish a complete snapshot without replacing a competing first launch.
        try fileManager.linkItem(at: snapshot, to: paths.database)
    }

    private static func backup(from source: URL, to destination: URL) throws {
        var reader: OpaquePointer?
        var writer: OpaquePointer?
        defer {
            sqlite3_close(writer)
            sqlite3_close(reader)
        }
        guard sqlite3_open_v2(source.path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(destination.path, &writer, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let backup = sqlite3_backup_init(writer, "main", reader, "main") else {
            throw DatabaseError.openFailed("Could not snapshot the previous CodexMux database.")
        }
        let result = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        guard result == SQLITE_DONE, finished == SQLITE_OK,
              sqlite3_exec(writer, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.sqlite(message: "Could not finish migrating CodexMux. Close it and retry.")
        }
    }

    private func migrateLegacyStorageIfNeededLocked() throws {
        guard try self.metaValueLocked(for: "storage.engine") == nil else {
            return
        }

        let cache = try self.loadLegacyCacheLocked()
        let config = try self.loadLegacyConfigLocked()
        let legacyDisplayNames = try self.loadLegacyDisplayNamesLocked()
        let displayNames = self.emailDisplayNames(
            fromRawDisplayNames: legacyDisplayNames,
            accounts: cache.accounts
        )
        let importedAnyData = !cache.accounts.isEmpty || !config.accounts.isEmpty || !displayNames.isEmpty

        try self.inTransactionLocked(
            event: importedAnyData ? "storage.migrate_legacy" : "storage.bootstrap",
            touchedPaths: [
                "meta",
                "account_snapshots",
                "usage_windows",
                "account_configs",
                "display_names",
            ]
        ) {
            try self.replaceMetaValueLocked("sqlite", for: "storage.engine")
            try self.replaceMetaValueLocked(cache.meta.source, for: "cache.source")
            try self.replaceMetaValueLocked(String(config.pollIntervalSeconds), for: "config.poll_interval_seconds")
            try self.replaceAccountSnapshotsLocked(cache.accounts)
            try self.replaceAccountConfigsLocked(config.accounts)
            try self.replaceDisplayNamesLocked(displayNames)
        }
    }

    private func migrateDisplayNameSchemaIfNeededLocked() throws {
        guard try self.metaValueLocked(for: "display_names.migrated_from_legacy.v1") == nil else {
            return
        }

        let legacyDisplayNames = try self.fetchLegacyDisplayNamesLocked()
        let accounts = try self.fetchAccountSnapshotsLocked()
        let displayNames = self.emailDisplayNames(
            fromRawDisplayNames: legacyDisplayNames,
            accounts: accounts
        )

        try self.inTransactionLocked(
            event: "display_names.migrate_legacy",
            touchedPaths: ["meta", "display_names"]
        ) {
            if !displayNames.isEmpty {
                try self.replaceDisplayNamesLocked(displayNames)
            }
            try self.replaceMetaValueLocked("true", for: "display_names.migrated_from_legacy.v1")
        }
    }

    private func migrateAccountSnapshotSchemaIfNeededLocked() throws {
        let optionalColumns = [
            ("system_auth_profile_id", "TEXT"),
            ("reset_credits_available_count", "INTEGER"),
            ("reset_credits_next_expires_at", "TEXT"),
            ("reset_credits_updated_at", "TEXT"),
        ]

        for (column, type) in optionalColumns {
            guard try !self.columnExistsLocked(
                table: "account_snapshots",
                column: column
            ) else {
                continue
            }

            try self.executeLocked(
                """
                ALTER TABLE account_snapshots
                ADD COLUMN \(column) \(type);
                """
            )
        }

        guard try self.metaValueLocked(for: "usage_windows.schema.v1") == nil else {
            return
        }

        try self.executeLocked(
            """
            INSERT OR IGNORE INTO usage_windows (
                account_id,
                window_id,
                scope,
                duration_seconds,
                ordinal,
                available,
                label,
                used_minutes,
                limit_minutes,
                used_percentage,
                resets_at
            )
            SELECT
                account_id,
                'legacy-weekly',
                'longHorizon',
                604800,
                0,
                weekly_available,
                weekly_label,
                weekly_used_minutes,
                weekly_limit_minutes,
                weekly_used_percentage,
                weekly_resets_at
            FROM account_snapshots;
            """
        )
        try self.executeLocked(
            """
            INSERT OR IGNORE INTO usage_windows (
                account_id,
                window_id,
                scope,
                duration_seconds,
                ordinal,
                available,
                label,
                used_minutes,
                limit_minutes,
                used_percentage,
                resets_at
            )
            SELECT
                account_id,
                'legacy-rolling',
                'shortHorizon',
                18000,
                1,
                rolling_available,
                rolling_label,
                rolling_used_minutes,
                rolling_limit_minutes,
                rolling_used_percentage,
                rolling_resets_at
            FROM account_snapshots;
            """
        )
        try self.replaceMetaValueLocked("true", for: "usage_windows.schema.v1")
    }

    private func loadLegacyCacheLocked() throws -> CachePayload {
        try Self.legacyPayload(CachePayload.self, primary: paths.cache, renamed: paths.oldCache)
            ?? CachePayload(meta: CacheMeta(source: "native-swift-cache"), accounts: [])
    }

    private func loadLegacyConfigLocked() throws -> PulseConfig {
        try Self.legacyPayload(PulseConfig.self, primary: paths.config, renamed: paths.oldConfig)
            ?? .default
    }

    private func loadLegacyDisplayNamesLocked() throws -> [String: String] {
        if let payload = try Self.legacyPayload(
            DisplayNamePayload.self,
            primary: paths.legacyDisplayNames,
            renamed: paths.oldLegacyDisplayNames
        ) {
            return payload.displayNames
        }

        let legacyDisplayNames = defaults.dictionary(forKey: self.legacyDefaultsKey) as? [String: String] ?? [:]
        if !legacyDisplayNames.isEmpty {
            return legacyDisplayNames
        }

        let renamedLegacyDisplayNames = defaults.dictionary(forKey: self.renamedLegacyDefaultsKey) as? [String: String] ?? [:]
        if !renamedLegacyDisplayNames.isEmpty {
            return renamedLegacyDisplayNames
        }

        return defaults.dictionary(forKey: self.olderLegacyDefaultsKey) as? [String: String] ?? [:]
    }

    // Only absence permits fallback. An unreadable source must remain retryable.
    private static func legacyPayload<T: Decodable>(_ type: T.Type, primary: URL, renamed: URL) throws -> T? {
        for url in [primary, renamed] {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch CocoaError.fileReadNoSuchFile {
                continue
            }
            return try JSONDecoder().decode(type, from: data)
        }
        return nil
    }

    private func inTransactionLocked(
        event: String,
        touchedPaths: [String],
        body: () throws -> Void
    ) throws {
        try self.executeLocked("BEGIN IMMEDIATE TRANSACTION;")

        do {
            try body()
            try self.insertStorageLogLocked(
                StorageLogEntry(
                    id: UUID().uuidString,
                    event: event,
                    status: "committed",
                    committedAt: ISO8601DateFormatter().string(from: Date()),
                    touchedPaths: touchedPaths
                )
            )
            try self.executeLocked("COMMIT;")
        } catch {
            try? self.executeLocked("ROLLBACK;")
            throw error
        }
    }

    private func executeLocked(_ sql: String) throws {
        guard let database else {
            throw DatabaseError.notOpen
        }

        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }
    }

    private func columnExistsLocked(
        table: String,
        column: String
    ) throws -> Bool {
        let statement = try self.prepareLocked("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(statement) }

        while try self.hasRowLocked(statement) {
            if self.columnText(statement, index: 1) == column {
                return true
            }
        }

        return false
    }

    private func tableExistsLocked(_ table: String) throws -> Bool {
        let statement = try self.prepareLocked(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, table, -1, SQLITE_TRANSIENT)
        return try self.hasRowLocked(statement)
    }

    private func metaValueLocked(for key: String) throws -> String? {
        guard self.database != nil else {
            throw DatabaseError.notOpen
        }

        let statement = try self.prepareLocked("SELECT value FROM meta WHERE key = ?;")
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, key, -1, SQLITE_TRANSIENT)

        if try self.hasRowLocked(statement) {
            return self.columnText(statement, index: 0)
        }

        return nil
    }

    private func replaceMetaValueLocked(_ value: String, for key: String) throws {
        let statement = try self.prepareLocked(
            "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
        )
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, value, -1, SQLITE_TRANSIENT)
        try self.stepDoneLocked(statement)
    }

    private func fetchAccountSnapshotsLocked() throws -> [AccountSnapshot] {
        let usageWindowsByAccount = try self.fetchUsageWindowsLocked()
        let statement = try self.prepareLocked(
            """
            SELECT
                account_id,
                label,
                email,
                workspace_id,
                workspace_label,
                plan,
                source,
                system_auth_profile_id,
                is_current_system_account,
                last_synced_at,
                weekly_available,
                weekly_label,
                weekly_used_minutes,
                weekly_limit_minutes,
                weekly_used_percentage,
                weekly_resets_at,
                rolling_available,
                rolling_label,
                rolling_used_minutes,
                rolling_limit_minutes,
                rolling_used_percentage,
                rolling_resets_at,
                reset_credits_available_count,
                reset_credits_next_expires_at,
                reset_credits_updated_at
            FROM account_snapshots
            ORDER BY label COLLATE NOCASE ASC;
            """
        )
        defer { sqlite3_finalize(statement) }

        var snapshots: [AccountSnapshot] = []

        while try self.hasRowLocked(statement) {
            let accountID = self.columnText(statement, index: 0) ?? ""
            let weekly = UsageWindow(
                available: sqlite3_column_int(statement, 10) != 0,
                label: self.columnText(statement, index: 11) ?? "",
                usedMinutes: Int(sqlite3_column_int(statement, 12)),
                limitMinutes: Int(sqlite3_column_int(statement, 13)),
                usedPercentage: sqlite3_column_double(statement, 14),
                resetsAt: self.columnText(statement, index: 15) ?? ""
            )
            let rolling = UsageWindow(
                available: sqlite3_column_int(statement, 16) != 0,
                label: self.columnText(statement, index: 17) ?? "",
                usedMinutes: Int(sqlite3_column_int(statement, 18)),
                limitMinutes: Int(sqlite3_column_int(statement, 19)),
                usedPercentage: sqlite3_column_double(statement, 20),
                resetsAt: self.columnText(statement, index: 21) ?? ""
            )
            let resetCredits = sqlite3_column_type(statement, 22) == SQLITE_NULL
                ? nil
                : CodexResetCredits(
                    availableCount: Int(sqlite3_column_int(statement, 22)),
                    nextExpiresAt: self.columnText(statement, index: 23),
                    updatedAt: self.columnText(statement, index: 24) ?? ""
                )

            let usageWindows = usageWindowsByAccount[accountID] ?? []

            if usageWindows.isEmpty {
                snapshots.append(
                    AccountSnapshot(
                        accountId: accountID,
                        label: self.columnText(statement, index: 1) ?? "",
                        email: self.columnText(statement, index: 2) ?? "",
                        workspaceId: self.columnText(statement, index: 3),
                        workspaceLabel: self.columnText(statement, index: 4) ?? "",
                        plan: self.columnText(statement, index: 5) ?? "",
                        source: self.columnText(statement, index: 6) ?? "",
                        systemAuthProfileId: self.columnText(statement, index: 7),
                        isCurrentSystemAccount: sqlite3_column_type(statement, 8) == SQLITE_NULL
                            ? nil
                            : sqlite3_column_int(statement, 8) != 0,
                        lastSyncedAt: self.columnText(statement, index: 9) ?? "",
                        weeklyWindow: weekly,
                        rollingWindow: rolling,
                        resetCredits: resetCredits
                    )
                )
            } else {
                snapshots.append(
                    AccountSnapshot(
                        accountId: accountID,
                        label: self.columnText(statement, index: 1) ?? "",
                        email: self.columnText(statement, index: 2) ?? "",
                        workspaceId: self.columnText(statement, index: 3),
                        workspaceLabel: self.columnText(statement, index: 4) ?? "",
                        plan: self.columnText(statement, index: 5) ?? "",
                        source: self.columnText(statement, index: 6) ?? "",
                        systemAuthProfileId: self.columnText(statement, index: 7),
                        isCurrentSystemAccount: sqlite3_column_type(statement, 8) == SQLITE_NULL
                            ? nil
                            : sqlite3_column_int(statement, 8) != 0,
                        lastSyncedAt: self.columnText(statement, index: 9) ?? "",
                        usageWindows: usageWindows,
                        resetCredits: resetCredits
                    )
                )
            }
        }

        return snapshots
    }

    private func replaceAccountSnapshotsLocked(_ snapshots: [AccountSnapshot]) throws {
        try self.executeLocked("DELETE FROM account_snapshots;")

        let statement = try self.prepareLocked(
            """
            INSERT INTO account_snapshots (
                account_id,
                label,
                email,
                workspace_id,
                workspace_label,
                plan,
                source,
                system_auth_profile_id,
                is_current_system_account,
                last_synced_at,
                weekly_available,
                weekly_label,
                weekly_used_minutes,
                weekly_limit_minutes,
                weekly_used_percentage,
                weekly_resets_at,
                rolling_available,
                rolling_label,
                rolling_used_minutes,
                rolling_limit_minutes,
                rolling_used_percentage,
                rolling_resets_at,
                reset_credits_available_count,
                reset_credits_next_expires_at,
                reset_credits_updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        )
        defer { sqlite3_finalize(statement) }

        for snapshot in snapshots {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)

            self.bindText(snapshot.accountId, to: statement, index: 1)
            self.bindText(snapshot.label, to: statement, index: 2)
            self.bindText(snapshot.email, to: statement, index: 3)
            self.bindOptionalText(snapshot.workspaceId, to: statement, index: 4)
            self.bindText(snapshot.workspaceLabel, to: statement, index: 5)
            self.bindText(snapshot.plan, to: statement, index: 6)
            self.bindText(snapshot.source, to: statement, index: 7)
            self.bindOptionalText(snapshot.systemAuthProfileId, to: statement, index: 8)
            self.bindOptionalBool(snapshot.isCurrentSystemAccount, to: statement, index: 9)
            self.bindText(snapshot.lastSyncedAt, to: statement, index: 10)
            sqlite3_bind_int(statement, 11, snapshot.weeklyWindow.available ? 1 : 0)
            self.bindText(snapshot.weeklyWindow.label, to: statement, index: 12)
            sqlite3_bind_int(statement, 13, Int32(snapshot.weeklyWindow.usedMinutes))
            sqlite3_bind_int(statement, 14, Int32(snapshot.weeklyWindow.limitMinutes))
            sqlite3_bind_double(statement, 15, snapshot.weeklyWindow.usedPercentage)
            self.bindText(snapshot.weeklyWindow.resetsAt, to: statement, index: 16)
            sqlite3_bind_int(statement, 17, snapshot.rollingWindow.available ? 1 : 0)
            self.bindText(snapshot.rollingWindow.label, to: statement, index: 18)
            sqlite3_bind_int(statement, 19, Int32(snapshot.rollingWindow.usedMinutes))
            sqlite3_bind_int(statement, 20, Int32(snapshot.rollingWindow.limitMinutes))
            sqlite3_bind_double(statement, 21, snapshot.rollingWindow.usedPercentage)
            self.bindText(snapshot.rollingWindow.resetsAt, to: statement, index: 22)
            if let resetCredits = snapshot.resetCredits {
                sqlite3_bind_int(statement, 23, Int32(resetCredits.availableCount))
                self.bindOptionalText(resetCredits.nextExpiresAt, to: statement, index: 24)
                self.bindText(resetCredits.updatedAt, to: statement, index: 25)
            } else {
                sqlite3_bind_null(statement, 23)
                sqlite3_bind_null(statement, 24)
                sqlite3_bind_null(statement, 25)
            }

            try self.stepDoneLocked(statement)
        }

        try self.replaceUsageWindowsLocked(snapshots)
    }

    private func fetchUsageWindowsLocked() throws -> [String: [UsageWindow]] {
        let statement = try self.prepareLocked(
            """
            SELECT
                account_id,
                window_id,
                scope,
                duration_seconds,
                available,
                label,
                used_minutes,
                limit_minutes,
                used_percentage,
                resets_at
            FROM usage_windows
            ORDER BY account_id ASC, ordinal ASC;
            """
        )
        defer { sqlite3_finalize(statement) }

        var windowsByAccount: [String: [UsageWindow]] = [:]

        while try self.hasRowLocked(statement) {
            let accountID = self.columnText(statement, index: 0) ?? ""
            let rawScope = self.columnText(statement, index: 2) ?? ""
            let durationSeconds = sqlite3_column_type(statement, 3) == SQLITE_NULL
                ? nil
                : Int(sqlite3_column_int64(statement, 3))
            let window = UsageWindow(
                id: self.columnText(statement, index: 1),
                scope: UsageWindowScope(rawValue: rawScope) ?? .unknown,
                durationSeconds: durationSeconds,
                available: sqlite3_column_int(statement, 4) != 0,
                label: self.columnText(statement, index: 5) ?? "",
                usedMinutes: Int(sqlite3_column_int(statement, 6)),
                limitMinutes: Int(sqlite3_column_int(statement, 7)),
                usedPercentage: sqlite3_column_double(statement, 8),
                resetsAt: self.columnText(statement, index: 9) ?? ""
            )
            windowsByAccount[accountID, default: []].append(window)
        }

        return windowsByAccount
    }

    private func replaceUsageWindowsLocked(_ snapshots: [AccountSnapshot]) throws {
        let statement = try self.prepareLocked(
            """
            INSERT INTO usage_windows (
                account_id,
                window_id,
                scope,
                duration_seconds,
                ordinal,
                available,
                label,
                used_minutes,
                limit_minutes,
                used_percentage,
                resets_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        )
        defer { sqlite3_finalize(statement) }

        for snapshot in snapshots {
            for (ordinal, window) in snapshot.usageWindows.enumerated() {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                self.bindText(snapshot.accountId, to: statement, index: 1)
                self.bindText(window.id, to: statement, index: 2)
                self.bindText(window.scope.rawValue, to: statement, index: 3)
                if let durationSeconds = window.durationSeconds {
                    sqlite3_bind_int64(statement, 4, Int64(durationSeconds))
                } else {
                    sqlite3_bind_null(statement, 4)
                }
                sqlite3_bind_int(statement, 5, Int32(ordinal))
                sqlite3_bind_int(statement, 6, window.available ? 1 : 0)
                self.bindText(window.label, to: statement, index: 7)
                sqlite3_bind_int(statement, 8, Int32(window.usedMinutes))
                sqlite3_bind_int(statement, 9, Int32(window.limitMinutes))
                sqlite3_bind_double(statement, 10, window.usedPercentage)
                self.bindText(window.resetsAt, to: statement, index: 11)
                try self.stepDoneLocked(statement)
            }
        }
    }

    private func fetchAccountConfigsLocked() throws -> [AccountConfig] {
        let statement = try self.prepareLocked(
            """
            SELECT
                id,
                label,
                email,
                workspace_label,
                plan,
                color,
                chatgpt_cookie,
                source,
                session_endpoint,
                usage_endpoint,
                account_header, snapshot_key
            FROM account_configs
            ORDER BY label COLLATE NOCASE ASC;
            """
        )
        defer { sqlite3_finalize(statement) }

        var configs: [AccountConfig] = []

        while try self.hasRowLocked(statement) {
            configs.append(
                AccountConfig(
                    id: self.columnText(statement, index: 0) ?? "",
                    label: self.columnText(statement, index: 1) ?? "",
                    email: self.columnText(statement, index: 2) ?? "",
                    workspaceLabel: self.columnText(statement, index: 3) ?? "",
                    plan: self.columnText(statement, index: 4) ?? "",
                    color: self.columnText(statement, index: 5) ?? "",
                    chatGPTCookie: self.columnText(statement, index: 6) ?? "",
                    source: self.columnText(statement, index: 7),
                    sessionEndpoint: self.columnText(statement, index: 8),
                    usageEndpoint: self.columnText(statement, index: 9),
                    accountHeader: self.columnText(statement, index: 10),
                    snapshotKey: self.columnText(statement, index: 11)
                )
            )
        }

        return configs
    }

    private func replaceAccountConfigsLocked(_ configs: [AccountConfig]) throws {
        try self.executeLocked("DELETE FROM account_configs;")

        let statement = try self.prepareLocked(
            """
            INSERT INTO account_configs (
                id,
                label,
                email,
                workspace_label,
                plan,
                color,
                chatgpt_cookie,
                source,
                session_endpoint,
                usage_endpoint,
                account_header, snapshot_key
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        )
        defer { sqlite3_finalize(statement) }

        for config in configs {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)

            self.bindText(config.id, to: statement, index: 1)
            self.bindText(config.label, to: statement, index: 2)
            self.bindText(config.email, to: statement, index: 3)
            self.bindText(config.workspaceLabel, to: statement, index: 4)
            self.bindText(config.plan, to: statement, index: 5)
            self.bindText(config.color, to: statement, index: 6)
            self.bindText(config.chatGPTCookie, to: statement, index: 7)
            self.bindOptionalText(config.source, to: statement, index: 8)
            self.bindOptionalText(config.sessionEndpoint, to: statement, index: 9)
            self.bindOptionalText(config.usageEndpoint, to: statement, index: 10)
            self.bindOptionalText(config.accountHeader, to: statement, index: 11)
            self.bindOptionalText(config.snapshotKey, to: statement, index: 12)

            try self.stepDoneLocked(statement)
        }
    }

    private func fetchDisplayNamesLocked() throws -> [String: String] {
        let statement = try self.prepareLocked(
            "SELECT email, display_name FROM display_names ORDER BY email COLLATE NOCASE ASC;"
        )
        defer { sqlite3_finalize(statement) }

        var displayNames: [String: String] = [:]

        while try self.hasRowLocked(statement) {
            if let email = self.columnText(statement, index: 0),
               let displayName = self.columnText(statement, index: 1) {
                displayNames[email] = displayName
            }
        }

        return displayNames
    }

    private func replaceDisplayNamesLocked(_ displayNames: [String: String]) throws {
        try self.executeLocked("DELETE FROM display_names;")

        let statement = try self.prepareLocked(
            "INSERT INTO display_names (email, display_name, updated_at) VALUES (?, ?, ?);"
        )
        defer { sqlite3_finalize(statement) }

        let timestamp = ISO8601DateFormatter().string(from: Date())

        for (email, displayName) in displayNames {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)

            self.bindText(email, to: statement, index: 1)
            self.bindText(displayName, to: statement, index: 2)
            self.bindText(timestamp, to: statement, index: 3)
            try self.stepDoneLocked(statement)
        }
    }

    private func fetchLegacyDisplayNamesLocked() throws -> [String: String] {
        guard try self.tableExistsLocked("nicknames") else {
            return [:]
        }

        let statement = try self.prepareLocked(
            "SELECT storage_key, nickname FROM nicknames ORDER BY storage_key COLLATE NOCASE ASC;"
        )
        defer { sqlite3_finalize(statement) }

        var displayNames: [String: String] = [:]

        while try self.hasRowLocked(statement) {
            if let key = self.columnText(statement, index: 0),
               let displayName = self.columnText(statement, index: 1) {
                displayNames[key] = displayName
            }
        }

        return displayNames
    }

    private func emailDisplayNames(
        fromRawDisplayNames rawDisplayNames: [String: String],
        accounts: [AccountSnapshot]
    ) -> [String: String] {
        guard !rawDisplayNames.isEmpty else {
            return [:]
        }

        var displayNames: [String: String] = [:]

        for account in accounts {
            let email = AccountIdentity.normalizedEmail(account.email)
            guard !email.isEmpty, displayNames[email] == nil else {
                continue
            }

            for key in AccountIdentity.legacyDisplayNameKeys(for: account) {
                let displayName = rawDisplayNames[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !displayName.isEmpty {
                    displayNames[email] = displayName
                    break
                }
            }
        }

        for (rawKey, rawDisplayName) in rawDisplayNames {
            let displayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !displayName.isEmpty,
                  let email = AccountIdentity.emailFromLegacyDisplayNameKey(rawKey),
                  displayNames[email] == nil else {
                continue
            }

            displayNames[email] = displayName
        }

        return displayNames
    }
    private func insertStorageLogLocked(_ entry: StorageLogEntry) throws {
        let statement = try self.prepareLocked(
            "INSERT INTO storage_log (id, event, status, committed_at, touched_paths_json) VALUES (?, ?, ?, ?, ?);"
        )
        defer { sqlite3_finalize(statement) }

        let touchedPathsData = try self.encoder.encode(entry.touchedPaths)
        let touchedPathsJSON = String(decoding: touchedPathsData, as: UTF8.self)

        self.bindText(entry.id, to: statement, index: 1)
        self.bindText(entry.event, to: statement, index: 2)
        self.bindText(entry.status, to: statement, index: 3)
        self.bindText(entry.committedAt, to: statement, index: 4)
        self.bindText(touchedPathsJSON, to: statement, index: 5)
        try self.stepDoneLocked(statement)
    }

    private func prepareLocked(_ sql: String) throws -> OpaquePointer? {
        guard let database else {
            throw DatabaseError.notOpen
        }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }

        return statement
    }

    private func hasRowLocked(_ statement: OpaquePointer?) throws -> Bool {
        guard let database else { throw DatabaseError.notOpen }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }
    }

    private func stepDoneLocked(_ statement: OpaquePointer?) throws {
        guard let database else {
            throw DatabaseError.notOpen
        }

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }
    }

    private func bindText(_ value: String, to statement: OpaquePointer?, index: Int32) {
        sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
    }

    private func bindOptionalText(_ value: String?, to statement: OpaquePointer?, index: Int32) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }

        self.bindText(value, to: statement, index: index)
    }

    private func bindOptionalBool(_ value: Bool?, to statement: OpaquePointer?, index: Int32) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }

        sqlite3_bind_int(statement, index, value ? 1 : 0)
    }

    private func columnText(_ statement: OpaquePointer?, index: Int32) -> String? {
        guard let value = sqlite3_column_text(statement, index) else {
            return nil
        }

        return String(cString: value)
    }
}

private enum DatabaseError: Error {
    case notOpen
    case openFailed(String)
    case sqlite(message: String)
}
