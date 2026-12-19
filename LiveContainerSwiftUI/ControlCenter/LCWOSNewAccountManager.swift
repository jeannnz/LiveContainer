//
//  LCWOSNewAccountManager.swift
//  LiveContainerSwiftUI
//
//  Manages the dedicated WOS ("com.gof.global") new-account creation flow from the Apps tab:
//  prepares an isolated empty container keeping static hot-update assets, persists session state
//  across app termination, refreshes local game profile, and uploads to Control Center.
//

import Combine
import Foundation
import UIKit

struct LCWOSNewAccountSession: Codable, Equatable {
    var containerUUID: String
    var containerName: String
    var keychainGroupId: Int
    var createdAtUnix: Int64
}

@MainActor
final class LCWOSNewAccountManager: ObservableObject {
    static let shared = LCWOSNewAccountManager()
    nonisolated static let wosBundleIdentifier = "com.gof.global"

    @Published private(set) var activeSession: LCWOSNewAccountSession? = nil
    @Published private(set) var profile: LCLocalGamePrefsProfile? = nil
    @Published private(set) var isPreparing: Bool = false
    @Published private(set) var isUploading: Bool = false
    @Published private(set) var isRefreshingProfile: Bool = false
    @Published private(set) var isRunning: Bool = false
    @Published var errorMessage: String? = nil
    @Published var successMessage: String? = nil

    private let bindingStore = LCControlBindingStore.shared
    private var cancellables = Set<AnyCancellable>()

