//
//  LCKeychainStore.swift
//  LiveContainerSwiftUI
//
//  Created for container keychain backup / restore.
//
//  Design notes:
//  - All operations are scoped by access group (agrp), NOT by container folder name.
//    The guest side reads keychain items only by kSecAttrAccessGroup (Tweaks/SecItem.m),
//    so "agrp" is the only dimension that matches what an app can actually see.
//  - Backup covers genericPassword / internetPassword / certificate / key items.
//    Identity items are derived from a matching certificate + key pair and come back
//    automatically once both halves are restored.
//  - SecAccessControl (accc) is serialized with SecAccessControlCopyData (exported symbol,
//    resolved via dlsym) and rebuilt with SecAccessControlCreateFromData on import.
//    Only if those symbols are unavailable does the exporter fall back to plain pdmn.
//  - Archive format: binary plist, plain text (no encryption).
//

import Foundation
import Security

enum LCKeychainClass: String, CaseIterable {
    case genericPassword = "genp"
    case internetPassword = "inet"
    case certificate = "cert"
    case key = "keys"
    case identity = "idnt"

    var secClass: String {
        switch self {
        case .genericPassword: return kSecClassGenericPassword as String
        case .internetPassword: return kSecClassInternetPassword as String
        case .certificate: return kSecClassCertificate as String
        case .key: return kSecClassKey as String
        case .identity: return kSecClassIdentity as String
        }
    }

    var displayName: String {
        switch self {
        case .genericPassword: return "Generic Password"
        case .internetPassword: return "Internet Password"
        case .certificate: return "Certificate"
        case .key: return "Key"
        case .identity: return "Identity"
        }
    }

    /// Whether items of this class are stored on their own and can be exported.
    /// `identity` is excluded: it is derived from a certificate + key pair.
    var isExportable: Bool {
        self != .identity
    }
}

enum LCKeychainError: LocalizedError {
    case teamIdentifierUnavailable
    case invalidGroup(Int)
    case accessGroupDenied(String)
    case archiveVersionUnsupported(Int)
    case archiveMalformed(String)
    case teamIdentifierMismatch(archived: String, current: String)
    case appIdentifierMismatch(archived: String, expected: String)
    case nothingExportable(String)
    case importPartialFailure(Int)
    case operationFailed(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .teamIdentifierUnavailable:
            return "Unable to determine the signing team identifier."
        case .invalidGroup(let gid):
            return "Invalid keychain group id: \(gid)"
        case .accessGroupDenied(let agrp):
            return "The current signature cannot access keychain group \(agrp)."
        case .archiveVersionUnsupported(let v):
            return "Unsupported backup version: \(v)."
        case .archiveMalformed(let reason):
            return "Invalid backup file: \(reason)"
        case .teamIdentifierMismatch(let archived, let current):
            return "This backup was created by a different signing identity (\(archived)), current is \(current)."
        case .appIdentifierMismatch(let archived, let expected):
            return "Backup belongs to app \(archived), which does not match target app \(expected)."
        case .nothingExportable(let detail):
            return "No exportable items in this access group (\(detail))."
        case .importPartialFailure(let count):
            return "Failed to import \(count) keychain item(s)."
        case .operationFailed(let op, let status):
            return "\(op) failed with OSStatus \(status)."
        }
    }
}

struct LCKeychainItem: Codable {
    let secClass: String
    let attributesData: Data
    let data: Data?
    let migratable: Bool
    /// Serialized `SecAccessControl` (from `SecAccessControlCopyData`). When present the item
    /// is restored with an identical access control object.
    var accessControlData: Data? = nil
    /// Legacy flag (older archives): access control was dropped and `pdmn` is used instead.
    var strippedAccessControl: Bool? = nil
}

struct LCKeychainArchive: Codable, Identifiable {
    var version: Int
    var exportedAt: Date
    var teamIdentifier: String
    var sourceGroupId: Int
    var containerName: String
    var appIdentifier: String?
    var hasNonMigratableItems: Bool?
    var nonMigratableCount: Int?
    /// Number of exported items whose original `kSecAttrAccessControl` was dropped.
    /// They are restored with the plain `kSecAttrAccessible` protection class instead.
    var strippedAccessControlCount: Int?
    var items: [LCKeychainItem]

    var id: String {
        "\(exportedAt.timeIntervalSince1970)-\(sourceGroupId)-\(items.count)"
    }

    /// Human readable group suffix, e.g. "shared.81"
    var sourceGroupDisplay: String {
        LCKeychainStore.displayGroupSuffix(for: sourceGroupId)
    }
}

struct LCKeychainField: Identifiable {
    let id = UUID()
    let name: String
    let value: String
}

struct LCKeychainItemSummary: Identifiable {
    let id: String
    let secClass: String
    let service: String?
    let account: String?
    let creationDate: Date?
    let hasAccessControl: Bool
    /// All returned attributes (raw key names such as `svce`, `acct`, `pdmn`, `alis`)
    /// plus `v_Data` when data could be read.
    let fields: [LCKeychainField]

