//
//  LCMaterialService.swift
//  LiveContainerSwiftUI
//
//  Exports container keychain (.lckc) + game NSUserDefaults plist, and restores incoming .lckc archives
//  into existing or newly allocated isolated keychain group containers (1...127).
//

import Foundation
import UIKit

enum LCMaterialError: LocalizedError {
    case deviceLocked
    case containerNotFound(String)
    case containerCurrentlyRunning(String)
    case appNotFound(String)
    case invalidKeychainGroup(Int)
    case teamIdentifierMismatch(expected: String, current: String)
    case noFreeKeychainGroupAvailable
    case targetGroupNotAccessible(Int)

    var errorDescription: String? {
        switch self {
        case .deviceLocked:
            return "lc.control.error.deviceLocked".loc
        case .containerNotFound(let id):
            return "Container not found: \(id)"
        case .containerCurrentlyRunning(let name):
            return "Container \(name) is still running; terminate the game process before exporting credentials."
        case .appNotFound(let bid):
            return "Target app (\(bid)) is not installed in LiveContainer."
        case .invalidKeychainGroup(let gid):
            return "Container has invalid keychainGroupId (\(gid))."
        case .teamIdentifierMismatch(let expected, let current):
            return "TeamID mismatch: archive signed with \(expected), current device is \(current)."
        case .noFreeKeychainGroupAvailable:
            return "All 127 isolated keychain access groups are currently occupied on this device."
        case .targetGroupNotAccessible(let gid):
            return "Keychain access group shared.\(gid) is not accessible under the current signature."
        }
    }
}

struct LCMaterialSnapshot {
    let containerUUID: String
    let containerName: String
    let bundleIdentifier: String
    let appVersion: String
    let lckcData: Data
    let prefsData: Data?
}

struct LCRestoreKeychainOutcome {
    let containerUUID: String
    let containerName: String
    let keychainGroupId: Int
    let added: Int
    let updated: Int
    let failureCount: Int
    let reusedHotSlot: Bool
    let evictedAccountId: String?
}

