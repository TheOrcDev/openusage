import Foundation
import ServiceManagement

/// TheOrcDev fork: one-time copy of settings and Application Support from the previous OpenUsage
/// install (bundle id `com.robinebers.openusage`) into OrcUsage (`com.orcdev.orcusage`). Runs at
/// launch, before `SettingsMigrator` and the stores, so accordion state, hidden rows, and other
/// preferences are already in the new domain when they load.
enum ForkIdentityMigration {
    static let legacyBundleID = "com.robinebers.openusage"
    static let launchAtLoginFlag = "fork.migrateLaunchAtLogin"
    static let completedFlag = "fork.identityMigration.completed"

    static func migrateIfNeeded() {
        copyLegacyDefaultsIfNeeded()
        copyApplicationSupportIfNeeded()
        adoptLaunchAtLoginIfRequested()
    }

    /// Copy every key from the old bundle's defaults when this domain has no layout yet.
    private static func copyLegacyDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: completedFlag) { return }
        if defaults.object(forKey: "openusage.layout.v2") != nil {
            defaults.set(true, forKey: completedFlag)
            return
        }
        guard let legacy = CFPreferencesCopyMultiple(
            nil,
            legacyBundleID as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String: Any], !legacy.isEmpty else {
            defaults.set(true, forKey: completedFlag)
            return
        }
        for (key, value) in legacy {
            if defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: completedFlag)
        AppLog.info(.config, "migrated settings from the previous OpenUsage install")
    }

    private static func copyApplicationSupportIfNeeded() {
        let fm = FileManager.default
        guard let root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let legacy = root.appendingPathComponent("OpenUsage", isDirectory: true)
        let current = root.appendingPathComponent("OrcUsage", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: legacy.path, isDirectory: &isDir), isDir.boolValue else { return }
        if fm.fileExists(atPath: current.path) { return }
        do {
            try fm.copyItem(at: legacy, to: current)
            AppLog.info(.config, "copied Application Support data from the previous OpenUsage install")
        } catch {
            AppLog.warn(.config, "couldn't copy Application Support data: \(error.localizedDescription)")
        }
    }

    /// The installer sets this flag when OpenUsage was a login item, so OrcUsage can re-register
    /// itself via SMAppService after the old app is gone.
    private static func adoptLaunchAtLoginIfRequested() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: launchAtLoginFlag) else { return }
        do {
            try SMAppService.mainApp.register()
            defaults.set(false, forKey: launchAtLoginFlag)
            AppLog.info(.config, "registered OrcUsage as a login item, matching the previous install")
        } catch {
            AppLog.warn(.config, "couldn't register the login item: \(error.localizedDescription)")
        }
    }
}
