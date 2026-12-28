import Foundation
import SQLite3
import XCTest
@testable import Comux

final class StorageRecoveryTests: XCTestCase {
    private func isolated(_ body: (ComuxPaths, UserDefaults) throws -> Void) throws {
        let id = UUID().uuidString
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let paths = ComuxPaths(home: home)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: home)
        }
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try body(paths, defaults)
    }

    func testMalformedSecondAccountDoesNotSealIncompleteMigration() throws {
        try isolated { paths, defaults in
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            let config = PulseConfig(pollIntervalSeconds: 120, accounts: ["a", "b"].map { id in
                AccountConfig(id: id, label: id, email: id + "@example.test", workspaceLabel: id,
                              plan: "team", color: "blue", chatGPTCookie: "fixture", source: nil,
                              sessionEndpoint: nil, usageEndpoint: nil, accountHeader: id)
            })
            let valid = try JSONEncoder().encode(config)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
            var rows = try XCTUnwrap(json["accounts"] as? [[String: Any]])
            rows[1].removeValue(forKey: "color")
            json["accounts"] = rows
            let malformed = try JSONSerialization.data(withJSONObject: json)
            try malformed.write(to: paths.config)
            let names = DisplayNamePayload(schemaVersion: 1, updatedAt: "", displayNames: ["a@example.test": "One"])
            try JSONEncoder().encode(names).write(to: paths.legacyDisplayNames)
            XCTAssertThrowsError(try store.loadConfig(fallback: .default))
            XCTAssertEqual(try Data(contentsOf: paths.config), malformed)
            try valid.write(to: paths.config)
            XCTAssertEqual(try store.loadConfig(fallback: .default).accounts.map(\.id), ["a", "b"])
            XCTAssertEqual(try store.loadDisplayNames()["a@example.test"], "One")
            try malformed.write(to: paths.config)
            let reopened = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertEqual(try reopened.loadConfig(fallback: .default).accounts.count, 2)
        }
    }

    func testReadFailureCannotMasqueradeAsAnEmptyConfiguration() throws {
        try isolated { paths, defaults in
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertTrue(try store.loadConfig(fallback: .default).accounts.isEmpty)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(paths.database.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            // A view that prepares successfully but fails while stepping the first row.
            let sql = """
                ALTER TABLE account_configs RENAME TO original_configs;
                CREATE VIEW account_configs AS SELECT abs(-9223372036854775808) AS id,
                    '' AS label, '' AS email, '' AS workspace_label, '' AS plan, '' AS color,
                    '' AS chatgpt_cookie, '' AS source, '' AS session_endpoint,
                    '' AS usage_endpoint, '' AS account_header, NULL AS snapshot_key;
                """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
            XCTAssertThrowsError(try store.loadConfig(fallback: .default))
            XCTAssertEqual(sqlite3_exec(db, "DROP VIEW account_configs", nil, nil, nil), SQLITE_OK)
            XCTAssertThrowsError(try store.loadConfig(fallback: .default))
        }
    }

    func testMigrationMarkerReadErrorDoesNotStartBootstrap() throws {
        try isolated { paths, defaults in
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            _ = try store.loadConfig(fallback: .default)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(paths.database.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
                ALTER TABLE meta RENAME TO original_meta;
                CREATE VIEW meta AS SELECT key,
                    CASE WHEN key = 'storage.engine' THEN abs(-9223372036854775808) ELSE value END AS value
                    FROM original_meta;
                """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
            let reopened = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertThrowsError(try reopened.loadConfig(fallback: .default)) { error in
                XCTAssertTrue(String(describing: error).contains("integer overflow"))
            }
        }
    }

    @MainActor
    func testUnreadableConfigBlocksRemovalButAllowsLogout() async throws {
        let id = UUID().uuidString
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let paths = ComuxPaths(home: home)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: home)
        }
        let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
        let account = AccountSnapshot(
            accountId: "a@example.test::org-a", label: "A", email: "a@example.test",
            workspaceId: "org-a", workspaceLabel: "A", plan: "Team", source: "live system auth",
            systemAuthProfileId: "a", isCurrentSystemAccount: true, lastSyncedAt: "", usageWindows: []
        )
        try store.saveCache(CachePayload(meta: CacheMeta(source: "test"), accounts: [account]), event: "fixture")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "DROP TABLE account_configs", nil, nil, nil), SQLITE_OK)
        let coordinator = PulseCoordinator(durableStore: store, authURL: home.appendingPathComponent("absent"))
        await coordinator.syncNow()
        XCTAssertEqual(coordinator.cache.accounts.first?.isCurrentSystemAccount, false)
        XCTAssertThrowsError(try coordinator.removeAccount(account))
        XCTAssertEqual(coordinator.cache.accounts.count, 1)
    }

    func testRenamedDatabaseIncludesUncheckpointedCommit() throws {
        try isolated { paths, defaults in
            try FileManager.default.createDirectory(at: paths.oldRoot, withIntermediateDirectories: true)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(paths.oldDatabase.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
                PRAGMA journal_mode=WAL;
                PRAGMA wal_autocheckpoint=0;
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                INSERT INTO meta VALUES ('storage.engine', 'sqlite'), ('config.poll_interval_seconds', '60');
                PRAGMA wal_checkpoint(TRUNCATE);
                UPDATE meta SET value='123' WHERE key='config.poll_interval_seconds';
                """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
            XCTAssertTrue(FileManager.default.fileExists(atPath: paths.oldDatabase.path + "-wal"))
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertEqual(try store.loadConfig(fallback: .default).pollIntervalSeconds, 123)
            XCTAssertEqual(sqlite3_exec(db, "UPDATE meta SET value='321' WHERE key='config.poll_interval_seconds'", nil, nil, nil), SQLITE_OK)
            let reopened = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertEqual(try reopened.loadConfig(fallback: .default).pollIntervalSeconds, 123)
        }
    }

    func testUnreadableSnapshotDoesNotPublishEmptyDatabase() throws {
        try isolated { paths, defaults in
            try FileManager.default.createDirectory(at: paths.oldRoot, withIntermediateDirectories: true)
            try Data("invalid".utf8).write(to: paths.oldDatabase)
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertThrowsError(try store.loadConfig(fallback: .default))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.database.path))
            try FileManager.default.removeItem(at: paths.oldDatabase)
            XCTAssertTrue(try store.loadConfig(fallback: .default).accounts.isEmpty)
        }
    }
}

