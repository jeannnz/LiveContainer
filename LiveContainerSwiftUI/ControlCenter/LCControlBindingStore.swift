//
//  LCControlBindingStore.swift
//  LiveContainerSwiftUI
//
//  Persists Control Center server settings, managed container bindings, and pending offline lease releases
//  in the shared AppGroup folder so both LiveContainerSwiftUI and LCBootstrap can enforce Fail-Closed gates.
//

import Foundation
import Combine
import CryptoKit
import Security
import UIKit

final class LCControlBindingStore: ObservableObject {
    static let shared = LCControlBindingStore()

    static let serverURLKey = "LCControlServerURL"
    static let deviceTokenKey = "LCControlDeviceToken"
    static let enabledKey = "LCControlEnabled"
    static let hotSlotLimitKey = "LCControlHotSlotLimit"
    static let managedIndexKey = "LCManagedContainerIndex"
    static let hasManagedBindingsFlagKey = "LCHasManagedControlBindings"
    private static let slotLastUsedKey = "LCControlSlotLastUsedAt"
    static let defaultHotSlotLimit = 5
    static let hotSlotLimitOptions = [1, 3, 5, 10, 20]
    private static let localDeviceIDKey = "LCControlLocalDeviceID"
    private static let deviceIDKeychainService = "com.wostime.lccontrol.identity"
    private static let deviceIDKeychainAccount = "local_device_id"
    private static let seededURLKey = "LCControlSeededURL"
    private static let seededTokenHashKey = "LCControlSeededTokenHash"
    private static let fallbackServerURL = "ws://122.51.71.142:8999"
    private static let legacyDebugServerURLs: Set<String> = [
        "ws://122.51.71.142",
        "http://122.51.71.142",
        "ws://122.51.71.142:80",
        "http://122.51.71.142:80",
    ]

    @Published private(set) var bindingsByContainer: [String: LCControlBindingRecord] = [:]
    @Published private(set) var pendingReleases: [LCControlPendingReleaseItem] = []
    @Published private(set) var isBindingsStoreCorrupted: Bool = false

    private let ioLock = NSLock()