    var classDisplayName: String {
        LCKeychainClass(rawValue: secClass)?.displayName ?? secClass
    }
}

struct LCKeychainImportFailure {
    let secClass: String
    let service: String?
    let account: String?
    let status: OSStatus
}

struct LCKeychainImportReport {
    var added = 0
    var updated = 0
    var skipped = 0
    var failures: [LCKeychainImportFailure] = []

    var failureCount: Int { failures.count }
}

struct LCKeychainPreflight {
    let archiveVersionSupported: Bool
    let teamIdentifierMatches: Bool
    let targetGroupAccessible: Bool
    let appIdentifierMatches: Bool
    let itemCount: Int
    let nonMigratableCount: Int

    var isReady: Bool {
        archiveVersionSupported && targetGroupAccessible && appIdentifierMatches
    }
}

struct LCContainerGroupDescriptor {
    let folderName: String
    let keychainGroupId: Int
}

final class LCKeychainStore {

    static let shared = LCKeychainStore()

    /// Not exposed by the public Security headers (it is the undocumented "alis" attribute
    /// LiveContainer itself writes, see LiveContainer/Tweaks/SecItem.m). Use the literal.
    static let aliasAttributeKey = "alis"

    /// Attributes that are safe to persist and re-add.
    private static let exportableAttributeKeys: [String] = [
        kSecAttrAccount as String,
        kSecAttrService as String,
        kSecAttrGeneric as String,
        kSecAttrLabel as String,
        kSecAttrDescription as String,
        kSecAttrComment as String,
        kSecAttrAccessible as String,
        aliasAttributeKey,
        kSecAttrServer as String,
        kSecAttrPort as String,
        kSecAttrProtocol as String,
        kSecAttrPath as String,
        kSecAttrAuthenticationType as String,
        kSecAttrSecurityDomain as String,
        kSecAttrSynchronizable as String,
        // key items
        kSecAttrKeyType as String,
        kSecAttrKeyClass as String,
        kSecAttrKeySizeInBits as String,
        kSecAttrApplicationTag as String,
        kSecAttrApplicationLabel as String,
    ]

    // MARK: - SecAccessControl serialization (exported, not in public headers)

    private typealias SecAccessControlCopyDataFn = @convention(c) (SecAccessControl) -> Unmanaged<CFData>?
    private typealias SecAccessControlCreateFromDataFn = @convention(c) (CFAllocator?, CFData, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<SecAccessControl>?

    private static let secAccessControlCopyDataFn: SecAccessControlCopyDataFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let symbol = dlsym(handle, "SecAccessControlCopyData") else {
            return nil
        }
        return unsafeBitCast(symbol, to: SecAccessControlCopyDataFn.self)
    }()