private actor LCMaterialIOActor {
    private var busyContainers: Set<String> = []

    func withContainerLock<T>(containerUUID: String, _ work: () throws -> T) async throws -> T {
        while busyContainers.contains(containerUUID) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        busyContainers.insert(containerUUID)
        defer { busyContainers.remove(containerUUID) }
        return try work()
    }

    func decodeArchive(_ data: Data) throws -> LCKeychainArchive {
        try LCKeychainStore.decode(data)
    }

    func exportMaterial(
        containerUUID: String,
        containerName: String,
        containerURL: URL,
        bundleId: String,
        appVersion: String,
        groupId: Int,
        knownDescriptors: [LCContainerGroupDescriptor]
    ) async throws -> LCMaterialSnapshot {
        try await withContainerLock(containerUUID: containerUUID) {
            let isExclusive = LCKeychainStore.shared.isGroupExclusive(
                groupId,
                forContainer: containerUUID,
                knownDescriptors: knownDescriptors
            )
            let archive = try LCKeychainStore.shared.export(
                groupId: groupId,
                containerName: containerUUID,
                appIdentifier: bundleId,
                exclusive: isExclusive
            )
            let lckcData = try LCKeychainStore.encode(archive)

            let prefsURL = containerURL
                .appendingPathComponent("Library/Preferences")
                .appendingPathComponent("\(bundleId).plist")
            let prefsData = try? Data(contentsOf: prefsURL)

            return LCMaterialSnapshot(
                containerUUID: containerUUID,
                containerName: containerName,
                bundleIdentifier: bundleId,
                appVersion: appVersion,
                lckcData: lckcData,
                prefsData: prefsData
            )
        }
    }

    func restoreIntoNewContainer(
        archive: LCKeychainArchive,
        prefsData: Data?,
        folderUUID: String,
        containerName: String,
        containerURL: URL,
        targetBundleId: String,
        groupId: Int,
        donorDocsURL: URL?,
        isExclusive: Bool
    ) async throws -> LCKeychainImportReport {
        try await withContainerLock(containerUUID: folderUUID) {
            let preflight = LCKeychainStore.shared.preflight(
                archive: archive,
                targetGroupId: groupId,
                expectedAppIdentifier: targetBundleId
            )
            try Self.validatePreflight(preflight, archive: archive, targetGroupId: groupId, expectedAppId: targetBundleId)

            let fm = FileManager.default
            var createdDir = false
            do {
                try fm.createDirectory(at: containerURL, withIntermediateDirectories: true)
                createdDir = true

                let infoDict: [String: Any] = [
                    "appIdentifier": targetBundleId,
                    "name": containerName,
                    "keychainGroupId": groupId,
                    "isolateAppGroup": false,
                    "spoofIdentifierForVendor": false,
                ]
                let plistData = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
                try plistData.write(to: containerURL.appendingPathComponent("LCContainerInfo.plist"), options: .atomic)

                if let donorDocsURL {
                    try Self.cloneStaticAssets(fromDocs: donorDocsURL, toContainer: containerURL, bundleIdentifier: targetBundleId)
                }

                let report = try LCKeychainStore.shared.importArchive(
                    archive,
                    targetGroupId: groupId,
                    containerName: folderUUID
                )
                try Self.validateImportReport(report, archive: archive)

                if let prefsData, !prefsData.isEmpty {
                    let prefsDir = containerURL.appendingPathComponent("Library/Preferences", isDirectory: true)
                    try fm.createDirectory(at: prefsDir, withIntermediateDirectories: true)
                    try prefsData.write(to: prefsDir.appendingPathComponent("\(targetBundleId).plist"), options: .atomic)
                }
                return report
            } catch {
                _ = try? LCKeychainStore.shared.deleteForContainer(
                    groupId: groupId,
                    containerName: folderUUID,
                    isExclusive: isExclusive
                )
                if createdDir {
                    try? fm.removeItem(at: containerURL)
                }
                throw error
            }
        }
    }

    func restoreIntoExistingContainer(
        archive: LCKeychainArchive,
        prefsData: Data?,
        containerUUID: String,
        containerURL: URL,
        targetBundleId: String,
        groupId: Int,
        isExclusive: Bool,
        shouldScrubIdentity: Bool,
        updatedContainerName: String?,
        rotateIDFV: Bool,
        newIDFV: String?,
        isolateAppGroup: Bool
    ) async throws -> LCKeychainImportReport {
        try await withContainerLock(containerUUID: containerUUID) {
            let preflight = LCKeychainStore.shared.preflight(
                archive: archive,
                targetGroupId: groupId,
                expectedAppIdentifier: targetBundleId
            )
            try Self.validatePreflight(preflight, archive: archive, targetGroupId: groupId, expectedAppId: targetBundleId)

            let fm = FileManager.default
            let infoURL = containerURL.appendingPathComponent("LCContainerInfo.plist")
            let prefsDir = containerURL.appendingPathComponent("Library/Preferences", isDirectory: true)
            let prefsFile = prefsDir.appendingPathComponent("\(targetBundleId).plist")

            let oldInfoData = try? Data(contentsOf: infoURL)
            let oldPrefsData = try? Data(contentsOf: prefsFile)
            let oldKeychain = try LCKeychainStore.shared.exportOptional(
                groupId: groupId,
                containerName: containerUUID,
                appIdentifier: targetBundleId,
                exclusive: isExclusive
            )

            let stagingURL = containerURL.appendingPathComponent(".lc_rollback_\(UUID().uuidString)", isDirectory: true)
            var didStageFiles = false
            var didModifyKeychain = false

            do {
                if shouldScrubIdentity {
                    try Self.stageScrubbedIdentity(
                        containerURL: containerURL,
                        stagingURL: stagingURL,
                        bundleIdentifier: targetBundleId
                    )
                    didStageFiles = true

                    var nextInfo: [String: Any] = (oldInfoData.flatMap {
                        try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
                    }) ?? [:]
                    nextInfo["appIdentifier"] = targetBundleId
                    nextInfo["keychainGroupId"] = groupId
                    nextInfo["isolateAppGroup"] = isolateAppGroup
                    nextInfo["spoofIdentifierForVendor"] = rotateIDFV
                    if let updatedContainerName, !updatedContainerName.isEmpty {
                        nextInfo["name"] = updatedContainerName
                    } else if nextInfo["name"] == nil {
                        nextInfo["name"] = containerUUID
                    }
                    if rotateIDFV, let newIDFV {
                        nextInfo["spoofedIdentifierForVendor"] = newIDFV
                    }
                    let encodedInfo = try PropertyListSerialization.data(fromPropertyList: nextInfo, format: .binary, options: 0)
                    try encodedInfo.write(to: infoURL, options: .atomic)
                }

                didModifyKeychain = true
                if shouldScrubIdentity {
                    _ = try LCKeychainStore.shared.deleteForContainer(
                        groupId: groupId,
                        containerName: containerUUID,
                        isExclusive: isExclusive
                    )
                }

                let report = try LCKeychainStore.shared.importArchive(
                    archive,
                    targetGroupId: groupId,
                    containerName: containerUUID
                )
                try Self.validateImportReport(report, archive: archive)

                if let prefsData, !prefsData.isEmpty {
                    try fm.createDirectory(at: prefsDir, withIntermediateDirectories: true)
                    try prefsData.write(to: prefsFile, options: .atomic)
                }

                if didStageFiles {
                    try? fm.removeItem(at: stagingURL)
                }
                return report
            } catch {
                if didModifyKeychain {
                    _ = try? LCKeychainStore.shared.deleteForContainer(
                        groupId: groupId,
                        containerName: containerUUID,
                        isExclusive: isExclusive
                    )
                    if let oldKeychain {
                        _ = try? LCKeychainStore.shared.importArchive(
                            oldKeychain,
                            targetGroupId: groupId,
                            containerName: containerUUID
                        )
                    }
                }
                if didStageFiles {
                    Self.rollbackStagedIdentity(containerURL: containerURL, stagingURL: stagingURL)
                }
                if let oldInfoData {
                    try? oldInfoData.write(to: infoURL, options: .atomic)
                }
                if !shouldScrubIdentity, let oldPrefsData {
                    try? fm.createDirectory(at: prefsDir, withIntermediateDirectories: true)
                    try? oldPrefsData.write(to: prefsFile, options: .atomic)
                }
                throw error
            }
        }
    }

    private static func validatePreflight(
        _ preflight: LCKeychainPreflight,
        archive: LCKeychainArchive,
        targetGroupId: Int,
        expectedAppId: String
    ) throws {
        if !preflight.archiveVersionSupported {
            throw LCKeychainError.archiveVersionUnsupported(archive.version)
        }
        if !preflight.targetGroupAccessible {
            throw LCMaterialError.targetGroupNotAccessible(targetGroupId)
        }
        if !preflight.appIdentifierMatches {
            throw LCKeychainError.appIdentifierMismatch(
                archived: archive.appIdentifier ?? "unknown",
                expected: expectedAppId
            )
        }
    }

    private static func validateImportReport(_ report: LCKeychainImportReport, archive: LCKeychainArchive) throws {
        if report.failureCount > 0 {
            throw LCKeychainError.importPartialFailure(report.failureCount)
        }
        if !archive.items.isEmpty && (report.added + report.updated) == 0 {
            throw LCKeychainError.importPartialFailure(archive.items.count)
        }
    }

    private static func stageScrubbedIdentity(containerURL: URL, stagingURL: URL, bundleIdentifier: String? = nil) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: containerURL.path) else { return }

        let topStage = stagingURL.appendingPathComponent("top", isDirectory: true)
        let docsStage = stagingURL.appendingPathComponent("docs", isDirectory: true)
        try fm.createDirectory(at: topStage, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsStage, withIntermediateDirectories: true)

        let topAllowed: Set<String> = ["LCContainerInfo.plist", "Documents", stagingURL.lastPathComponent]
        let topEntries = try fm.contentsOfDirectory(atPath: containerURL.path)
        for name in topEntries where !topAllowed.contains(name) {
            let src = containerURL.appendingPathComponent(name)
            let dst = topStage.appendingPathComponent(name)
            try fm.moveItem(at: src, to: dst)
        }

        let docsURL = containerURL.appendingPathComponent("Documents", isDirectory: true)
        if fm.fileExists(atPath: docsURL.path) {
            let docEntries = try fm.contentsOfDirectory(atPath: docsURL.path)
            for name in docEntries {
                let keep = LCGameRegistry.isStaticAssetEntry(name: name, bundleIdentifier: bundleIdentifier)
                if !keep {
                    try fm.moveItem(
                        at: docsURL.appendingPathComponent(name),
                        to: docsStage.appendingPathComponent(name)
                    )
                }
            }
        } else {
            try fm.createDirectory(at: docsURL, withIntermediateDirectories: true)
        }

        try fm.createDirectory(at: containerURL.appendingPathComponent("Library/Preferences", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: containerURL.appendingPathComponent("tmp", isDirectory: true), withIntermediateDirectories: true)
    }

    private static func rollbackStagedIdentity(containerURL: URL, stagingURL: URL) {
        let fm = FileManager.default
        let topStage = stagingURL.appendingPathComponent("top", isDirectory: true)
        let docsStage = stagingURL.appendingPathComponent("docs", isDirectory: true)

        if let entries = try? fm.contentsOfDirectory(atPath: topStage.path) {
            for name in entries {
                let dst = containerURL.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) {
                    try? fm.removeItem(at: dst)
                }
                try? fm.moveItem(at: topStage.appendingPathComponent(name), to: dst)
            }
        }

        let docsURL = containerURL.appendingPathComponent("Documents", isDirectory: true)
        if let docEntries = try? fm.contentsOfDirectory(atPath: docsStage.path) {
            try? fm.createDirectory(at: docsURL, withIntermediateDirectories: true)
            for name in docEntries {
                let dst = docsURL.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) {
                    try? fm.removeItem(at: dst)
                }
                try? fm.moveItem(at: docsStage.appendingPathComponent(name), to: dst)
            }
        }
        try? fm.removeItem(at: stagingURL)
    }

    private static func cloneStaticAssets(fromDocs srcDocs: URL, toContainer destContainer: URL, bundleIdentifier: String? = nil) throws {
        let fm = FileManager.default
        let dstDocs = destContainer.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: dstDocs, withIntermediateDirectories: true)

        let entries = try fm.contentsOfDirectory(atPath: srcDocs.path)
        for name in entries {
            let isStatic = LCGameRegistry.isStaticAssetEntry(name: name, bundleIdentifier: bundleIdentifier)
            guard isStatic else { continue }
            let srcItem = srcDocs.appendingPathComponent(name)
            let dstItem = dstDocs.appendingPathComponent(name)
            if !fm.fileExists(atPath: dstItem.path) {
                try fm.copyItem(at: srcItem, to: dstItem)
            }
        }
    }

    func readGameProfile(containerURL: URL, bundleIdentifier: String) -> LCLocalGamePrefsProfile? {
        LCLocalGamePrefsProfile.read(from: containerURL, bundleIdentifier: bundleIdentifier)
    }

    func findFirstEmptyCandidate(
        candidates: [(folderName: String, containerURL: URL, hasAssets: Bool)],
        bundleIdentifier: String
    ) -> String? {
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.hasAssets != rhs.hasAssets {
                return lhs.hasAssets && !rhs.hasAssets
            }
            return lhs.folderName < rhs.folderName
        }
        for item in sorted {
            let prof = LCLocalGamePrefsProfile.read(from: item.containerURL, bundleIdentifier: bundleIdentifier)
            if prof == nil || prof?.hasValidGameAccount == false {
                return item.folderName
            }
        }
        return nil
    }

    func scrubAndPrepareUnusedContainer(
        containerURL: URL,
        containerUUID: String,
        targetBundleId: String,
        groupId: Int,
        donorDocsURL: URL?,
        rotateIDFV: Bool,
        newIDFV: String?,
        isolateAppGroup: Bool,
        updatedName: String?
    ) async throws {
        try await withContainerLock(containerUUID: containerUUID) {
            let fm = FileManager.default
            let infoURL = containerURL.appendingPathComponent("LCContainerInfo.plist")
            let oldInfoData = try? Data(contentsOf: infoURL)
            let stagingURL = containerURL.appendingPathComponent(".lc_rollback_\(UUID().uuidString)", isDirectory: true)
            var didStageFiles = false
            var didDeleteKeychain = false

            let oldKeychain = try LCKeychainStore.shared.exportOptional(
                groupId: groupId,
                containerName: containerUUID,
                appIdentifier: targetBundleId,
                exclusive: true
            )

            do {
                try Self.stageScrubbedIdentity(containerURL: containerURL, stagingURL: stagingURL, bundleIdentifier: targetBundleId)
                didStageFiles = true

                if let donorDocsURL {
                    try Self.cloneStaticAssets(fromDocs: donorDocsURL, toContainer: containerURL, bundleIdentifier: targetBundleId)
                }

                didDeleteKeychain = true
                _ = try LCKeychainStore.shared.deleteForContainer(
                    groupId: groupId,
                    containerName: containerUUID,
                    isExclusive: true
                )

                var nextInfo: [String: Any] = (oldInfoData.flatMap {
                    try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
                }) ?? [:]
                nextInfo["appIdentifier"] = targetBundleId
                nextInfo["keychainGroupId"] = groupId
                nextInfo["isolateAppGroup"] = isolateAppGroup
                nextInfo["spoofIdentifierForVendor"] = rotateIDFV
                if let updatedName, !updatedName.isEmpty {
                    nextInfo["name"] = updatedName
                } else if nextInfo["name"] == nil {
                    nextInfo["name"] = containerUUID
                }
                if rotateIDFV, let newIDFV {
                    nextInfo["spoofedIdentifierForVendor"] = newIDFV
                }
                let encodedInfo = try PropertyListSerialization.data(fromPropertyList: nextInfo, format: .binary, options: 0)
                try encodedInfo.write(to: infoURL, options: .atomic)

                try? fm.removeItem(at: stagingURL)
            } catch {
                if didDeleteKeychain, let oldKeychain {
                    _ = try? LCKeychainStore.shared.importArchive(
                        oldKeychain,
                        targetGroupId: groupId,
                        containerName: containerUUID
                    )
                }
                if didStageFiles {
                    Self.rollbackStagedIdentity(containerURL: containerURL, stagingURL: stagingURL)
                }
                if let oldInfoData {
                    try? oldInfoData.write(to: infoURL, options: .atomic)
                }
                throw error
            }
        }
    }

    func createFreshEmptyContainer(
        folderUUID: String,
        containerName: String,
        containerURL: URL,
        targetBundleId: String,
        groupId: Int,
        donorDocsURL: URL?
    ) async throws {
        try await withContainerLock(containerUUID: folderUUID) {
            let fm = FileManager.default
            var createdDir = false
            do {
                try fm.createDirectory(at: containerURL, withIntermediateDirectories: true)
                createdDir = true

                let infoDict: [String: Any] = [
                    "appIdentifier": targetBundleId,
                    "name": containerName,
                    "keychainGroupId": groupId,
                    "isolateAppGroup": false,
                    "spoofIdentifierForVendor": false,
                ]
                let plistData = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
                try plistData.write(to: containerURL.appendingPathComponent("LCContainerInfo.plist"), options: .atomic)

                try fm.createDirectory(at: containerURL.appendingPathComponent("Library/Preferences", isDirectory: true), withIntermediateDirectories: true)
                try fm.createDirectory(at: containerURL.appendingPathComponent("tmp", isDirectory: true), withIntermediateDirectories: true)

                if let donorDocsURL {
                    try Self.cloneStaticAssets(fromDocs: donorDocsURL, toContainer: containerURL, bundleIdentifier: targetBundleId)
                }

                _ = try LCKeychainStore.shared.deleteForContainer(
                    groupId: groupId,
                    containerName: folderUUID,
                    isExclusive: true
                )
            } catch {
                if createdDir {
                    try? fm.removeItem(at: containerURL)
                }
                throw error
            }
        }
    }
}

