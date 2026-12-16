import Foundation
import RelayCore

/// The one store the app and its Shortcuts actions share. App Intents run in the app's
/// own process, so they open the same file.
enum AppStore {
    static let shared: MessageStore = {
        let fm = FileManager.default
        var dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Readable after first unlock, so a Shortcut automation can write while the phone is locked.
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                              ofItemAtPath: dir.path)
        // Keep messages out of iCloud and device backups: they stay on this phone.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        let path = dir.appendingPathComponent("relay.sqlite").path
        do {
            return try MessageStore(path: path)
        } catch {
            fatalError("Could not open the message database: \(error)")
        }
    }()
}

extension Notification.Name {
    /// Posted after a Shortcut writes to the store, so open screens refresh.
    static let relayStoreChanged = Notification.Name("relayStoreChanged")
}