    private static let secAccessControlCreateFromDataFn: SecAccessControlCreateFromDataFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let symbol = dlsym(handle, "SecAccessControlCreateFromData") else {
            return nil
        }
        return unsafeBitCast(symbol, to: SecAccessControlCreateFromDataFn.self)
    }()

    static var canSerializeAccessControl: Bool {
        secAccessControlCopyDataFn != nil && secAccessControlCreateFromDataFn != nil
    }

    /// Serialize `kSecAttrAccessControl` of a copy-matching result dictionary, if any.
    static func accessControlData(from dict: [String: Any]) -> Data? {
        guard let raw = dict[kSecAttrAccessControl as String], let fn = secAccessControlCopyDataFn else {
            return nil
        }
        let object = raw as AnyObject
        guard CFGetTypeID(object) == SecAccessControlGetTypeID() else { return nil }
        let accessControl = raw as! SecAccessControl
        guard let data = fn(accessControl) else { return nil }
        return data.takeRetainedValue() as Data
    }

    static func accessControl(from data: Data) -> SecAccessControl? {
        guard let fn = secAccessControlCreateFromDataFn else { return nil }
        var error: Unmanaged<CFError>?
        guard let result = fn(nil, data as CFData, &error) else { return nil }
        return result.takeRetainedValue()
    }

    private init() {}

    // MARK: - Access group helpers

    func accessGroup(for groupId: Int) -> String? {
        guard groupId >= 0, groupId < SharedModel.keychainAccessGroupCount else { return nil }
        guard let team = LCSharedUtils.teamIdentifier(), !team.isEmpty else { return nil }
        let suffix = groupId == 0 ? "" : ".\(groupId)"
        return "\(team).com.kdt.livecontainer.shared\(suffix)"
    }

    /// "shared" for legacy group 0, "shared.81" otherwise. Mirrors Tweaks/SecItem.m.
    static func displayGroupSuffix(for groupId: Int) -> String {
        if groupId < 0 { return "invalid" }
        return groupId == 0 ? "shared" : "shared.\(groupId)"
    }

    func displayGroupSuffix(for groupId: Int) -> String {
        LCKeychainStore.displayGroupSuffix(for: groupId)
    }

    /// Probe whether the current signature is entitled to the given access group.
    func isAccessGroupAvailable(_ agrp: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword as String,
            kSecAttrAccount as String: "__lc_keychain_probe_account__",
            kSecAttrService as String: "__lc_keychain_probe_service__",
            kSecAttrAccessGroup as String: agrp,
            kSecReturnAttributes as String: true,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status != errSecMissingEntitlement
    }

    func resolvedAccessGroup(for groupId: Int) throws -> String {
        guard let agrp = accessGroup(for: groupId) else {
            if groupId < 0 || groupId >= SharedModel.keychainAccessGroupCount {
                throw LCKeychainError.invalidGroup(groupId)
            }
            throw LCKeychainError.teamIdentifierUnavailable
        }
        return agrp
    }

    // MARK: - Inspect

    /// List keychain items in the access group.
    /// For debugging, this also reads item data (v_Data) where the class allows it.
    func summaries(groupId: Int) throws -> [LCKeychainItemSummary] {
        let agrp = try resolvedAccessGroup(for: groupId)
        var result: [LCKeychainItemSummary] = []
        var index = 0

        for cls in LCKeychainClass.allCases {
            let wantsData = cls == .genericPassword || cls == .internetPassword || cls == .certificate
            var query: [String: Any] = [
                kSecClass as String: cls.secClass,
                kSecAttrAccessGroup as String: agrp,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ]
            if wantsData {
                query[kSecReturnData as String] = true
            }
            var raw: CFTypeRef?
            var status = SecItemCopyMatching(query as CFDictionary, &raw)
            var dataBlocked = false
            // If any item requires authentication, the whole query fails with
            // errSecInteractionNotAllowed. Fall back to attributes only.
            if wantsData && (status == errSecInteractionNotAllowed || status == errSecAuthFailed || status == errSecParam) {
                query[kSecReturnData as String] = nil
                raw = nil
                status = SecItemCopyMatching(query as CFDictionary, &raw)
                dataBlocked = true
            }
            switch status {
            case errSecSuccess:
                let dicts = (raw as? [[String: Any]]) ?? []
                for dict in dicts {
                    index += 1
                    var fields = LCKeychainStore.displayFields(from: dict)
                    if dataBlocked || (wantsData && dict[kSecValueData as String] == nil) {
                        fields.append(LCKeychainField(name: LCKeychainStore.valueDataKey, value: "(blocked by access control)"))
                    }
                    result.append(LCKeychainItemSummary(
                        id: "\(index)-\(cls.rawValue)",
                        secClass: cls.rawValue,
                        service: dict[kSecAttrService as String] as? String,
                        account: dict[kSecAttrAccount as String] as? String,
                        creationDate: dict[kSecAttrCreationDate as String] as? Date,
                        hasAccessControl: dict[kSecAttrAccessControl as String] != nil,
                        fields: fields
                    ))
                }
            case errSecItemNotFound:
                continue
            case errSecMissingEntitlement:
                throw LCKeychainError.accessGroupDenied(agrp)
            default:
                throw LCKeychainError.operationFailed("SecItemCopyMatching", status)
            }
        }
        return result
    }

    private func countItems(class cls: LCKeychainClass, agrp: String) throws -> Int {
        let query: [String: Any] = [
            kSecClass as String: cls.secClass,
            kSecAttrAccessGroup as String: agrp,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var raw: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &raw)
        switch status {
        case errSecSuccess:
            return (raw as? [[String: Any]])?.count ?? 0
        case errSecItemNotFound:
            return 0
        case errSecMissingEntitlement:
            throw LCKeychainError.accessGroupDenied(agrp)
        default:
            throw LCKeychainError.operationFailed("SecItemCopyMatching", status)
        }
    }

    // MARK: - Group Allocation & Exclusivity

    /// Collects all container -> keychainGroupId mappings across on-disk container folders and caller-provided descriptors.
    static func collectContainerGroupDescriptors(additional: [LCContainerGroupDescriptor] = []) -> [LCContainerGroupDescriptor] {
        var byFolder: [String: Int] = [:]
        let fm = FileManager.default
        let roots = [LCPath.dataPath, LCPath.lcGroupDataPath]
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for folder in entries {
                let plistURL = root.appendingPathComponent(folder).appendingPathComponent("LCContainerInfo.plist")
                if let dict = NSDictionary(contentsOf: plistURL) as? [String: Any],
                   let gid = dict["keychainGroupId"] as? Int {
                    byFolder[folder] = gid
                }
            }
        }
        for item in additional where !item.folderName.isEmpty {
            byFolder[item.folderName] = item.keychainGroupId
        }
        return byFolder.map { LCContainerGroupDescriptor(folderName: $0.key, keychainGroupId: $0.value) }
    }

    func allocateUniqueGroupId(
        preferred: Int? = nil,
        excluding: Set<Int> = [],
        knownDescriptors: [LCContainerGroupDescriptor]
    ) -> Int? {
        var used = Set<Int>([0]).union(excluding)
        for desc in knownDescriptors where desc.keychainGroupId >= 0 {
            used.insert(desc.keychainGroupId)
        }
        if let preferred,
           preferred > 0,
           preferred < SharedModel.keychainAccessGroupCount,
           !used.contains(preferred),
           let agrp = accessGroup(for: preferred),
           isAccessGroupAvailable(agrp) {
            return preferred
        }
        for candidate in 1..<SharedModel.keychainAccessGroupCount where !used.contains(candidate) {
            if let agrp = accessGroup(for: candidate), isAccessGroupAvailable(agrp) {
                return candidate
            }
        }
        return nil
    }

    /// Returns true only when `groupId > 0` and no other container on the device shares the same keychain group.
    func isGroupExclusive(
        _ groupId: Int,
        forContainer folderName: String,
        knownDescriptors: [LCContainerGroupDescriptor]
    ) -> Bool {
        guard groupId > 0, groupId < SharedModel.keychainAccessGroupCount else {
            return false
        }
        for desc in knownDescriptors where desc.keychainGroupId == groupId {
            if desc.folderName != folderName {
                return false
            }
        }
        return true
    }

    // MARK: - Delete

    /// Delete every keychain item in the access group, across all 5 sec classes.
    /// Only call directly when the caller has verified the access group is exclusively owned by a single container.
    @discardableResult
    func delete(groupId: Int) throws -> Int {
        let agrp = try resolvedAccessGroup(for: groupId)
        var affectedClasses = 0

        for cls in LCKeychainClass.allCases {
            let query: [String: Any] = [
                kSecClass as String: cls.secClass,
                kSecAttrAccessGroup as String: agrp,
            ]
            let status = SecItemDelete(query as CFDictionary)
            switch status {
            case errSecSuccess:
                affectedClasses += 1
            case errSecItemNotFound:
                continue
            case errSecMissingEntitlement:
                throw LCKeychainError.accessGroupDenied(agrp)
            default:
                throw LCKeychainError.operationFailed("SecItemDelete", status)
            }
        }
        return affectedClasses
    }

    /// Safe container-scoped deletion: deletes the whole group only when `isExclusive` is true (`groupId > 0` and unshared);
    /// otherwise scopes deletion strictly by `alis == containerName` inside the group so colliding/group-0 containers are untouched.
    @discardableResult
    func deleteForContainer(groupId: Int, containerName: String, isExclusive: Bool) throws -> Int {
        if isExclusive && groupId > 0 && groupId < SharedModel.keychainAccessGroupCount {
            return try delete(groupId: groupId)
        }
        let agrp = (groupId >= 0 && groupId < SharedModel.keychainAccessGroupCount)
            ? try resolvedAccessGroup(for: groupId)
            : nil
        var affectedClasses = 0

        for cls in LCKeychainClass.allCases {
            var query: [String: Any] = [
                kSecClass as String: cls.secClass,
                LCKeychainStore.aliasAttributeKey: containerName,
            ]
            if let agrp {
                query[kSecAttrAccessGroup as String] = agrp
            }
            var status = SecItemDelete(query as CFDictionary)
            if status == errSecParam && agrp != nil {
                // Some classes (e.g. keys/identities on older iOS) reject `alis` in SecItemDelete;
                // never fall back to wiping the entire shared group.
                status = deleteMatchingItemsByAliasScan(secClass: cls.secClass, agrp: agrp!, containerName: containerName)
            }
            switch status {
            case errSecSuccess:
                affectedClasses += 1
            case errSecItemNotFound:
                continue
            case errSecMissingEntitlement:
                if let agrp {
                    throw LCKeychainError.accessGroupDenied(agrp)
                }
            default:
                throw LCKeychainError.operationFailed("SecItemDelete", status)
            }
        }
        return affectedClasses
    }

    private func deleteMatchingItemsByAliasScan(secClass: String, agrp: String, containerName: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: secClass,
            kSecAttrAccessGroup as String: agrp,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var raw: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &raw)
        guard status == errSecSuccess, let dicts = raw as? [[String: Any]] else {
            return status
        }
        var deletedAny = false
        for dict in dicts {
            guard (dict[LCKeychainStore.aliasAttributeKey] as? String) == containerName else { continue }
            var delQuery: [String: Any] = [
                kSecClass as String: secClass,
                kSecAttrAccessGroup as String: agrp,
            ]
            for key in [
                kSecAttrAccount as String,
                kSecAttrService as String,
                kSecAttrGeneric as String,
                kSecAttrLabel as String,
                kSecAttrApplicationLabel as String,
                kSecAttrApplicationTag as String,
                kSecAttrServer as String,
            ] {
                if let v = dict[key] {
                    delQuery[key] = v
                }
            }
            if delQuery.count > 2, SecItemDelete(delQuery as CFDictionary) == errSecSuccess {
                deletedAny = true
            }
        }
        return deletedAny ? errSecSuccess : errSecItemNotFound
    }

    // MARK: - Export

    func exportOptional(
        groupId: Int,
        containerName: String,
        appIdentifier: String?,
        exclusive: Bool = true
    ) throws -> LCKeychainArchive? {
        do {
            return try export(
                groupId: groupId,
                containerName: containerName,
                appIdentifier: appIdentifier,
                exclusive: exclusive
            )
        } catch LCKeychainError.nothingExportable {
            return nil
        }
    }

    func export(
        groupId: Int,
        containerName: String,
        appIdentifier: String?,
        exclusive: Bool = true
    ) throws -> LCKeychainArchive {
        let agrp = try resolvedAccessGroup(for: groupId)
        guard let team = LCSharedUtils.teamIdentifier(), !team.isEmpty else {
            throw LCKeychainError.teamIdentifierUnavailable
        }

        var items: [LCKeychainItem] = []
        var nonMigratable = 0
        var counts: [String: Int] = [:]
        var aclStripped = 0
        var serializationFailures = 0
        var firstItemKeys = ""

        // Identity items are derived from a matching certificate + key pair.
        // They come back automatically once both halves are restored, so only count them.
        counts[LCKeychainClass.identity.rawValue] = try countItems(class: .identity, agrp: agrp)

        for cls in LCKeychainClass.allCases where cls.isExportable {
            // Keys are fetched by reference (SecKeyRef) and converted with
            // SecKeyCopyExternalRepresentation; data-bearing classes by attributes + data.
            var query: [String: Any] = [
                kSecClass as String: cls.secClass,
                kSecAttrAccessGroup as String: agrp,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ]
            if cls != .key {
                query[kSecReturnData as String] = true
            }
            var raw: CFTypeRef?
            var status = SecItemCopyMatching(query as CFDictionary, &raw)
            if cls == .certificate && (status == errSecParam || status == errSecInteractionNotAllowed) {
                // Some OS versions reject kSecReturnData for certificates; retry attributes only.
                query.removeValue(forKey: kSecReturnData as String)
                raw = nil
                status = SecItemCopyMatching(query as CFDictionary, &raw)
            }
            switch status {
            case errSecSuccess:
                let dicts = (raw as? [[String: Any]]) ?? []
                counts[cls.rawValue] = dicts.count
                for dict in dicts {
                    if !exclusive {
                        let itemAlias = dict[LCKeychainStore.aliasAttributeKey] as? String
                        if itemAlias != containerName {
                            continue
                        }
                    }
                    if firstItemKeys.isEmpty {
                        firstItemKeys = dict.keys.sorted().joined(separator: ",")
                    }

                    var attrs = LCKeychainStore.exportableAttributes(from: dict)
                    let hasAccessControl = dict[kSecAttrAccessControl as String] != nil
                    let aclData = LCKeychainStore.accessControlData(from: dict)
                    if hasAccessControl && aclData == nil {
                        // Serialization symbol unavailable on this system: fall back to pdmn.
                        aclStripped += 1
                    }
                    if aclData == nil && attrs[kSecAttrAccessible as String] == nil {
                        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked as String
                    }

                    var payload: Data?
                    switch cls {
                    case .genericPassword, .internetPassword:
                        payload = dict[kSecValueData as String] as? Data
                    case .certificate:
                        payload = dict[kSecValueData as String] as? Data
                        if payload == nil {
                            payload = LCKeychainStore.certificateData(for: dict, agrp: agrp)
                        }
                    case .key:
                        guard let key = LCKeychainStore.keyRef(for: dict, agrp: agrp) else {
                            nonMigratable += 1
                            continue
                        }
                        if let token = dict[kSecAttrTokenID as String] as? String,
                           token == (kSecAttrTokenIDSecureEnclave as String) {
                            // Secure Enclave private keys have no external representation.
                            nonMigratable += 1
                            continue
                        }
                        guard let external = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
                            nonMigratable += 1
                            continue
                        }
                        payload = external
                    default:
                        nonMigratable += 1
                        continue
                    }

                    guard let attrData = try? PropertyListSerialization.data(fromPropertyList: attrs, format: .binary, options: 0) else {
                        serializationFailures += 1
                        nonMigratable += 1
                        continue
                    }
                    items.append(LCKeychainItem(
                        secClass: cls.rawValue,
                        attributesData: attrData,
                        data: payload,
                        migratable: true,
                        accessControlData: aclData,
                        strippedAccessControl: (hasAccessControl && aclData == nil) ? true : nil
                    ))
                }
            case errSecItemNotFound:
                counts[cls.rawValue] = 0
                continue
            case errSecMissingEntitlement:
                throw LCKeychainError.accessGroupDenied(agrp)
            case errSecInteractionNotAllowed:
                throw LCKeychainError.operationFailed("SecItemCopyMatching (device locked)", status)
            default:
                throw LCKeychainError.operationFailed("SecItemCopyMatching", status)
            }
        }

        if items.isEmpty {
            let classSummary = LCKeychainClass.allCases
                .map { "\($0.rawValue)=\(counts[$0.rawValue] ?? 0)" }
                .joined(separator: " ")
            let detail = "\(classSummary); aclStripped=\(aclStripped); serializationFailed=\(serializationFailures); firstKeys=[\(firstItemKeys)]"
            NSLog("[LC] keychain export empty: %@", detail)
            throw LCKeychainError.nothingExportable(detail)
        }

        return LCKeychainArchive(
            version: 1,
            exportedAt: Date(),
            teamIdentifier: team,
            sourceGroupId: groupId,
            containerName: containerName,
            appIdentifier: appIdentifier,
            hasNonMigratableItems: nonMigratable > 0,
            nonMigratableCount: nonMigratable,
            strippedAccessControlCount: aclStripped > 0 ? aclStripped : nil,
            items: items
        )
    }

    // MARK: - Import

    func preflight(
        archive: LCKeychainArchive,
        targetGroupId: Int,
        expectedAppIdentifier: String? = nil
    ) -> LCKeychainPreflight {
        let currentTeam = LCSharedUtils.teamIdentifier() ?? ""
        let agrp = accessGroup(for: targetGroupId)
        let accessible = agrp.map { isAccessGroupAvailable($0) } ?? false
        let appMatches: Bool = {
            guard let expected = expectedAppIdentifier, !expected.isEmpty,
                  let archivedApp = archive.appIdentifier, !archivedApp.isEmpty else {
                return true
            }
            return archivedApp == expected
        }()
        return LCKeychainPreflight(
            archiveVersionSupported: archive.version == 1,
            teamIdentifierMatches: !currentTeam.isEmpty && archive.teamIdentifier == currentTeam,
            targetGroupAccessible: accessible,
            appIdentifierMatches: appMatches,
            itemCount: archive.items.count,
            nonMigratableCount: archive.nonMigratableCount ?? 0
        )
    }

    /// Restore an archive into the target access group.
    /// `targetGroupId` is the group declared by the destination container's LCContainerInfo.plist —
    /// the archive's `sourceGroupId` is informational only and must not be used as target.
    func importArchive(_ archive: LCKeychainArchive, targetGroupId: Int, containerName: String) throws -> LCKeychainImportReport {
        guard archive.version == 1 else {
            throw LCKeychainError.archiveVersionUnsupported(archive.version)
        }
        guard let team = LCSharedUtils.teamIdentifier(), !team.isEmpty else {
            throw LCKeychainError.teamIdentifierUnavailable
        }
        // Exported .lckc archives strip kSecAttrAccessGroup and rebuild it under the destination device's TeamID.
        let agrp = try resolvedAccessGroup(for: targetGroupId)
        guard isAccessGroupAvailable(agrp) else {
            throw LCKeychainError.accessGroupDenied(agrp)
        }

        var report = LCKeychainImportReport()

        for item in archive.items {
            guard let cls = LCKeychainClass(rawValue: item.secClass), cls.isExportable else {
                report.skipped += 1
                continue
            }
            guard let plist = try? PropertyListSerialization.propertyList(from: item.attributesData, format: nil),
                  let attrs = plist as? [String: Any] else {
                report.skipped += 1
                continue
            }

            let service = attrs[kSecAttrService as String] as? String
            let account = attrs[kSecAttrAccount as String] as? String

            var addAttrs = attrs
            if cls == .key {
                // Consumed by SecKeyCreateWithData / derived by the system; not item attributes.
                addAttrs.removeValue(forKey: kSecAttrKeyType as String)
                addAttrs.removeValue(forKey: kSecAttrKeyClass as String)
                addAttrs.removeValue(forKey: kSecAttrKeySizeInBits as String)
                addAttrs.removeValue(forKey: kSecAttrApplicationLabel as String)
            }
            addAttrs[kSecClass as String] = cls.secClass
            addAttrs[kSecAttrAccessGroup as String] = agrp
            // Always bind imported items to the target container folder so group-0 / collided cleanups stay scoped.
            addAttrs[LCKeychainStore.aliasAttributeKey] = containerName

            var aclApplied = false
            if let aclData = item.accessControlData, let acl = LCKeychainStore.accessControl(from: aclData) {
                // kSecAttrAccessControl and kSecAttrAccessible are mutually exclusive.
                addAttrs.removeValue(forKey: kSecAttrAccessible as String)
                addAttrs[kSecAttrAccessControl as String] = acl
                aclApplied = true
            }
            if !aclApplied && addAttrs[kSecAttrAccessible as String] == nil {
                addAttrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked as String
            }

            var status: OSStatus

            switch cls {
            case .genericPassword, .internetPassword, .certificate:
                guard let data = item.data else {
                    report.skipped += 1
                    continue
                }
                addAttrs[kSecValueData as String] = data
                status = SecItemAdd(addAttrs as CFDictionary, nil)
                if status == errSecParam && cls == .certificate {
                    // Certificate items may reject protection-class attributes.
                    var retry = addAttrs
                    retry.removeValue(forKey: kSecAttrAccessible as String)
                    retry.removeValue(forKey: kSecAttrAccessControl as String)
                    status = SecItemAdd(retry as CFDictionary, nil)
                }
                if status == errSecDuplicateItem {
                    if cls == .certificate {
                        // The identical certificate is already installed.
                        report.skipped += 1
                        continue
                    }
                    var query: [String: Any] = [
                        kSecClass as String: cls.secClass,
                        kSecAttrAccessGroup as String: agrp,
                    ]
                    for attributeKey in LCKeychainStore.primaryKeyAttributes(for: cls) {
                        if let value = attrs[attributeKey] {
                            query[attributeKey] = value
                        }
                    }
                    let updates: [String: Any] = [kSecValueData as String: data]
                    status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
                    if status == errSecSuccess {
                        report.updated += 1
                    } else {
                        report.failures.append(LCKeychainImportFailure(secClass: item.secClass, service: service, account: account, status: status))
                    }
                    continue
                }

            case .key:
                guard let data = item.data, let key = LCKeychainStore.makeKey(externalData: data, attrs: attrs) else {
                    report.skipped += 1
                    continue
                }
                addAttrs[kSecValueRef as String] = key
                status = SecItemAdd(addAttrs as CFDictionary, nil)
                if status == errSecDuplicateItem {
                    // Identify the existing key by application label or tag before deleting.
                    // Never fall back to a class-only query: that would wipe every key in the group.
                    var query: [String: Any] = [
                        kSecClass as String: kSecClassKey as String,
                        kSecAttrAccessGroup as String: agrp,
                    ]
                    let identifyingKeys = [kSecAttrApplicationLabel as String, kSecAttrApplicationTag as String]
                    var hasIdentifyingKey = false
                    for attributeKey in identifyingKeys {
                        if let value = attrs[attributeKey] {
                            query[attributeKey] = value
                            hasIdentifyingKey = true
                        }
                    }
                    for attributeKey in [kSecAttrKeyClass as String, kSecAttrKeyType as String] {
                        if let value = attrs[attributeKey] {
                            query[attributeKey] = value
                        }
                    }
                    if !hasIdentifyingKey {
                        report.failures.append(LCKeychainImportFailure(secClass: item.secClass, service: service, account: account, status: status))
                        continue
                    }
                    SecItemDelete(query as CFDictionary)
                    status = SecItemAdd(addAttrs as CFDictionary, nil)
                    if status == errSecSuccess {
                        report.updated += 1
                    } else {
                        report.failures.append(LCKeychainImportFailure(secClass: item.secClass, service: service, account: account, status: status))
                    }
                    continue
                }

            default:
                report.skipped += 1
                continue
            }

            if status == errSecSuccess {
                report.added += 1
            } else {
                report.failures.append(LCKeychainImportFailure(secClass: item.secClass, service: service, account: account, status: status))
            }
        }

        return report
    }

    // MARK: - Archive coding

    static func encode(_ archive: LCKeychainArchive) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(archive)
    }

    static func decode(_ data: Data) throws -> LCKeychainArchive {
        do {
            return try PropertyListDecoder().decode(LCKeychainArchive.self, from: data)
        } catch {
            throw LCKeychainError.archiveMalformed(error.localizedDescription)
        }
    }

    // MARK: - Attribute helpers

    static let valueDataKey = kSecValueData as String

    /// Display order for raw attribute keys (4-char codes as returned by Security).
    private static let preferredAttributeOrder: [String] = [
        kSecAttrService as String,
        kSecAttrAccount as String,
        kSecAttrGeneric as String,
        kSecAttrLabel as String,
        kSecAttrDescription as String,
        kSecAttrComment as String,
        kSecAttrAccessible as String,
        aliasAttributeKey,
        kSecAttrServer as String,
        kSecAttrPort as String,
        kSecAttrProtocol as String,
        kSecAttrPath as String,
        kSecAttrAuthenticationType as String,
        kSecAttrSecurityDomain as String,
        kSecAttrSynchronizable as String,
        kSecAttrCreationDate as String,
        kSecAttrModificationDate as String,
    ]

    private static let attributeDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// Flatten a Security attributes dictionary into ordered `name: value` rows.
    /// `v_Data` (kSecValueData) is rendered last as decoded text or hex.
    static func displayFields(from dict: [String: Any]) -> [LCKeychainField] {
        var fields: [LCKeychainField] = []
        var handled = Set<String>()

        for key in preferredAttributeOrder {
            if let value = dict[key] {
                handled.insert(key)
                fields.append(LCKeychainField(name: key, value: formatAttributeValue(value)))
            }
        }
        let rest = dict.keys.filter { !handled.contains($0) && $0 != valueDataKey }.sorted()
        for key in rest {
            if let value = dict[key] {
                fields.append(LCKeychainField(name: key, value: formatAttributeValue(value)))
            }
        }
        if let data = dict[valueDataKey] as? Data {
            fields.append(LCKeychainField(name: valueDataKey, value: displayText(for: data)))
        }
        return fields
    }

    static func formatAttributeValue(_ value: Any) -> String {
        switch value {
        case let string as String:
            return string
        case let date as Date:
            return attributeDateFormatter.string(from: date)
        case let data as Data:
            return "hex:" + hexPreview(data)
        case let number as NSNumber:
            return number.stringValue
        default:
            return "\(value)"
        }
    }

    static func hexPreview(_ data: Data, limit: Int = 256) -> String {
        let hex = data.prefix(limit).map { String(format: "%02x", $0) }.joined()
        if data.count > limit {
            return "\(hex)… (\(data.count) bytes)"
        }
        return hex
    }

    /// Render item data as UTF-8 text when it looks printable, otherwise as hex.
    static func displayText(for data: Data?) -> String {
        guard let data else { return "(nil)" }
        if data.isEmpty { return "(empty)" }
        if let string = String(data: data, encoding: .utf8), isMostlyPrintable(string) {
            if string.count > 2000 {
                return String(string.prefix(2000)) + "… (\(data.count) bytes)"
            }
            return string
        }
        return "hex:" + hexPreview(data)
    }

    private static func isMostlyPrintable(_ string: String) -> Bool {
        for scalar in string.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { continue }
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return true
    }

    // MARK: - Certificate / Key helpers

    /// Fetch DER bytes of a certificate via a reference query.
    private static func certificateData(for dict: [String: Any], agrp: String) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassCertificate as String,
            kSecAttrAccessGroup as String: agrp,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let label = dict[kSecAttrLabel as String] {
            query[kSecAttrLabel as String] = label
        }
        var raw: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &raw) == errSecSuccess, let raw else {
            return nil
        }
        let object = raw as AnyObject
        guard CFGetTypeID(object) == SecCertificateGetTypeID() else { return nil }
        let certificate = unsafeBitCast(object, to: SecCertificate.self)
        return SecCertificateCopyData(certificate) as Data
    }

    /// Resolve the SecKeyRef for a key item attribute dictionary.
    private static func keyRef(for dict: [String: Any], agrp: String) -> SecKey? {
        if let raw = dict[kSecValueRef as String] {
            let object = raw as AnyObject
            if CFGetTypeID(object) == SecKeyGetTypeID() {
                return unsafeBitCast(object, to: SecKey.self)
            }
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey as String,
            kSecAttrAccessGroup as String: agrp,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        for attributeKey in [
            kSecAttrApplicationLabel as String,
            kSecAttrKeyClass as String,
            kSecAttrKeyType as String,
            kSecAttrApplicationTag as String,
        ] {
            if let value = dict[attributeKey] {
                query[attributeKey] = value
            }
        }
        var raw: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &raw) == errSecSuccess, let raw else {
            return nil
        }
        let object = raw as AnyObject
        guard CFGetTypeID(object) == SecKeyGetTypeID() else { return nil }
        return unsafeBitCast(object, to: SecKey.self)
    }

    /// Rebuild a SecKeyRef from its external representation plus stored type/class attributes.
    private static func makeKey(externalData: Data, attrs: [String: Any]) -> SecKey? {
        guard let keyType = attrs[kSecAttrKeyType as String],
              let keyClass = attrs[kSecAttrKeyClass as String] else {
            return nil
        }
        var params: [String: Any] = [
            kSecAttrKeyType as String: keyType,
            kSecAttrKeyClass as String: keyClass,
        ]
        if let bits = attrs[kSecAttrKeySizeInBits as String] {
            params[kSecAttrKeySizeInBits as String] = bits
        }
        return SecKeyCreateWithData(externalData as CFData, params as CFDictionary, nil)
    }

    static func decodeAttributes(of item: LCKeychainItem) -> [String: Any] {
        guard let plist = try? PropertyListSerialization.propertyList(from: item.attributesData, format: nil) else {
            return [:]
        }
        return (plist as? [String: Any]) ?? [:]
    }

    private static func exportableAttributes(from dict: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in exportableAttributeKeys {
            guard let value = dict[key] else { continue }
            if value is String || value is Data || value is NSNumber || value is Date {
                out[key] = value
            }
        }
        return out
    }

    private static func primaryKeyAttributes(for cls: LCKeychainClass) -> [String] {
        switch cls {
        case .genericPassword:
            return [
                kSecAttrAccount as String,
                kSecAttrService as String,
                kSecAttrGeneric as String,
            ]
        case .internetPassword:
            return [
                kSecAttrAccount as String,
                kSecAttrServer as String,
                kSecAttrProtocol as String,
                kSecAttrAuthenticationType as String,
                kSecAttrPort as String,
                kSecAttrPath as String,
            ]
        default:
            return [kSecAttrAccount as String, kSecAttrService as String]
        }
    }
}