    private var bindingsFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("control_bindings.json")
    }

    private var pendingReleasesFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("control_pending_releases.json")
    }

    private var deviceIDFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("control_device_id.txt")
    }

    /// Stable per-device identifier persisted in AppGroup + ThisDeviceOnly Keychain
    /// so all devices can share one cluster token without colliding or losing identity across reinstalls.
    private(set) lazy var localDeviceID: String = resolveOrCreateLocalDeviceID()

    var hardwareModelIdentifier: String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(validatingUTF8: $0) ?? UIDevice.current.model
            }
        }
    }

    var friendlyModelName: String {
        Self.appleModelMap[hardwareModelIdentifier] ?? hardwareModelIdentifier
    }

    var osVersionDisplay: String {
        let prefix = hardwareModelIdentifier.hasPrefix("iPad") ? "iPadOS" : "iOS"
        return "\(prefix) \(UIDevice.current.systemVersion)"
    }

    var defaultDeviceDisplayName: String {
        let suffix = String(localDeviceID.suffix(4))
        return "\(friendlyModelName) · \(suffix)"
    }

    private static let appleModelMap: [String: String] = [
        "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8", "iPhone10,2": "iPhone 8 Plus", "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max", "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,6": "iPhone SE (3rd)",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus", "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max", "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone 17 Air",
        "iPad13,1": "iPad Air (4th)", "iPad13,2": "iPad Air (4th)", "iPad13,4": "iPad Pro 11\" (3rd)", "iPad13,5": "iPad Pro 11\" (3rd)",
        "iPad13,6": "iPad Pro 11\" (3rd)", "iPad13,7": "iPad Pro 11\" (3rd)", "iPad13,8": "iPad Pro 12.9\" (5th)", "iPad13,9": "iPad Pro 12.9\" (5th)",
        "iPad13,16": "iPad Air (5th)", "iPad13,17": "iPad Air (5th)", "iPad13,18": "iPad (10th)", "iPad13,19": "iPad (10th)",
        "iPad14,1": "iPad mini (6th)", "iPad14,2": "iPad mini (6th)", "iPad14,3": "iPad Pro 11\" (4th)", "iPad14,4": "iPad Pro 11\" (4th)",
        "iPad14,5": "iPad Pro 12.9\" (6th)", "iPad14,6": "iPad Pro 12.9\" (6th)", "iPad14,8": "iPad Air 11\" (M2)", "iPad14,9": "iPad Air 11\" (M2)",
        "iPad14,10": "iPad Air 13\" (M2)", "iPad14,11": "iPad Air 13\" (M2)", "iPad16,1": "iPad mini (A17 Pro)", "iPad16,2": "iPad mini (A17 Pro)",
        "iPad16,3": "iPad Pro 11\" (M4)", "iPad16,4": "iPad Pro 11\" (M4)", "iPad16,5": "iPad Pro 13\" (M4)", "iPad16,6": "iPad Pro 13\" (M4)",
    ]

    private var defaults: UserDefaults {
        LCUtils.appGroupUserDefault
    }

    var serverURLString: String {
        get { defaults.string(forKey: Self.serverURLKey) ?? "" }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.serverURLKey)
            objectWillChange.send()
        }
    }

    var deviceToken: String {
        get { defaults.string(forKey: Self.deviceTokenKey) ?? "" }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.deviceTokenKey)
            objectWillChange.send()
        }
    }

    var isEnabled: Bool {
        get {
            if defaults.object(forKey: Self.enabledKey) == nil {
                return !serverURLString.isEmpty && !deviceToken.isEmpty
            }
            return defaults.bool(forKey: Self.enabledKey)
        }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
            objectWillChange.send()
        }
    }

    /// Maximum number of managed isolated hot slots retained on this device before LRU identity-scrubbing reuse.
    var hotSlotLimit: Int {
        get {
            let val = defaults.integer(forKey: Self.hotSlotLimitKey)
            return val > 0 ? val : Self.defaultHotSlotLimit
        }
        set {
            let clamped = max(1, min(120, newValue))
            defaults.set(clamped, forKey: Self.hotSlotLimitKey)
            objectWillChange.send()
        }
    }

    func touchSlotUsed(_ containerUUID: String) {
        guard !containerUUID.isEmpty else { return }
        ioLock.lock()
        var map = (defaults.dictionary(forKey: Self.slotLastUsedKey) as? [String: Double]) ?? [:]
        map[containerUUID] = Date().timeIntervalSince1970
        defaults.set(map, forKey: Self.slotLastUsedKey)
        ioLock.unlock()
    }

    func slotLastUsedTimestamp(for containerUUID: String) -> TimeInterval {
        ioLock.lock()
        defer { ioLock.unlock() }
        let map = (defaults.dictionary(forKey: Self.slotLastUsedKey) as? [String: Double]) ?? [:]
        return map[containerUUID] ?? 0
    }

    var isConfigured: Bool {
        isEnabled && normalizedHTTPBaseURL != nil && !deviceToken.isEmpty
    }

    var normalizedHTTPBaseURL: URL? {
        var raw = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("wss://") {
            raw = "https://" + raw.dropFirst("wss://".count)
        } else if raw.hasPrefix("ws://") {
            raw = "http://" + raw.dropFirst("ws://".count)
        } else if !raw.contains("://") {
            raw = "https://" + raw
        }
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        return URL(string: raw)
    }

    var currentServerEndpointKey: String {
        normalizedHTTPBaseURL?.absoluteString.lowercased() ?? ""
    }

    var normalizedWebSocketURL: URL? {
        guard let httpBase = normalizedHTTPBaseURL,
              var comps = URLComponents(url: httpBase, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.scheme = (comps.scheme == "http") ? "ws" : "wss"
        comps.path = comps.path + "/api/device/v1/ws"
        return comps.url
    }

    private init() {
        loadFromDisk()
        seedBundledDefaultsIfNeeded()
        _ = localDeviceID
    }

    private func resolveOrCreateLocalDeviceID() -> String {
        let valid: (String?) -> String? = { raw in
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  s.count >= 3, s.count <= 64 else { return nil }
            return s
        }
        if let fromKeychain = valid(readDeviceIDFromKeychain()) {
            persistDeviceIDLocally(fromKeychain, writeKeychain: false)
            return fromKeychain
        }
        if let fromDefaults = valid(defaults.string(forKey: Self.localDeviceIDKey)) {
            persistDeviceIDLocally(fromDefaults, writeKeychain: true)
            return fromDefaults
        }
        if let fromFile = valid(try? String(contentsOf: deviceIDFileURL, encoding: .utf8)) {
            persistDeviceIDLocally(fromFile, writeKeychain: true)
            return fromFile
        }
        let prefix = hardwareModelIdentifier.hasPrefix("iPad") ? "ipad" : "iphone"
        let shortHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let created = "\(prefix)-\(shortHex)"
        persistDeviceIDLocally(created, writeKeychain: true)
        return created
    }

    private func persistDeviceIDLocally(_ id: String, writeKeychain: Bool) {
        defaults.set(id, forKey: Self.localDeviceIDKey)
        let dir = deviceIDFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? id.write(to: deviceIDFileURL, atomically: true, encoding: .utf8)
        if writeKeychain {
            saveDeviceIDToKeychain(id)
        }
    }

    private func readDeviceIDFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.deviceIDKeychainService,
            kSecAttrAccount as String: Self.deviceIDKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    private func saveDeviceIDToKeychain(_ id: String) {
        guard let data = id.data(using: .utf8) else { return }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.deviceIDKeychainService,
            kSecAttrAccount as String: Self.deviceIDKeychainAccount,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func resolvedInfoString(forKey key: String) -> String {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("$(") {
            return ""
        }
        return trimmed
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Pre-fills production Control Center endpoint & build-injected default token on first install,
    /// and migrates legacy port-80 debug config automatically while preserving user-customized values.
    private func seedBundledDefaultsIfNeeded() {
        let bundledURL = Self.resolvedInfoString(forKey: "LCDefaultControlServerURL").isEmpty
            ? Self.fallbackServerURL
            : Self.resolvedInfoString(forKey: "LCDefaultControlServerURL")
        let bundledToken = Self.resolvedInfoString(forKey: "LCDefaultControlDeviceToken")

        let currentURL = (defaults.string(forKey: Self.serverURLKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let currentToken = (defaults.string(forKey: Self.deviceTokenKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lastSeededURL = (defaults.string(forKey: Self.seededURLKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lastSeededTokenHash = defaults.string(forKey: Self.seededTokenHashKey) ?? ""

        let isLegacyDebugURL = Self.legacyDebugServerURLs.contains(currentURL.lowercased())

        if currentURL.isEmpty || isLegacyDebugURL || (!lastSeededURL.isEmpty && currentURL == lastSeededURL && currentURL != bundledURL) {
            defaults.set(bundledURL, forKey: Self.serverURLKey)
            defaults.set(bundledURL, forKey: Self.seededURLKey)
        }

        if !bundledToken.isEmpty {
            let bundledHash = Self.sha256Hex(bundledToken)
            let currentHash = currentToken.isEmpty ? "" : Self.sha256Hex(currentToken)
            let shouldSeedToken = currentToken.isEmpty
                || isLegacyDebugURL
                || (!lastSeededTokenHash.isEmpty && currentHash == lastSeededTokenHash && currentHash != bundledHash)
            if shouldSeedToken {
                defaults.set(bundledToken, forKey: Self.deviceTokenKey)
                defaults.set(bundledHash, forKey: Self.seededTokenHashKey)
                if defaults.object(forKey: Self.enabledKey) == nil || isLegacyDebugURL {
                    defaults.set(true, forKey: Self.enabledKey)
                }
            }
        }
    }

    func binding(for containerFolderName: String?) -> LCControlBindingRecord? {
        guard let key = containerFolderName, !key.isEmpty else { return nil }
        ioLock.lock()
        defer { ioLock.unlock() }
        return bindingsByContainer[key]
    }

    func isManagedContainer(_ containerFolderName: String?) -> Bool {
        guard let key = containerFolderName, !key.isEmpty else { return false }
        ioLock.lock()
        let corrupted = isBindingsStoreCorrupted
        let hasRecord = bindingsByContainer[key] != nil
        ioLock.unlock()
        if hasRecord {
            return true
        }
        if corrupted {
            return true
        }
        if let fallbackIndex = defaults.array(forKey: Self.managedIndexKey) as? [String],
           fallbackIndex.contains(key) {
            return true
        }
        return false
    }

    func replaceBindings(_ list: [LCControlBindingRecord]) {
        var next: [String: LCControlBindingRecord] = [:]
        for item in list where !item.containerUuid.isEmpty {
            next[item.containerUuid] = item
        }
        ioLock.lock()
        let changed = next != bindingsByContainer || isBindingsStoreCorrupted
        bindingsByContainer = next
        isBindingsStoreCorrupted = false
        saveBindingsLocked()
        ioLock.unlock()

        if changed {
            DispatchQueue.main.async {
                self.objectWillChange.send()
            }
        }
    }

    func upsertBinding(_ record: LCControlBindingRecord) {
        guard !record.containerUuid.isEmpty else { return }
        ioLock.lock()
        bindingsByContainer[record.containerUuid] = record
        isBindingsStoreCorrupted = false
        saveBindingsLocked()
        ioLock.unlock()

        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    /// Emergency local unbind used only when the Control Center server is permanently unreachable.
    func emergencyUnbind(containerUUID: String) {
        ioLock.lock()
        bindingsByContainer.removeValue(forKey: containerUUID)
        if bindingsByContainer.isEmpty {
            isBindingsStoreCorrupted = false
        }
        saveBindingsLocked()
        ioLock.unlock()

        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    func emergencyUnbindAll() {
        ioLock.lock()
        bindingsByContainer.removeAll()
        isBindingsStoreCorrupted = false
        saveBindingsLocked()
        ioLock.unlock()

        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    func enqueuePendingRelease(_ item: LCControlPendingReleaseItem) {
        var stamped = item
        if (stamped.serverEndpointKey ?? "").isEmpty {
            stamped.serverEndpointKey = currentServerEndpointKey
        }
        let targetServer = stamped.serverEndpointKey ?? ""
        ioLock.lock()
        pendingReleases.removeAll(where: {
            $0.containerUuid == stamped.containerUuid && ($0.serverEndpointKey ?? "") == targetServer
        })
        pendingReleases.append(stamped)
        savePendingReleasesLocked()
        ioLock.unlock()

        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    func removePendingRelease(id itemId: String) {
        ioLock.lock()
        pendingReleases.removeAll(where: { $0.effectiveItemId == itemId })
        savePendingReleasesLocked()
        ioLock.unlock()

        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    func clearPendingReleases(forServerKey serverKey: String? = nil) {
        ioLock.lock()
        if let serverKey {
            pendingReleases.removeAll(where: { ($0.serverEndpointKey ?? "") == serverKey })
        } else {
            pendingReleases.removeAll()
        }
        savePendingReleasesLocked()
        ioLock.unlock()

        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    func snapshotPendingReleases(forServerKey serverKey: String? = nil) -> [LCControlPendingReleaseItem] {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard let serverKey else {
            return pendingReleases
        }
        return pendingReleases.filter { ($0.serverEndpointKey ?? "") == serverKey }
    }

    private func loadFromDisk() {
        ioLock.lock()
        defer { ioLock.unlock() }
        let fm = FileManager.default
        let bindingsExists = fm.fileExists(atPath: bindingsFileURL.path)
        let hadManagedFlag = defaults.bool(forKey: Self.hasManagedBindingsFlagKey)

        if bindingsExists {
            do {
                let data = try Data(contentsOf: bindingsFileURL)
                let decoded = try JSONDecoder().decode([String: LCControlBindingRecord].self, from: data)
                bindingsByContainer = decoded
                isBindingsStoreCorrupted = false
                syncManagedIndexLocked()
            } catch {
                NSLog("[LCControl] Failed to decode control_bindings.json (Fail-Closed active): %@", error.localizedDescription)
                isBindingsStoreCorrupted = true
            }
        } else if hadManagedFlag {
            NSLog("[LCControl] control_bindings.json missing while LCHasManagedControlBindings=true (Fail-Closed active)")
            isBindingsStoreCorrupted = true
        }

        if let data = try? Data(contentsOf: pendingReleasesFileURL),
           var decoded = try? JSONDecoder().decode([LCControlPendingReleaseItem].self, from: data) {
            let activeKey = currentServerEndpointKey
            if !activeKey.isEmpty {
                for idx in decoded.indices where (decoded[idx].serverEndpointKey ?? "").isEmpty {
                    decoded[idx].serverEndpointKey = activeKey
                }
            }
            pendingReleases = decoded
        }
    }

    private func syncManagedIndexLocked() {
        let keys = Array(bindingsByContainer.keys).sorted()
        defaults.set(keys, forKey: Self.managedIndexKey)
        defaults.set(!keys.isEmpty, forKey: Self.hasManagedBindingsFlagKey)
    }

    private func saveBindingsLocked() {
        let dir = bindingsFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(bindingsByContainer) {
            try? data.write(to: bindingsFileURL, options: .atomic)
        }
        syncManagedIndexLocked()
    }

    private func savePendingReleasesLocked() {
        let dir = pendingReleasesFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(pendingReleases) {
            try? data.write(to: pendingReleasesFileURL, options: .atomic)
        }
    }
}
