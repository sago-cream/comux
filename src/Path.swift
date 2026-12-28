import AppKit
import Foundation

struct ComuxPaths: Sendable {
    static let standard = ComuxPaths()
    let root: URL
    let oldRoot: URL

    init(home: URL = URL(fileURLWithPath: NSHomeDirectory())) {
        root = home.appendingPathComponent(".comux", isDirectory: true)
        oldRoot = home.appendingPathComponent(".codex" + "mux", isDirectory: true)
    }

    var database: URL { root.appendingPathComponent("store.sqlite", isDirectory: false) }
    var cache: URL { root.appendingPathComponent("cache.json", isDirectory: false) }
    var config: URL { root.appendingPathComponent("accounts.json", isDirectory: false) }
    var legacyDisplayNames: URL { root.appendingPathComponent("nicknames.json", isDirectory: false) }
    var oldDatabase: URL { oldRoot.appendingPathComponent("store.sqlite", isDirectory: false) }
    var oldCache: URL { oldRoot.appendingPathComponent("cache.json", isDirectory: false) }
    var oldConfig: URL { oldRoot.appendingPathComponent("accounts.json", isDirectory: false) }
    var oldLegacyDisplayNames: URL { oldRoot.appendingPathComponent("nicknames.json", isDirectory: false) }
    static let codexHome = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "\(NSHomeDirectory())/.codex")
    static let codexAuth = codexHome.appendingPathComponent("auth.json", isDirectory: false)
}