final class LCMaterialService {
    static let shared = LCMaterialService()
    private let ioActor = LCMaterialIOActor()
    private init() {}

    @MainActor
    func findContainerAndApp(containerUUID: String) -> (LCAppModel, LCContainer)? {
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        for app in allApps {
            if let container = app.uiContainers.first(where: { $0.folderName == containerUUID }) {
                return (app, container)
            }
        }
        return nil
    }

    @MainActor
    func findAppModel(bundleIdentifier: String) -> LCAppModel? {
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        return allApps.first(where: { $0.bundleIdentifier == bundleIdentifier })
    }

    @MainActor
    func collectAllKnownDescriptors() -> [LCContainerGroupDescriptor] {
        var inMemory: [LCContainerGroupDescriptor] = []
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        for app in allApps {
            for container in app.uiContainers {
                container.reloadInfoPlist()
                inMemory.append(LCContainerGroupDescriptor(
                    folderName: container.folderName,
                    keychainGroupId: container.keychainGroupId
                ))
            }
        }
        return LCKeychainStore.collectContainerGroupDescriptors(additional: inMemory)
    }

    func exportContainerMaterial(containerUUID: String, requireStopped: Bool = true) async throws -> LCMaterialSnapshot {
        let context: (containerName: String, containerURL: URL, bundleId: String, appVersion: String, groupId: Int, descriptors: [LCContainerGroupDescriptor]) = try await MainActor.run {
            guard UIApplication.shared.isProtectedDataAvailable else {
                throw LCMaterialError.deviceLocked
            }
            guard let (appModel, container) = findContainerAndApp(containerUUID: containerUUID) else {
                throw LCMaterialError.containerNotFound(containerUUID)
            }
            if requireStopped && (MultitaskManager.isUsing(container: containerUUID) || LCSharedUtils.getContainerUsingLCScheme(withFolderName: containerUUID) != nil) {
                throw LCMaterialError.containerCurrentlyRunning(container.name)
            }
            container.reloadInfoPlist()
            let groupId = container.keychainGroupId
            guard groupId >= 0 && groupId < SharedModel.keychainAccessGroupCount else {
                throw LCMaterialError.invalidKeychainGroup(groupId)
            }
            return (
                container.name,
                container.containerURL,
                appModel.bundleIdentifier,
                appModel.version,
                groupId,
                collectAllKnownDescriptors()
            )
        }

        return try await ioActor.exportMaterial(
            containerUUID: containerUUID,
            containerName: context.containerName,
            containerURL: context.containerURL,
            bundleId: context.bundleId,
            appVersion: context.appVersion,
            groupId: context.groupId,
            knownDescriptors: context.descriptors
        )
    }

