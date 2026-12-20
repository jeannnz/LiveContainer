//
//  LCWOSNewAccountManager.swift
//  LiveContainerSwiftUI
//
//  Manages isolated new-account creation flows from the Apps tab for every managed game
//  (Whiteout Survival & Kingshot): prepares an isolated empty container keeping static hot-update
//  assets, persists per-game session state across app termination, refreshes local game profiles,
//  and uploads new accounts to Control Center.
//

import Combine
import Foundation
import UIKit

struct LCWOSNewAccountSession: Codable, Equatable {
    var containerUUID: String
    var containerName: String
    var keychainGroupId: Int
    var createdAtUnix: Int64
    var bundleIdentifier: String? = nil

    var resolvedBundleIdentifier: String {
        if let bid = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty {
            return bid
        }
        return LCGameRegistry.wos.bundleIdentifier
    }
}

@MainActor
final class LCWOSNewAccountManager: ObservableObject {
    static let shared = LCWOSNewAccountManager()
    nonisolated static let wosBundleIdentifier = LCGameRegistry.wos.bundleIdentifier

    @Published private(set) var sessionsByBundle: [String: LCWOSNewAccountSession] = [:]
    @Published private(set) var profilesByBundle: [String: LCLocalGamePrefsProfile] = [:]
    @Published private(set) var preparingBundles: Set<String> = []
    @Published private(set) var uploadingBundles: Set<String> = []
    @Published private(set) var refreshingBundles: Set<String> = []
    @Published private(set) var runningBundles: Set<String> = []
    @Published var errorMessage: String? = nil
    @Published var successMessage: String? = nil

    private let bindingStore = LCControlBindingStore.shared
    private var cancellables = Set<AnyCancellable>()