    private var sessionFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("wos_new_account_session.json")
    }

    private init() {
        loadSessionFromDisk()
        setupObservers()
    }

    private func setupObservers() {
        NotificationCenter.default.publisher(for: .lcMultitaskContainerDidStart)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self,
                      let uuid = note.userInfo?["containerUUID"] as? String,
                      uuid == self.activeSession?.containerUUID else { return }
                self.isRunning = true
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .lcMultitaskContainerDidExit)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self,
                      let uuid = note.userInfo?["containerUUID"] as? String,
                      uuid == self.activeSession?.containerUUID else { return }
                self.isRunning = false
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await self?.refreshActiveProfile()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.refreshActiveProfile()
                }
            }
            .store(in: &cancellables)

        bindingStore.$bindingsByContainer
            .receive(on: RunLoop.main)
            .sink { [weak self] bindings in
                guard let self, let session = self.activeSession else { return }
                if bindings[session.containerUUID] != nil {
                    self.clearSession()
                }
            }
            .store(in: &cancellables)
    }

    func restoreOrDetectSession(for wosApp: LCAppModel?) {
        guard let wosApp else { return }
        if let current = activeSession {
            let existsInApp = wosApp.uiContainers.contains(where: { $0.folderName == current.containerUUID })
            let alreadyBound = bindingStore.binding(for: current.containerUUID) != nil
            if !existsInApp || alreadyBound {
                clearSession()
            } else {
                updateRunningFlag(for: current.containerUUID)
                Task { await refreshProfile(for: wosApp) }
                return
            }
        }

        // Fallback detection if the app was killed before session recovery or left a NewAcc-g* container active/populated.
        let descriptors = LCMaterialService.shared.collectAllKnownDescriptors()
        let candidates = wosApp.uiContainers.filter { container in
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
                    bundleIdentifier: Self.wosBundleIdentifier
                )
                if item.running || prof?.hasValidGameAccount == true {
                    matched = (item.uuid, item.name, item.gid, prof, item.running)
                    break
                }
            }
            guard let matched, self.activeSession == nil else { return }
            guard self.bindingStore.binding(for: matched.uuid) == nil else { return }
            let restored = LCWOSNewAccountSession(
                containerUUID: matched.uuid,
                containerName: matched.name,
                keychainGroupId: matched.gid,
                createdAtUnix: Int64(Date().timeIntervalSince1970)
            )
            self.setSession(restored)
            self.profile = matched.prof
            self.isRunning = matched.running
        }
    }

    func startCreateNewAccount(for wosApp: LCAppModel) async {
        guard !isPreparing, !isUploading else { return }
        guard await ensureAppUnlocked(wosApp) else { return }

        isPreparing = true
        defer { isPreparing = false }

        do {
            let prepared = try await LCMaterialService.shared.prepareEmptyContainerForNewAccount(for: wosApp)
            let session = LCWOSNewAccountSession(
                containerUUID: prepared.containerUUID,
                containerName: prepared.containerName,
                keychainGroupId: prepared.keychainGroupId,
                createdAtUnix: Int64(Date().timeIntervalSince1970)
            )
            // Persist BEFORE launching the game so single-process / crash exits restore into the expanded panel.
            setSession(session)
            profile = nil
            try await launchContainer(wosApp: wosApp, containerUUID: prepared.containerUUID)
            updateRunningFlag(for: prepared.containerUUID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func reopenSessionGame(for wosApp: LCAppModel) async {
        guard let session = activeSession, !isPreparing, !isUploading else { return }
        guard await ensureAppUnlocked(wosApp) else { return }

        if #available(iOS 16.0, *), MultitaskManager.isUsing(container: session.containerUUID) {
            var found = false
            if #available(iOS 16.1, *) {
                found = MultitaskWindowManager.openExistingAppWindow(dataUUID: session.containerUUID)
            }
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: session.containerUUID)
            }
            if found {
                isRunning = true
                return
            }
        }

        do {
            try await launchContainer(wosApp: wosApp, containerUUID: session.containerUUID)
            updateRunningFlag(for: session.containerUUID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshProfile(for wosApp: LCAppModel) async {
        guard let session = activeSession else { return }
        guard let container = wosApp.uiContainers.first(where: { $0.folderName == session.containerUUID }) else {
            clearSession()
            return
        }
        updateRunningFlag(for: session.containerUUID)
        isRefreshingProfile = true
        defer { isRefreshingProfile = false }

        let prof = await LCMaterialService.shared.readGameProfile(
            containerURL: container.containerURL,
            bundleIdentifier: wosApp.bundleIdentifier
        )
        if activeSession?.containerUUID == session.containerUUID {
            profile = prof
        }
    }

    func refreshActiveProfile() async {
        guard let wosApp = LCMaterialService.shared.findAppModel(bundleIdentifier: Self.wosBundleIdentifier) else {
            return
        }
        await refreshProfile(for: wosApp)
    }

    func uploadActiveAccount(for wosApp: LCAppModel, customLabel: String?) async {
        guard let session = activeSession, !isUploading else { return }
        guard bindingStore.isConfigured else {
            errorMessage = "lc.accounts.error.notConfigured".loc
            return
        }
        guard await ensureAppUnlocked(wosApp) else { return }

        isUploading = true
        defer { isUploading = false }

        if MultitaskManager.isUsing(container: session.containerUUID) {
            let stopped = await MultitaskManager.terminateContainer(session.containerUUID, graceSeconds: 0.5)
            guard stopped else {
                errorMessage = "lc.control.error.stopTimeout".loc
                return
            }
            isRunning = false
            // Allow cfprefsd and Keychain daemon 500ms to flush writes after child exit.
            try? await Task.sleep(nanoseconds: 500_000_000)
        } else if LCSharedUtils.getContainerUsingLCScheme(withFolderName: session.containerUUID) != nil {
            errorMessage = "lc.wos.newAccount.runningInOtherLC".loc
            return
        }

        await refreshProfile(for: wosApp)

        let trimmed = (customLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLabel: String
        if !trimmed.isEmpty {
            effectiveLabel = trimmed
        } else if let uid = profile?.uid, uid > 0 {
            if let kid = profile?.kingdomId, kid > 0 {
                effectiveLabel = "#\(kid) UID \(uid)"
            } else {
                effectiveLabel = "UID \(uid)"
            }
        } else if let kid = profile?.kingdomId, kid > 0 {
            effectiveLabel = "#\(kid)"
        } else {
            effectiveLabel = session.containerName
        }

        do {
            let backupId = try await LCControlAgent.shared.registerLocalContainerToPool(
                containerUUID: session.containerUUID,
                customLabel: effectiveLabel
            )
            clearSession()
            successMessage = "lc.wos.newAccount.uploadSuccess %lld".localizeWithFormat(backupId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func discardActiveSession(for wosApp: LCAppModel) async {
        guard let session = activeSession, !isUploading else { return }
        if MultitaskManager.isUsing(container: session.containerUUID) {
            let stopped = await MultitaskManager.terminateContainer(session.containerUUID, graceSeconds: 0.5)
            guard stopped else {
                errorMessage = "lc.control.error.stopTimeout".loc
                return
            }
            isRunning = false
            try? await Task.sleep(nanoseconds: 300_000_000)
        } else if LCSharedUtils.getContainerUsingLCScheme(withFolderName: session.containerUUID) != nil {
            errorMessage = "lc.wos.newAccount.runningInOtherLC".loc
            return
        }

        do {
            try await LCMaterialService.shared.resetUnusedNewAccountContainer(
                containerUUID: session.containerUUID,
                appModel: wosApp
            )
            clearSession()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Private Helpers

    private func ensureAppUnlocked(_ wosApp: LCAppModel) async -> Bool {
        if (wosApp.appInfo.isLocked || wosApp.appInfo.isHidden) && !DataManager.shared.model.isHiddenAppUnlocked {
            do {
                return try await LCUtils.authenticateUser()
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        return true
    }

    private func launchContainer(wosApp: LCAppModel, containerUUID: String) async throws {
        if LCUtils.liveProcessBundleIdentifier() != nil {
            UserDefaults.standard.set(true, forKey: "LCTransientLaunchMaximized")
            try await wosApp.runApp(multitask: true, containerFolderName: containerUUID)
        } else {
            try await wosApp.runApp(multitask: nil, containerFolderName: containerUUID)
        }
    }

    private func isContainerRunning(_ containerUUID: String) -> Bool {
        MultitaskManager.isUsing(container: containerUUID) ||
            LCSharedUtils.getContainerUsingLCScheme(withFolderName: containerUUID) != nil
    }

    private func updateRunningFlag(for containerUUID: String) {
        isRunning = isContainerRunning(containerUUID)
    }

    private func setSession(_ session: LCWOSNewAccountSession) {
        activeSession = session
        saveSessionToDisk(session)
    }

    private func clearSession() {
        let clearedUUID = activeSession?.containerUUID
        activeSession = nil
        profile = nil
        isRunning = false
        try? FileManager.default.removeItem(at: sessionFileURL)
        if let clearedUUID {
            LCWOSGiftRedeemController.shared.clearRecord(for: clearedUUID)
        }
    }

    private func loadSessionFromDisk() {
        guard let data = try? Data(contentsOf: sessionFileURL),
              let decoded = try? JSONDecoder().decode(LCWOSNewAccountSession.self, from: data) else {
            return
        }
        activeSession = decoded
        updateRunningFlag(for: decoded.containerUUID)
    }

    private func saveSessionToDisk(_ session: LCWOSNewAccountSession) {
        let dir = sessionFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(session) {
            try? data.write(to: sessionFileURL, options: .atomic)
        }
    }
}