    func restoreKeychainArchive(
        lckcData: Data,
        prefsData: Data? = nil,
        createNewContainer: Bool,
        targetContainerUUID: String?,
        newContainerName: String?,
        incomingAccountId: String? = nil,
        expectedAppIdentifier: String? = nil,
        catalogSnapshot: [LCControlAccountCatalogItem] = [],
        allowHotSlotReuse: Bool = true,
        scrubIdentityBeforeImport: Bool = false
    ) async throws -> LCRestoreKeychainOutcome {
        let archive = try await ioActor.decodeArchive(lckcData)
        let targetBundleId: String = {
            if let archived = archive.appIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !archived.isEmpty {
                return archived
            }
            if let expected = expectedAppIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
                return expected
            }
            return LCGameRegistry.wos.bundleIdentifier
        }()
        let trimmedNewName = (newContainerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        enum RestorePlan {
            case createNew(
                appModel: LCAppModel,
                folderUUID: String,
                displayName: String,
                containerURL: URL,
                isShared: Bool,
                groupId: Int,
                donorDocsURL: URL?
            )
            case existingOrHotSlot(
                appModel: LCAppModel,
                container: LCContainer,
                groupId: Int,
                isExclusive: Bool,
                shouldScrubIdentity: Bool,
                didReuseHotSlot: Bool,
                evictedAccountId: String?,
                updatedName: String?,
                rotateIDFV: Bool,
                newIDFV: String?,
                isolateAppGroup: Bool
            )
        }

        let plan: RestorePlan = try await MainActor.run {
            guard UIApplication.shared.isProtectedDataAvailable else {
                throw LCMaterialError.deviceLocked
            }
            let knownDescriptors = collectAllKnownDescriptors()
            let store = LCControlBindingStore.shared

            if createNewContainer {
                guard let appModel = findAppModel(bundleIdentifier: targetBundleId) else {
                    throw LCMaterialError.appNotFound(targetBundleId)
                }

                let managedSlotCount = countManagedIsolatedContainers(
                    in: appModel,
                    store: store,
                    knownDescriptors: knownDescriptors
                )
                var chosenRecyclable: (container: LCContainer, oldAccountId: String)? = nil

                if allowHotSlotReuse && managedSlotCount >= store.hotSlotLimit {
                    chosenRecyclable = selectLRURecyclableSlot(
                        in: appModel,
                        incomingAccountId: incomingAccountId,
                        catalogSnapshot: catalogSnapshot,
                        store: store,
                        knownDescriptors: knownDescriptors
                    )
                }

                if let recycled = chosenRecyclable {
                    let gid = recycled.container.keychainGroupId
                    let rotateIDFV = recycled.container.spoofIdentifierForVendor
                    let newIDFV = rotateIDFV ? UUID().uuidString : nil
                    return .existingOrHotSlot(
                        appModel: appModel,
                        container: recycled.container,
                        groupId: gid,
                        isExclusive: true,
                        shouldScrubIdentity: true,
                        didReuseHotSlot: true,
                        evictedAccountId: recycled.oldAccountId,
                        updatedName: trimmedNewName.isEmpty ? nil : trimmedNewName,
                        rotateIDFV: rotateIDFV,
                        newIDFV: newIDFV,
                        isolateAppGroup: recycled.container.isolateAppGroup
                    )
                }

                if let allocatedGid = LCKeychainStore.shared.allocateUniqueGroupId(
                    preferred: archive.sourceGroupId,
                    knownDescriptors: knownDescriptors
                ) {
                    let folderUUID = UUID().uuidString
                    let displayName = trimmedNewName.isEmpty ? "CC-g\(allocatedGid)-\(folderUUID.prefix(4))" : trimmedNewName
                    let containerURL = appModel.uiIsShared
                        ? LCPath.lcGroupDataPath.appendingPathComponent(folderUUID)
                        : LCPath.dataPath.appendingPathComponent(folderUUID)
                    let donorDocsURL = appModel.uiContainers.first(where: {
                        $0.folderName != folderUUID && containerHasStaticGameAssets($0)
                    })?.containerURL.appendingPathComponent("Documents", isDirectory: true)

                    return .createNew(
                        appModel: appModel,
                        folderUUID: folderUUID,
                        displayName: displayName,
                        containerURL: containerURL,
                        isShared: appModel.uiIsShared,
                        groupId: allocatedGid,
                        donorDocsURL: donorDocsURL
                    )
                }

                if allowHotSlotReuse,
                   let recycled = selectLRURecyclableSlot(
                    in: appModel,
                    incomingAccountId: incomingAccountId,
                    catalogSnapshot: catalogSnapshot,
                    store: store,
                    knownDescriptors: knownDescriptors
                   ) {
                    let gid = recycled.container.keychainGroupId
                    let rotateIDFV = recycled.container.spoofIdentifierForVendor
                    let newIDFV = rotateIDFV ? UUID().uuidString : nil
                    return .existingOrHotSlot(
                        appModel: appModel,
                        container: recycled.container,
                        groupId: gid,
                        isExclusive: true,
                        shouldScrubIdentity: true,
                        didReuseHotSlot: true,
                        evictedAccountId: recycled.oldAccountId,
                        updatedName: trimmedNewName.isEmpty ? nil : trimmedNewName,
                        rotateIDFV: rotateIDFV,
                        newIDFV: newIDFV,
                        isolateAppGroup: recycled.container.isolateAppGroup
                    )
                }

                throw LCMaterialError.noFreeKeychainGroupAvailable
            } else {
                let uuid = (targetContainerUUID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !uuid.isEmpty, let (appModel, existing) = findContainerAndApp(containerUUID: uuid) else {
                    throw LCMaterialError.containerNotFound(uuid)
                }
                if MultitaskManager.isUsing(container: uuid) || LCSharedUtils.getContainerUsingLCScheme(withFolderName: uuid) != nil {
                    throw LCMaterialError.containerCurrentlyRunning(existing.name)
                }
                existing.reloadInfoPlist()
                let gid = existing.keychainGroupId
                let isExclusive = LCKeychainStore.shared.isGroupExclusive(
                    gid,
                    forContainer: uuid,
                    knownDescriptors: knownDescriptors
                )

                var shouldScrub = scrubIdentityBeforeImport
                var evicted: String? = nil
                if let existingBinding = store.binding(for: uuid),
                   let incoming = incomingAccountId, !incoming.isEmpty,
                   existingBinding.accountId != incoming {
                    shouldScrub = true
                    evicted = existingBinding.accountId
                }

                let rotateIDFV = existing.spoofIdentifierForVendor
                let newIDFV = (shouldScrub && rotateIDFV) ? UUID().uuidString : existing.spoofedIdentifier
                return .existingOrHotSlot(
                    appModel: appModel,
                    container: existing,
                    groupId: gid,
                    isExclusive: isExclusive,
                    shouldScrubIdentity: shouldScrub,
                    didReuseHotSlot: false,
                    evictedAccountId: evicted,
                    updatedName: trimmedNewName.isEmpty ? nil : trimmedNewName,
                    rotateIDFV: rotateIDFV,
                    newIDFV: newIDFV,
                    isolateAppGroup: existing.isolateAppGroup
                )
            }
        }

        switch plan {
        case .createNew(let appModel, let folderUUID, let displayName, let containerURL, let isShared, let groupId, let donorDocsURL):
            let report = try await ioActor.restoreIntoNewContainer(
                archive: archive,
                prefsData: prefsData,
                folderUUID: folderUUID,
                containerName: displayName,
                containerURL: containerURL,
                targetBundleId: targetBundleId,
                groupId: groupId,
                donorDocsURL: donorDocsURL,
                isExclusive: true
            )

            return await MainActor.run {
                let created = LCContainer(folderName: folderUUID, name: displayName, isShared: isShared)
                created.reloadInfoPlist()
                appModel.uiContainers.append(created)
                appModel.appInfo.containers = appModel.uiContainers
                appModel.uiSelectedContainer = created
                appModel.appInfo.dataUUID = folderUUID
                appModel.uiDefaultDataFolder = folderUUID
                appModel.appInfo.save()
                if !isShared && !DataManager.shared.model.appDataFolderNames.contains(folderUUID) {
                    DataManager.shared.model.appDataFolderNames.append(folderUUID)
                }
                LCControlBindingStore.shared.touchSlotUsed(folderUUID)

                return LCRestoreKeychainOutcome(
                    containerUUID: folderUUID,
                    containerName: displayName,
                    keychainGroupId: groupId,
                    added: report.added,
                    updated: report.updated,
                    failureCount: report.failureCount,
                    reusedHotSlot: false,
                    evictedAccountId: nil
                )
            }

        case .existingOrHotSlot(
            let appModel,
            let container,
            let groupId,
            let isExclusive,
            let shouldScrubIdentity,
            let didReuseHotSlot,
            let evictedAccountId,
            let updatedName,
            let rotateIDFV,
            let newIDFV,
            let isolateAppGroup
        ):
            let report = try await ioActor.restoreIntoExistingContainer(
                archive: archive,
                prefsData: prefsData,
                containerUUID: container.folderName,
                containerURL: container.containerURL,
                targetBundleId: targetBundleId,
                groupId: groupId,
                isExclusive: isExclusive,
                shouldScrubIdentity: shouldScrubIdentity,
                updatedContainerName: updatedName,
                rotateIDFV: rotateIDFV,
                newIDFV: newIDFV,
                isolateAppGroup: isolateAppGroup
            )

            return await MainActor.run {
                if shouldScrubIdentity {
                    if let updatedName, !updatedName.isEmpty {
                        container.name = updatedName
                    }
                    if rotateIDFV, let newIDFV {
                        container.spoofedIdentifier = newIDFV
                    }
                    container.reloadInfoPlist()
                    appModel.appInfo.containers = appModel.uiContainers
                }
                appModel.uiSelectedContainer = container
                appModel.appInfo.dataUUID = container.folderName
                appModel.uiDefaultDataFolder = container.folderName
                appModel.appInfo.save()
                LCControlBindingStore.shared.touchSlotUsed(container.folderName)

                return LCRestoreKeychainOutcome(
                    containerUUID: container.folderName,
                    containerName: container.name,
                    keychainGroupId: groupId,
                    added: report.added,
                    updated: report.updated,
                    failureCount: report.failureCount,
                    reusedHotSlot: didReuseHotSlot,
                    evictedAccountId: evictedAccountId
                )
            }
        }
    }

    @MainActor
    private func countManagedIsolatedContainers(
        in appModel: LCAppModel,
        store: LCControlBindingStore,
        knownDescriptors: [LCContainerGroupDescriptor]
    ) -> Int {
        var count = 0
        for container in appModel.uiContainers {
            container.reloadInfoPlist()
            guard LCKeychainStore.shared.isGroupExclusive(
                container.keychainGroupId,
                forContainer: container.folderName,
                knownDescriptors: knownDescriptors
            ) else { continue }
            if store.binding(for: container.folderName) != nil {
                count += 1
            }
        }
        return count
    }

    /// Selects the safest least-recently-used managed container slot passing all anti-data-loss guardrails:
    /// 1) Globally exclusive isolated group (>0) & stopped; 2) Managed controlled account (never unmanaged guest);
    /// 3) Not in offline pendingReleases queue; 4) Verified cloud backup exists & not holding active/orphaned phone lock.
    @MainActor
    private func selectLRURecyclableSlot(
        in appModel: LCAppModel,
        incomingAccountId: String?,
        catalogSnapshot: [LCControlAccountCatalogItem],
        store: LCControlBindingStore,
        knownDescriptors: [LCContainerGroupDescriptor]
    ) -> (container: LCContainer, oldAccountId: String)? {
        let pendingUUIDs = Set(store.snapshotPendingReleases().map { $0.containerUuid })
        let catalogByAccount = Dictionary(uniqueKeysWithValues: catalogSnapshot.map { ($0.accountId, $0) })

        var candidates: [(container: LCContainer, oldAccountId: String, lastUsed: TimeInterval, hasStaticAssets: Bool)] = []
        for container in appModel.uiContainers {
            container.reloadInfoPlist()
            guard LCKeychainStore.shared.isGroupExclusive(
                container.keychainGroupId,
                forContainer: container.folderName,
                knownDescriptors: knownDescriptors
            ) else { continue }
            guard !MultitaskManager.isUsing(container: container.folderName),
                  LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) == nil else { continue }
            guard !pendingUUIDs.contains(container.folderName) else { continue }
            guard let binding = store.binding(for: container.folderName), !binding.accountId.isEmpty else { continue }
            if let incoming = incomingAccountId, !incoming.isEmpty, binding.accountId == incoming { continue }
            if binding.sceneState == LCControlSceneState.phoneActive.rawValue ||
                binding.sceneState == LCControlSceneState.phoneOrphaned.rawValue {
                continue
            }

            guard let cat = catalogByAccount[binding.accountId] else { continue }
            guard let cloudBackupId = cat.currentBackupId, cloudBackupId > 0 else { continue }
            if cat.sceneState == LCControlSceneState.phoneActive.rawValue ||
                cat.sceneState == LCControlSceneState.phoneOrphaned.rawValue {
                continue
            }
            if let localSynced = cat.thisDeviceSyncedBackupId, localSynced > cloudBackupId {
                continue
            }

            let hasAssets = containerHasStaticGameAssets(container)
            let lastUsed = store.slotLastUsedTimestamp(for: container.folderName)
            candidates.append((container, binding.accountId, lastUsed, hasAssets))
        }

        candidates.sort { lhs, rhs in
            if lhs.lastUsed != rhs.lastUsed {
                return lhs.lastUsed < rhs.lastUsed
            }
            if lhs.hasStaticAssets != rhs.hasStaticAssets {
                return lhs.hasStaticAssets && !rhs.hasStaticAssets
            }
            return lhs.container.folderName < rhs.container.folderName
        }

        guard let best = candidates.first else { return nil }
        return (best.container, best.oldAccountId)
    }