    private var sessionsFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("managed_new_account_sessions.json")
    }

    private var legacySessionFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("wos_new_account_session.json")
    }

    private init() {
        loadSessionsFromDisk()
        setupObservers()
    }

    // MARK: - Per-Game Query Helpers

    func session(for bundleIdentifier: String) -> LCWOSNewAccountSession? {
        sessionsByBundle[bundleIdentifier]
    }

    func profile(for bundleIdentifier: String) -> LCLocalGamePrefsProfile? {
        profilesByBundle[bundleIdentifier]
    }

    func isPreparing(for bundleIdentifier: String) -> Bool {
        preparingBundles.contains(bundleIdentifier)
    }

    func isUploading(for bundleIdentifier: String) -> Bool {
        uploadingBundles.contains(bundleIdentifier)
    }

    func isRefreshingProfile(for bundleIdentifier: String) -> Bool {
        refreshingBundles.contains(bundleIdentifier)
    }

    func isRunning(for bundleIdentifier: String) -> Bool {
        runningBundles.contains(bundleIdentifier)
    }

    private func setupObservers() {
        NotificationCenter.default.publisher(for: .lcMultitaskContainerDidStart)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self,
                      let uuid = note.userInfo?["containerUUID"] as? String else { return }
                for (bid, session) in self.sessionsByBundle where session.containerUUID == uuid {
                    self.runningBundles.insert(bid)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .lcMultitaskContainerDidExit)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self,
                      let uuid = note.userInfo?["containerUUID"] as? String else { return }
                let matchedBids = self.sessionsByBundle.compactMap { (bid, session) in
                    session.containerUUID == uuid ? bid : nil
                }
                guard !matchedBids.isEmpty else { return }
                for bid in matchedBids {
                    self.runningBundles.remove(bid)
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    for bid in matchedBids {
                        await self?.refreshActiveProfile(for: bid)
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for bid in Array(self.sessionsByBundle.keys) {
                        await self.refreshActiveProfile(for: bid)
                    }
                }
            }
            .store(in: &cancellables)

        bindingStore.$bindingsByContainer
            .receive(on: RunLoop.main)
            .sink { [weak self] bindings in
                guard let self else { return }
                for (bid, session) in self.sessionsByBundle {
                    if bindings[session.containerUUID] != nil {
                        self.clearSession(for: bid)
                    }
                }
            }
            .store(in: &cancellables)
    }

    func restoreOrDetectSession(for appModel: LCAppModel?) {
        guard let appModel else { return }
        let bundleId = appModel.bundleIdentifier
        if let current = sessionsByBundle[bundleId] {
            let existsInApp = appModel.uiContainers.contains(where: { $0.folderName == current.containerUUID })
            let alreadyBound = bindingStore.binding(for: current.containerUUID) != nil
            if !existsInApp || alreadyBound {
                clearSession(for: bundleId)
            } else {
                updateRunningFlag(for: current.containerUUID, bundleIdentifier: bundleId)
                Task { await refreshProfile(for: appModel) }
                return
            }
        }

        // Fallback detection if the app was killed before session recovery or left a NewAcc-g* container active/populated.
        let descriptors = LCMaterialService.shared.collectAllKnownDescriptors()
        let candidates = appModel.uiContainers.filter { container in
            container.reloadInfoPlist()
            guard container.name.hasPrefix("NewAcc-g") else { return false }
            guard bindingStore.binding(for: container.folderName) == nil else { return false }
            return LCKeychainStore.shared.isGroupExclusive(
                container.keychainGroupId,
                forContainer: container.folderName,
                knownDescriptors: descriptors
            )
        }
        guard !candidates.isEmpty else { return }

        let snapshot = candidates.map { c in
            (
                uuid: c.folderName,
                name: c.name,
                gid: c.keychainGroupId,
                url: c.containerURL,
                running: isContainerRunning(c.folderName)
            )
        }

        Task { [weak self] in
            guard let self else { return }
            var matched: (uuid: String, name: String, gid: Int, prof: LCLocalGamePrefsProfile?, running: Bool)? = nil
            for item in snapshot {
                let prof = await LCMaterialService.shared.readGameProfile(
                    containerURL: item.url,
                    bundleIdentifier: bundleId
                )
                if item.running || prof?.hasValidGameAccount == true {
                    matched = (item.uuid, item.name, item.gid, prof, item.running)
                    break
                }
            }
            guard let matched, self.sessionsByBundle[bundleId] == nil else { return }
            guard self.bindingStore.binding(for: matched.uuid) == nil else { return }
            let restored = LCWOSNewAccountSession(
                containerUUID: matched.uuid,
                containerName: matched.name,
                keychainGroupId: matched.gid,
                createdAtUnix: Int64(Date().timeIntervalSince1970),
                bundleIdentifier: bundleId
            )
            self.setSession(restored, for: bundleId)
            if let prof = matched.prof {
                self.profilesByBundle[bundleId] = prof
            }
            if matched.running {
                self.runningBundles.insert(bundleId)
            } else {
                self.runningBundles.remove(bundleId)
            }
        }
    }

    func startCreateNewAccount(for appModel: LCAppModel) async {
        let bundleId = appModel.bundleIdentifier
        guard !preparingBundles.contains(bundleId), !uploadingBundles.contains(bundleId) else { return }
        guard await ensureAppUnlocked(appModel) else { return }

        preparingBundles.insert(bundleId)
        defer { preparingBundles.remove(bundleId) }

        do {
            let prepared = try await LCMaterialService.shared.prepareEmptyContainerForNewAccount(for: appModel)
            let session = LCWOSNewAccountSession(
                containerUUID: prepared.containerUUID,
                containerName: prepared.containerName,
                keychainGroupId: prepared.keychainGroupId,
                createdAtUnix: Int64(Date().timeIntervalSince1970),
                bundleIdentifier: bundleId
            )
            // Persist BEFORE launching the game so single-process / crash exits restore into the expanded panel.
            setSession(session, for: bundleId)
            profilesByBundle.removeValue(forKey: bundleId)
            try await launchContainer(appModel: appModel, containerUUID: prepared.containerUUID)
            updateRunningFlag(for: prepared.containerUUID, bundleIdentifier: bundleId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func reopenSessionGame(for appModel: LCAppModel) async {
        let bundleId = appModel.bundleIdentifier
        guard let session = sessionsByBundle[bundleId],
              !preparingBundles.contains(bundleId),
              !uploadingBundles.contains(bundleId) else { return }
        guard await ensureAppUnlocked(appModel) else { return }

        if #available(iOS 16.0, *), MultitaskManager.isUsing(container: session.containerUUID) {
            var found = false
            if #available(iOS 16.1, *) {
                found = MultitaskWindowManager.openExistingAppWindow(dataUUID: session.containerUUID)
            }
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: session.containerUUID)
            }
            if found {
                runningBundles.insert(bundleId)
                return
            }
        }

        do {
            try await launchContainer(appModel: appModel, containerUUID: session.containerUUID)
            updateRunningFlag(for: session.containerUUID, bundleIdentifier: bundleId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshProfile(for appModel: LCAppModel) async {
        let bundleId = appModel.bundleIdentifier
        guard let session = sessionsByBundle[bundleId] else { return }
        guard let container = appModel.uiContainers.first(where: { $0.folderName == session.containerUUID }) else {
            clearSession(for: bundleId)
            return
        }
        updateRunningFlag(for: session.containerUUID, bundleIdentifier: bundleId)
        refreshingBundles.insert(bundleId)
        defer { refreshingBundles.remove(bundleId) }

        let prof = await LCMaterialService.shared.readGameProfile(
            containerURL: container.containerURL,
            bundleIdentifier: bundleId
        )
        if sessionsByBundle[bundleId]?.containerUUID == session.containerUUID {
            if let prof {
                profilesByBundle[bundleId] = prof
            } else {
                profilesByBundle.removeValue(forKey: bundleId)
            }
        }
    }

    func refreshActiveProfile(for bundleIdentifier: String = LCGameRegistry.wos.bundleIdentifier) async {
        guard let appModel = LCMaterialService.shared.findAppModel(bundleIdentifier: bundleIdentifier) else {
            return
        }
        await refreshProfile(for: appModel)
    }

    func uploadActiveAccount(for appModel: LCAppModel, customLabel: String?) async {
        let bundleId = appModel.bundleIdentifier
        guard let session = sessionsByBundle[bundleId], !uploadingBundles.contains(bundleId) else { return }
        guard bindingStore.isConfigured else {
            errorMessage = "lc.accounts.error.notConfigured".loc
            return
        }
        guard await ensureAppUnlocked(appModel) else { return }

        uploadingBundles.insert(bundleId)
        defer { uploadingBundles.remove(bundleId) }

        if MultitaskManager.isUsing(container: session.containerUUID) {
            let stopped = await MultitaskManager.terminateContainer(session.containerUUID, graceSeconds: 0.5)
            guard stopped else {
                errorMessage = "lc.control.error.stopTimeout".loc
                return
            }
            runningBundles.remove(bundleId)
            // Allow cfprefsd and Keychain daemon 500ms to flush writes after child exit.
            try? await Task.sleep(nanoseconds: 500_000_000)
        } else if LCSharedUtils.getContainerUsingLCScheme(withFolderName: session.containerUUID) != nil {
            errorMessage = "lc.wos.newAccount.runningInOtherLC".loc
            return
        }

        await refreshProfile(for: appModel)
        let currentProfile = profilesByBundle[bundleId]

        let trimmed = (customLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLabel: String
        if !trimmed.isEmpty {
            effectiveLabel = trimmed
        } else if let uid = currentProfile?.uid, uid > 0 {
            if let kid = currentProfile?.kingdomId, kid > 0 {
                effectiveLabel = "#\(kid) UID \(uid)"
            } else {
                effectiveLabel = "UID \(uid)"
            }
        } else if let kid = currentProfile?.kingdomId, kid > 0 {
            effectiveLabel = "#\(kid)"
        } else {
            effectiveLabel = session.containerName
        }

        do {
            let backupId = try await LCControlAgent.shared.registerLocalContainerToPool(
                containerUUID: session.containerUUID,
                customLabel: effectiveLabel
            )
            clearSession(for: bundleId)
            successMessage = "lc.wos.newAccount.uploadSuccess %lld".localizeWithFormat(backupId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func discardActiveSession(for appModel: LCAppModel) async {
        let bundleId = appModel.bundleIdentifier
        guard let session = sessionsByBundle[bundleId], !uploadingBundles.contains(bundleId) else { return }
        if MultitaskManager.isUsing(container: session.containerUUID) {
            let stopped = await MultitaskManager.terminateContainer(session.containerUUID, graceSeconds: 0.5)
            guard stopped else {
                errorMessage = "lc.control.error.stopTimeout".loc
                return
            }
            runningBundles.remove(bundleId)
            try? await Task.sleep(nanoseconds: 300_000_000)
        } else if LCSharedUtils.getContainerUsingLCScheme(withFolderName: session.containerUUID) != nil {
            errorMessage = "lc.wos.newAccount.runningInOtherLC".loc
            return
        }

        do {
            try await LCMaterialService.shared.resetUnusedNewAccountContainer(
                containerUUID: session.containerUUID,
                appModel: appModel
            )
            clearSession(for: bundleId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Private Helpers

    private func ensureAppUnlocked(_ appModel: LCAppModel) async -> Bool {
        if (appModel.appInfo.isLocked || appModel.appInfo.isHidden) && !DataManager.shared.model.isHiddenAppUnlocked {
            do {
                return try await LCUtils.authenticateUser()
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        return true
    }

    private func launchContainer(appModel: LCAppModel, containerUUID: String) async throws {
        if LCUtils.liveProcessBundleIdentifier() != nil {
            UserDefaults.standard.set(true, forKey: "LCTransientLaunchMaximized")
            try await appModel.runApp(multitask: true, containerFolderName: containerUUID)
        } else {
            try await appModel.runApp(multitask: nil, containerFolderName: containerUUID)
        }
    }

    private func isContainerRunning(_ containerUUID: String) -> Bool {
        MultitaskManager.isUsing(container: containerUUID) ||
            LCSharedUtils.getContainerUsingLCScheme(withFolderName: containerUUID) != nil
    }

    private func updateRunningFlag(for containerUUID: String, bundleIdentifier: String) {
        if isContainerRunning(containerUUID) {
            runningBundles.insert(bundleIdentifier)
        } else {
            runningBundles.remove(bundleIdentifier)
        }
    }

    private func setSession(_ session: LCWOSNewAccountSession, for bundleIdentifier: String) {
        var copy = session
        copy.bundleIdentifier = bundleIdentifier
        sessionsByBundle[bundleIdentifier] = copy
        saveSessionsToDisk()
    }

    private func clearSession(for bundleIdentifier: String) {
        let clearedUUID = sessionsByBundle.removeValue(forKey: bundleIdentifier)?.containerUUID
        profilesByBundle.removeValue(forKey: bundleIdentifier)
        runningBundles.remove(bundleIdentifier)
        saveSessionsToDisk()
        if let clearedUUID,
           LCGameRegistry.profile(forBundleIdentifier: bundleIdentifier)?.supportsGiftRedeem == true {
            LCWOSGiftRedeemController.shared.clearRecord(for: clearedUUID)
        }
    }

    private func loadSessionsFromDisk() {
        if let data = try? Data(contentsOf: sessionsFileURL),
           let decoded = try? JSONDecoder().decode([String: LCWOSNewAccountSession].self, from: data) {
            var normalized: [String: LCWOSNewAccountSession] = [:]
            for (key, var s) in decoded {
                let bid = s.bundleIdentifier?.isEmpty == false ? s.bundleIdentifier! : key
                s.bundleIdentifier = bid
                normalized[bid] = s
                if isContainerRunning(s.containerUUID) {
                    runningBundles.insert(bid)
                }
            }
            sessionsByBundle = normalized
            return
        }

        // Migrate legacy single-game WOS session file transparently.
        if let data = try? Data(contentsOf: legacySessionFileURL),
           var decoded = try? JSONDecoder().decode(LCWOSNewAccountSession.self, from: data) {
            let bid = decoded.resolvedBundleIdentifier
            decoded.bundleIdentifier = bid
            sessionsByBundle = [bid: decoded]
            if isContainerRunning(decoded.containerUUID) {
                runningBundles.insert(bid)
            }
            saveSessionsToDisk()
            try? FileManager.default.removeItem(at: legacySessionFileURL)
        }
    }

    private func saveSessionsToDisk() {
        let dir = sessionsFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if sessionsByBundle.isEmpty {
            try? FileManager.default.removeItem(at: sessionsFileURL)
            return
        }
        if let data = try? JSONEncoder().encode(sessionsByBundle) {
            try? data.write(to: sessionsFileURL, options: .atomic)
        }
    }
}