extension StorageRecoveryTests {
    func testLearnedWorkspaceRemovalSurvivesRestartWithoutChangingRequestHeader() throws {
        try isolated { paths, defaults in
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            let config = AccountConfig(id: "local", label: "Team", email: "a@example.test",
                workspaceLabel: "Team", plan: "team", color: "blue", chatGPTCookie: "fixture",
                source: nil, sessionEndpoint: nil, usageEndpoint: nil, accountHeader: nil)
            let account = AccountSnapshot(accountId: "a@example.test::org-a", label: "A", email: config.email,
                workspaceId: "org-a", workspaceLabel: "Renamed", plan: "team", source: "native cookie sync",
                systemAuthProfileId: nil, isCurrentSystemAccount: false, lastSyncedAt: "", usageWindows: [])
            let cache = CachePayload(meta: CacheMeta(source: "fixture"), accounts: [account])
            try store.saveCacheAndConfig(cache: cache, config: PulseConfig(pollIntervalSeconds: 300,
                accounts: [config]), event: "fixture")
            XCTAssertTrue(try store.bindCookieSource(config, to: config.removalKey))
            let provisional = try XCTUnwrap(store.loadConfig(fallback: .default).accounts.first)
            XCTAssertTrue(try store.bindCookieSource(provisional, to: account.accountId))
            let reopened = DurableStoreCoordinator(paths: paths, defaults: defaults)
            let saved = try reopened.loadConfig(fallback: .default)
            XCTAssertNil(try XCTUnwrap(saved.accounts.first).accountHeader)
            XCTAssertEqual(saved.accounts.first?.snapshotKey, account.accountId)
            XCTAssertFalse(try reopened.bindCookieSource(XCTUnwrap(saved.accounts.first), to: "a@example.test::org-b"))
            let removal = AccountRemovalResolver.remove(account, from: cache, config: saved)
            try reopened.saveCacheAndConfig(cache: removal.cache, config: removal.config, event: "test.remove")
            XCTAssertFalse(try store.bindCookieSource(config, to: account.accountId))
            let restarted = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertTrue(try restarted.loadConfig(fallback: .default).accounts.isEmpty)
        }
    }

