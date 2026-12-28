import AppKit
import SwiftUI

@MainActor
final class ComuxLifecycleDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("Comux menu bar app")
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationWillTerminate(_ notification: Notification) {
        ProcessInfo.processInfo.enableAutomaticTermination("Comux menu bar app")
    }
}

// Cache and configuration writes replace a whole snapshot. Hold this lease
// across reads and asynchronous refreshes, including launches from SwiftPM.
final class StoreLease {
    private let descriptor: Int32

    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = root.appendingPathComponent(".writer.lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

@main
struct ComuxApp: App {
    @NSApplicationDelegateAdaptor(ComuxLifecycleDelegate.self) private var lifecycleDelegate
    @AppStorage(MenuBarPeriod.storageKey) private var menuBarPeriod = MenuBarPeriod.fiveHours
    @StateObject private var coordinator: PulseCoordinator
    @StateObject private var autoUpdateStore: AutoUpdateStore

    private static let lease: StoreLease = {
        do {
            return try StoreLease(root: ComuxPaths.standard.root)
        } catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK {
            exit(EXIT_SUCCESS)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Comux couldn’t lock its account storage."
            alert.runModal()
            exit(EXIT_FAILURE)
        }
    }()

    init() {
        _ = Self.lease
        let coordinator = PulseCoordinator()
        let autoUpdateStore = AutoUpdateStore()
        _coordinator = StateObject(wrappedValue: coordinator)
        _autoUpdateStore = StateObject(wrappedValue: autoUpdateStore)
        coordinator.start()
        autoUpdateStore.startAutomaticChecks()
    }

    var body: some Scene {
        MenuBarExtra {
            PulseMenuView(
                coordinator: self.coordinator,
                autoUpdateStore: self.autoUpdateStore
            )
        } label: {
            HStack(spacing: 4) {
                Image(nsImage: Self.codexMenuBarIcon)

                if let usageText = menuBarUsageText(from: self.coordinator.cache.accounts, period: menuBarPeriod) {
                    Text(usageText)
                        .font(.caption.weight(.semibold))
                }
            }
        }
        .menuBarExtraStyle(.window)
    }

    private static var codexMenuBarIcon: NSImage {
        let image = AppResources.image(named: "icon", withExtension: "png", subdirectory: "assets")
            ?? AppResources.image(named: "comux", withExtension: "icns")
            ?? NSApplication.shared.applicationIconImage

        guard let image else {
            return NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: "Comux") ?? NSImage()
        }

        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        image.accessibilityDescription = "Comux"
        return image
    }
}