    private func containerHasStaticGameAssets(_ container: LCContainer) -> Bool {
        let dataDir = container.containerURL.appendingPathComponent("Documents/data", isDirectory: true)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dataDir.path, isDirectory: &isDir) && isDir.boolValue
    }

    func readGameProfile(containerURL: URL, bundleIdentifier: String) async -> LCLocalGamePrefsProfile? {
        await ioActor.readGameProfile(containerURL: containerURL, bundleIdentifier: bundleIdentifier)
    }

    func prepareEmptyContainerForNewAccount(
        for appModel: LCAppModel
    ) async throws -> (containerUUID: String, containerName: String, keychainGroupId: Int) {
        let snapshot: (
            bundleId: String,
            isShared: Bool,
            knownDescriptors: [LCContainerGroupDescriptor],
            candidates: [(folderName: String, name: String, url: URL, groupId: Int, rotateIDFV: Bool, isolateAppGroup: Bool, hasAssets: Bool)],
            donorDocsURL: URL?
        ) = try await MainActor.run {
            guard UIApplication.shared.isProtectedDataAvailable else {
                throw LCMaterialError.deviceLocked
            }
            let store = LCControlBindingStore.shared
            let pendingUUIDs = Set(store.snapshotPendingReleases().map { $0.containerUuid })
            let knownDescriptors = collectAllKnownDescriptors()
            let bundleId = appModel.bundleIdentifier

            var candidates: [(folderName: String, name: String, url: URL, groupId: Int, rotateIDFV: Bool, isolateAppGroup: Bool, hasAssets: Bool)] = []
            for container in appModel.uiContainers {
                container.reloadInfoPlist()
                let gid = container.keychainGroupId
                guard LCKeychainStore.shared.isGroupExclusive(
                    gid,
                    forContainer: container.folderName,
                    knownDescriptors: knownDescriptors
                ) else { continue }
                guard store.binding(for: container.folderName) == nil else { continue }
                guard !pendingUUIDs.contains(container.folderName) else { continue }
                guard !MultitaskManager.isUsing(container: container.folderName),
                      LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) == nil else { continue }
                candidates.append((
                    folderName: container.folderName,
                    name: container.name,
                    url: container.containerURL,
                    groupId: gid,
                    rotateIDFV: container.spoofIdentifierForVendor,
                    isolateAppGroup: container.isolateAppGroup,
                    hasAssets: containerHasStaticGameAssets(container)
                ))
            }

            let donorDocsURL = appModel.uiContainers.first(where: { containerHasStaticGameAssets($0) })?
                .containerURL.appendingPathComponent("Documents", isDirectory: true)
            return (bundleId, appModel.uiIsShared, knownDescriptors, candidates, donorDocsURL)
        }

        if let reusableUUID = await ioActor.findFirstEmptyCandidate(
            candidates: snapshot.candidates.map { ($0.folderName, $0.url, $0.hasAssets) },
            bundleIdentifier: snapshot.bundleId
        ),
           let picked = snapshot.candidates.first(where: { $0.folderName == reusableUUID }) {
            let newIDFV = picked.rotateIDFV ? UUID().uuidString : nil
            let donorURL: URL? = (snapshot.donorDocsURL?.deletingLastPathComponent().path == picked.url.path) ? nil : snapshot.donorDocsURL
            try await ioActor.scrubAndPrepareUnusedContainer(
                containerURL: picked.url,
                containerUUID: picked.folderName,
                targetBundleId: snapshot.bundleId,
                groupId: picked.groupId,
                donorDocsURL: donorURL,
                rotateIDFV: picked.rotateIDFV,
                newIDFV: newIDFV,
                isolateAppGroup: picked.isolateAppGroup,
                updatedName: nil
            )

            return await MainActor.run {
                if let container = appModel.uiContainers.first(where: { $0.folderName == picked.folderName }) {
                    if picked.rotateIDFV, let newIDFV {
                        container.spoofedIdentifier = newIDFV
                    }
                    container.reloadInfoPlist()
                    appModel.uiSelectedContainer = container
                    appModel.appInfo.dataUUID = container.folderName
                    appModel.uiDefaultDataFolder = container.folderName
                    appModel.appInfo.save()
                    return (container.folderName, container.name, picked.groupId)
                }
                return (picked.folderName, picked.name, picked.groupId)
            }
        }

        guard let allocatedGid = LCKeychainStore.shared.allocateUniqueGroupId(knownDescriptors: snapshot.knownDescriptors) else {
            throw LCMaterialError.noFreeKeychainGroupAvailable
        }
        let folderUUID = UUID().uuidString
        let displayName = "NewAcc-g\(allocatedGid)-\(folderUUID.prefix(4))"
        let containerURL = snapshot.isShared
            ? LCPath.lcGroupDataPath.appendingPathComponent(folderUUID)
            : LCPath.dataPath.appendingPathComponent(folderUUID)

        try await ioActor.createFreshEmptyContainer(
            folderUUID: folderUUID,
            containerName: displayName,
            containerURL: containerURL,
            targetBundleId: snapshot.bundleId,
            groupId: allocatedGid,
            donorDocsURL: snapshot.donorDocsURL
        )

        return await MainActor.run {
            let created = LCContainer(folderName: folderUUID, name: displayName, isShared: snapshot.isShared)
            created.reloadInfoPlist()
            appModel.uiContainers.append(created)
            appModel.appInfo.containers = appModel.uiContainers
            appModel.uiSelectedContainer = created
            appModel.appInfo.dataUUID = folderUUID
            appModel.uiDefaultDataFolder = folderUUID
            appModel.appInfo.save()
            if !snapshot.isShared && !DataManager.shared.model.appDataFolderNames.contains(folderUUID) {
                DataManager.shared.model.appDataFolderNames.append(folderUUID)
            }
            return (folderUUID, displayName, allocatedGid)
        }
    }

    func resetUnusedNewAccountContainer(containerUUID: String, appModel: LCAppModel) async throws {
        let context: (container: LCContainer, bundleId: String, groupId: Int, isExclusive: Bool, rotateIDFV: Bool, isolateAppGroup: Bool)? = try await MainActor.run {
            guard UIApplication.shared.isProtectedDataAvailable else {
                throw LCMaterialError.deviceLocked
            }
            guard let container = appModel.uiContainers.first(where: { $0.folderName == containerUUID }) else {
                return nil
            }
            if MultitaskManager.isUsing(container: containerUUID) || LCSharedUtils.getContainerUsingLCScheme(withFolderName: containerUUID) != nil {
                throw LCMaterialError.containerCurrentlyRunning(container.name)
            }
            container.reloadInfoPlist()
            let descriptors = collectAllKnownDescriptors()
            let gid = container.keychainGroupId
            let isExclusive = LCKeychainStore.shared.isGroupExclusive(
                gid,
                forContainer: containerUUID,
                knownDescriptors: descriptors
            )
            return (container, appModel.bundleIdentifier, gid, isExclusive, container.spoofIdentifierForVendor, container.isolateAppGroup)
        }
        guard let context else { return }

        if context.isExclusive {
            let newIDFV = context.rotateIDFV ? UUID().uuidString : nil
            try await ioActor.scrubAndPrepareUnusedContainer(
                containerURL: context.container.containerURL,
                containerUUID: containerUUID,
                targetBundleId: context.bundleId,
                groupId: context.groupId,
                donorDocsURL: nil,
                rotateIDFV: context.rotateIDFV,
                newIDFV: newIDFV,
                isolateAppGroup: context.isolateAppGroup,
                updatedName: nil
            )
            await MainActor.run {
                if context.rotateIDFV, let newIDFV {
                    context.container.spoofedIdentifier = newIDFV
                }
                context.container.reloadInfoPlist()
            }
        }
    }
}