    func testLabelOnlyImportCanLearnWorkspaceWithoutEmail() throws {
        try isolated { paths, defaults in
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            var config = AccountConfig(id: "local", label: "Team", email: "",
                workspaceLabel: "Team", plan: "team", color: "blue", chatGPTCookie: "fixture",
                source: nil, sessionEndpoint: nil, usageEndpoint: nil, accountHeader: nil)
            config.snapshotKey = AccountIdentity.key(for: config).storageKey
            try store.saveCacheAndConfig(cache: CachePayload(meta: CacheMeta(source: "fixture"), accounts: []),
                config: PulseConfig(pollIntervalSeconds: 300, accounts: [config]), event: "fixture")
            XCTAssertTrue(try store.bindCookieSource(config, to: "workspace::org-a"))
        }
    }

    func testUsageRejectsContradictoryIdentityBeforePublishing() {
        func check(_ data: [String: Any]) throws {
            try UsageIdentity.validate(data, email: "a@example.test", workspace: "org-a")
        }
        XCTAssertThrowsError(try check(["email": "peer@example.test"]))
        XCTAssertThrowsError(try check(["account_id": "org-b"]))
        XCTAssertNoThrow(try check(["account_id": "ORG-A", "email": " A@example.test "]))
        XCTAssertNoThrow(try check(["plan_type": "team"]))
    }
}

extension StorageRecoveryTests {
    @MainActor
    func testRemovingUnboundSourcePreservesSiblingAndRejectsStaleSelection() async throws {
        try isolated { paths, defaults in
            let store = DurableStoreCoordinator(paths: paths, defaults: defaults)
            func source(_ id: String, cookie: String) -> AccountConfig {
                AccountConfig(id: id, label: "Team", email: "a@example.test", workspaceLabel: "Team",
                    plan: "team", color: "blue", chatGPTCookie: cookie, source: nil,
                    sessionEndpoint: nil, usageEndpoint: nil, accountHeader: nil)
            }
            let first = source("one", cookie: "fixture-secret")
            let sibling = source("two", cookie: "fixture-two")
            let config = PulseConfig(pollIntervalSeconds: 300, accounts: [first, sibling])
            try store.saveCacheAndConfig(cache: CachePayload(meta: CacheMeta(source: "test"), accounts: []),
                                         config: config, event: "fixture")
            XCTAssertFalse(ImportedSource(first).title.contains(first.chatGPTCookie))
            XCTAssertThrowsError(try store.removeImport(source("one", cookie: "stale")))
            let coordinator = PulseCoordinator(durableStore: store, authURL: paths.root.appendingPathComponent("absent"))
            let selection = ImportedSource(first)
            let replacement = source("one", cookie: "replacement")
            try store.saveCacheAndConfig(cache: CachePayload(meta: CacheMeta(source: "test"), accounts: []),
                config: PulseConfig(pollIntervalSeconds: 300, accounts: [replacement, sibling]), event: "replace")
            coordinator.stopImport(selection)
            XCTAssertNotNil(coordinator.storageError)
            XCTAssertTrue(try store.loadConfig(fallback: .default).accounts.contains(replacement))
            coordinator.stopImport(ImportedSource(replacement))
            XCTAssertNil(coordinator.storageError)
            let restarted = DurableStoreCoordinator(paths: paths, defaults: defaults)
            XCTAssertEqual(try restarted.loadConfig(fallback: .default).accounts, [sibling])
        }
    }
}
