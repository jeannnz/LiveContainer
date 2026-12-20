//
//  LCWorkerRuntime.swift
//  LiveContainerSwiftUI
//
//  Manages TrollStore multi-LC worker slots on iOS 15 (where ExtensionKit LiveProcess is unavailable).
//  Keeps the host LiveContainer alive for Control Center WS, launches shared game containers inside
//  dedicated Worker LC apps via one-time tickets, monitors worker exit via kqueue + csops, and
//  terminates workers remotely through BackBoardServices.
//

import Foundation
import UIKit
import Darwin

struct LCWorkerSlot: Equatable {
    let scheme: String
    let bundleId: String
}

private struct LCWorkerSession: Codable {
    let containerUUID: String
    let bundleIdentifier: String
    let scheme: String
    let workerBundleId: String
    let pid: Int32
    let startedAt: TimeInterval
}

final class LCWorkerRuntime {
    static let shared = LCWorkerRuntime()

    private static let persistedSessionsKey = "LCActiveWorkerSessions"

    private let lock = NSLock()
    private let monitorQueue = DispatchQueue(label: "com.livecontainer.worker.monitor")
    private var activeSessions: [String: LCWorkerSession] = [:]
    private var exitSources: [String: DispatchSourceProcess] = [:]
    private var pollTimer: DispatchSourceTimer?
    private var isMonitoringForeground = false
    private var selfJITUnavailable = false

    private func isSelfJITUnavailable() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return selfJITUnavailable
    }

    private func markSelfJITUnavailable() {
        lock.lock()
        selfJITUnavailable = true
        lock.unlock()
    }

    private var sharedDefaults: UserDefaults {
        LCUtils.appGroupUserDefault
    }

    private init() {
        loadPersistedSessions()
        if !LCSharedUtils.isWorkerProcess() {
            installForegroundObserverIfNeeded()
        }
    }

    private func installForegroundObserverIfNeeded() {
        lock.lock()
        guard !isMonitoringForeground else {
            lock.unlock()
            return
        }
        isMonitoringForeground = true
        lock.unlock()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHostWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    @objc private func handleHostWillEnterForeground() {
        reconcileOnHostStartup()
    }

    // MARK: - Slot Discovery

    var isCurrentProcessWorker: Bool {
        LCSharedUtils.isWorkerProcess()
    }

    private func canOpenWorkerScheme(_ scheme: String) -> Bool {
        guard let url = URL(string: "\(scheme)://") else { return false }
        if Thread.isMainThread {
            return UIApplication.shared.canOpenURL(url)
        }
        var allowed = false
        DispatchQueue.main.sync {
            allowed = UIApplication.shared.canOpenURL(url)
        }
        return allowed
    }

    func discoverInstalledWorkers() -> [LCWorkerSlot] {
        guard !isCurrentProcessWorker else { return [] }
        let hostBundle = Bundle.main.bundleIdentifier ?? "com.godot.livecontainer"
        let specs: [(scheme: String, candidates: [String])] = [
            (
                "livecontainer2",
                unique([
                    "\(hostBundle).worker2",
                    "com.godot.livecontainer.worker2",
                    "com.kdt.livecontainer.worker2",
                    "com.kdt.livecontainer2",
                ])
            ),
            (
                "livecontainer3",
                unique([
                    "\(hostBundle).worker3",
                    "com.godot.livecontainer.worker3",
                    "com.kdt.livecontainer.worker3",
                    "com.kdt.livecontainer3",
                ])
            ),
        ]

        var slots: [LCWorkerSlot] = []
        for spec in specs {
            let canOpen = canOpenWorkerScheme(spec.scheme)
            let exactMatch = spec.candidates.first(where: { LCWorkerBridge.isApplicationInstalled(withBundleId: $0) })
            if canOpen {
                let resolvedBundle = exactMatch ?? spec.candidates[0]
                slots.append(LCWorkerSlot(scheme: spec.scheme, bundleId: resolvedBundle))
                NSLog("[LCWorker] discovered scheme=%@ bundle=%@ (canOpen=1 exact=%d)", spec.scheme, resolvedBundle, exactMatch != nil ? 1 : 0)
            } else if let exactMatch {
                slots.append(LCWorkerSlot(scheme: spec.scheme, bundleId: exactMatch))
                NSLog("[LCWorker] discovered scheme=%@ bundle=%@ (canOpen=0 exact=1)", spec.scheme, exactMatch)
            }
        }
        return slots
    }

    var hasAvailableWorker: Bool {
        !discoverInstalledWorkers().isEmpty
    }

    var hasFreeWorkerSlot: Bool {
        let installed = discoverInstalledWorkers()
        guard !installed.isEmpty else { return false }
        return installed.contains(where: { candidate in
            !LCSharedUtils.isLCScheme(inUse: candidate.scheme) && !isSchemeTracked(candidate.scheme)
        })
    }

    var activeContainerUUIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(activeSessions.keys)
    }

    var hasActiveWorkerSessions: Bool {
        lock.lock()
        let hasLocal = !activeSessions.isEmpty
        lock.unlock()
        return hasLocal
    }

    func isUsing(container containerUUID: String) -> Bool {
        guard !containerUUID.isEmpty else { return false }
        lock.lock()
        let tracked = activeSessions[containerUUID]
        lock.unlock()
        if let tracked {
            let livePID = LCSharedUtils.runningPID(forContainerFolderName: containerUUID)
            if livePID > 0 || isPIDAlive(tracked.pid) {
                return true
            }
            return false
        }
        return LCSharedUtils.runningPID(forContainerFolderName: containerUUID) > 0
    }

    func runningPID(for containerUUID: String) -> Int32 {
        guard !containerUUID.isEmpty else { return 0 }
        let livePID = LCSharedUtils.runningPID(forContainerFolderName: containerUUID)
        if livePID > 0 {
            return livePID
        }
        lock.lock()
        let trackedPID = activeSessions[containerUUID]?.pid ?? 0
        lock.unlock()
        return isPIDAlive(trackedPID) ? trackedPID : 0
    }

    // MARK: - Launch & Terminate

    func launch(appModel: LCAppModel, containerFolderName: String, urlStr: String?) async throws {
        guard !containerFolderName.isEmpty else {
            throw "Container folder name is empty."
        }
        guard appModel.uiIsShared else {
            throw "Worker multi-LC mode on iOS 15 requires a Shared app. Open the app's settings and tap \"Convert to Shared App\" first."
        }

        // If this container is already running inside a worker, just bring that worker to front.
        if let existing = session(for: containerFolderName),
           LCSharedUtils.runningPID(forContainerFolderName: containerFolderName) > 0 || isPIDAlive(existing.pid) {
            _ = LCWorkerBridge.launchApplication(withBundleId: existing.workerBundleId, viaTrollStoreJIT: false)
            return
        }

        let installed = discoverInstalledWorkers()
        guard !installed.isEmpty else {
            throw "No Worker LC app (livecontainer2 / livecontainer3) is installed. Install WOS-LC-Worker2 via TrollStore."
        }

        // Prefer a slot that is not locked in containerLock.plist and not tracked locally.
        guard let slot = installed.first(where: { candidate in
            !LCSharedUtils.isLCScheme(inUse: candidate.scheme) && !isSchemeTracked(candidate.scheme)
        }) else {
            throw "All installed Worker LC slots are currently busy. Stop the running game container before launching another."
        }

        // Ensure an idle worker is cold-launched so LiveContainerMain consumes the one-time ticket immediately.
        _ = LCWorkerBridge.terminateApplication(withBundleId: slot.bundleId, pid: 0)
        try? await Task.sleep(nanoseconds: 250_000_000)

        let ticket = UUID().uuidString
        let defaults = sharedDefaults
        let writeTicket: (String) -> Void = { token in
            defaults.set(slot.scheme, forKey: "LCLaunchExtensionScheme")
            defaults.set(appModel.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
            defaults.set(containerFolderName, forKey: "LCLaunchExtensionContainerName")
            if let urlStr, !urlStr.isEmpty {
                defaults.set(urlStr, forKey: "LCLaunchExtensionLaunchURL")
            } else {
                defaults.removeObject(forKey: "LCLaunchExtensionLaunchURL")
            }
            defaults.set(Date(), forKey: "LCLaunchExtensionLaunchDate")
            defaults.set(token, forKey: "LCLaunchControlTicket")
            defaults.removeObject(forKey: "LCWorkerWaitingJITPID")
            defaults.removeObject(forKey: "LCWorkerWaitingJITTicket")
            defaults.removeObject(forKey: "LCWorkerJITHelperAborted")
            defaults.removeObject(forKey: "LCLaunchWorkerSelfJITFailed")
            defaults.synchronize()
        }
        writeTicket(ticket)

        let hasCert = !(LCSharedUtils.certificatePassword()?.isEmpty ?? true)
        let needsJIT = LCSharedUtils.isTrollStoreInstalled() && !hasCert
        let tryRootJIT = needsJIT && LCWorkerBridge.hasRootJITHelper() && !isSelfJITUnavailable()
        let initialUseTrollStoreJIT = needsJIT && !tryRootJIT
        NSLog("[LCWorker] launch requested: container=%@ app=%@ slot=%@ bundle=%@ useJIT=%d rootJIT=%d", containerFolderName, appModel.bundleIdentifier, slot.scheme, slot.bundleId, initialUseTrollStoreJIT ? 1 : 0, tryRootJIT ? 1 : 0)

        LCWorkerBridge.beginBackgroundKeepAlive()
        let launchIssued = LCWorkerBridge.launchApplication(withBundleId: slot.bundleId, viaTrollStoreJIT: initialUseTrollStoreJIT)
        if !launchIssued {
            clearPendingTicketIfMatches(ticket)
            releaseKeepAliveIfIdle()
            NSLog("[LCWorker] launch FAILED to invoke worker bundle=%@", slot.bundleId)
            throw "Failed to launch worker app \(slot.bundleId)."
        }

        var detectedPID: Int32 = 0
        var didInvokeRootHelper = false
        var didFallbackToTrollStore = false
        for _ in 0..<150 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let pid = LCSharedUtils.runningPID(forContainerFolderName: containerFolderName)
            if pid > 0 {
                detectedPID = pid
                break
            }

            var shouldFallback = false
            if tryRootJIT && !didInvokeRootHelper && !didFallbackToTrollStore,
               defaults.string(forKey: "LCWorkerWaitingJITTicket") == ticket {
                let waitingPID = Int32(defaults.integer(forKey: "LCWorkerWaitingJITPID"))
                if waitingPID > 1 {
                    didInvokeRootHelper = true
                    let rc = LCWorkerBridge.enableJIT(forPID: waitingPID)
                    if rc != 0 {
                        defaults.set(ticket, forKey: "LCWorkerJITHelperAborted")
                        defaults.synchronize()
                        shouldFallback = true
                    }
                }
            }

            if tryRootJIT && !didFallbackToTrollStore &&
               (shouldFallback || defaults.string(forKey: "LCLaunchWorkerSelfJITFailed") == ticket) {
                markSelfJITUnavailable()
                didFallbackToTrollStore = true
                NSLog("[LCWorker] root JIT helper failed for worker=%@, bringing host to foreground and falling back to TrollStore JIT", slot.bundleId)
                _ = LCWorkerBridge.terminateApplication(withBundleId: slot.bundleId, pid: 0)
                try? await Task.sleep(nanoseconds: 250_000_000)
                LCWorkerBridge.bringHostToForeground()
                try? await Task.sleep(nanoseconds: 450_000_000)
                writeTicket(ticket)
                let fallbackIssued = LCWorkerBridge.launchApplication(withBundleId: slot.bundleId, viaTrollStoreJIT: true)
                if !fallbackIssued {
                    clearPendingTicketIfMatches(ticket)
                    releaseKeepAliveIfIdle()
                    NSLog("[LCWorker] TrollStore JIT fallback FAILED for worker=%@", slot.bundleId)
                    throw "Failed to launch worker app \(slot.bundleId)."
                }
            }
        }

        guard detectedPID > 0 else {
            clearPendingTicketIfMatches(ticket)
            releaseKeepAliveIfIdle()
            NSLog("[LCWorker] launch TIMEOUT waiting for container=%@ in worker=%@", containerFolderName, slot.bundleId)
            throw "Worker \(slot.bundleId) did not register container \(containerFolderName) in time. Please check TrollStore JIT / worker installation."
        }
        NSLog("[LCWorker] launch OK: container=%@ worker=%@ pid=%d", containerFolderName, slot.bundleId, detectedPID)

        let session = LCWorkerSession(
            containerUUID: containerFolderName,
            bundleIdentifier: appModel.bundleIdentifier,
            scheme: slot.scheme,
            workerBundleId: slot.bundleId,
            pid: detectedPID,
            startedAt: Date().timeIntervalSince1970
        )
        registerSession(session, postStartNotification: true)
    }

    @MainActor
    func terminate(containerUUID: String, graceSeconds: TimeInterval = 0.5) async -> Bool {
        guard !containerUUID.isEmpty else { return true }
        let tracked = session(for: containerUUID)
        let lockScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: containerUUID)
        let livePID = LCSharedUtils.runningPID(forContainerFolderName: containerUUID)
        let targetPID = livePID > 0 ? livePID : (tracked?.pid ?? 0)

        var targetBundleId = tracked?.workerBundleId ?? ""
        if targetBundleId.isEmpty, let lockScheme {
            let cleanScheme = (lockScheme as NSString).deletingPathExtension.lowercased()
            if let matched = discoverInstalledWorkers().first(where: { $0.scheme.lowercased() == cleanScheme }) {
                targetBundleId = matched.bundleId
            }
        }

        if targetBundleId.isEmpty && targetPID <= 0 {
            LCSharedUtils.clearContainerLock(forFolderName: containerUUID)
            finalizeExitedSession(containerUUID: containerUUID, bundleId: tracked?.bundleIdentifier ?? "", pid: 0)
            return true
        }

        NSLog("[LCWorker] terminate requested: container=%@ bundle=%@ pid=%d", containerUUID, targetBundleId, targetPID)
        _ = LCWorkerBridge.terminateApplication(withBundleId: targetBundleId, pid: targetPID)

        let deadline = Date().addingTimeInterval(max(3.5, graceSeconds + 2.0))
        let escalateAt = Date().addingTimeInterval(max(1.5, graceSeconds + 0.8))
        var escalated = false

        while Date() < deadline {
            let remainingLockPID = LCSharedUtils.runningPID(forContainerFolderName: containerUUID)
            let trackedStillAlive = targetPID > 0 && isPIDAlive(targetPID)
            if remainingLockPID <= 0 && !trackedStillAlive {
                LCSharedUtils.clearContainerLock(forFolderName: containerUUID)
                finalizeExitedSession(containerUUID: containerUUID, bundleId: tracked?.bundleIdentifier ?? "", pid: targetPID)
                NSLog("[LCWorker] terminate OK: container=%@", containerUUID)
                return true
            }
            if !escalated && Date() >= escalateAt {
                escalated = true
                _ = LCWorkerBridge.terminateApplication(withBundleId: targetBundleId, pid: remainingLockPID > 0 ? remainingLockPID : targetPID)
                let killPID = remainingLockPID > 0 ? remainingLockPID : targetPID
                if killPID > 0 {
                    _ = kill(killPID, SIGKILL)
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        // Fail-Closed: never report stopped if the worker process is still alive in the kernel.
        let stillRunning = LCSharedUtils.runningPID(forContainerFolderName: containerUUID) > 0 || (targetPID > 0 && isPIDAlive(targetPID))
        if stillRunning {
            return false
        }
        LCSharedUtils.clearContainerLock(forFolderName: containerUUID)
        finalizeExitedSession(containerUUID: containerUUID, bundleId: tracked?.bundleIdentifier ?? "", pid: targetPID)
        return true
    }

    // MARK: - Reconciliation & Exit Monitoring

    func reconcileOnHostStartup() {
        guard !isCurrentProcessWorker else { return }
        lock.lock()
        let snapshot = activeSessions
        lock.unlock()

        for (uuid, sess) in snapshot {
            let livePID = LCSharedUtils.runningPID(forContainerFolderName: uuid)
            let effectivePID = livePID > 0 ? livePID : (isPIDAlive(sess.pid) ? sess.pid : 0)
            if effectivePID > 0 {
                if effectivePID != sess.pid {
                    let updated = LCWorkerSession(
                        containerUUID: sess.containerUUID,
                        bundleIdentifier: sess.bundleIdentifier,
                        scheme: sess.scheme,
                        workerBundleId: sess.workerBundleId,
                        pid: effectivePID,
                        startedAt: sess.startedAt
                    )
                    lock.lock()
                    activeSessions[uuid] = updated
                    savePersistedSessionsLocked()
                    lock.unlock()
                }
                LCWorkerBridge.beginBackgroundKeepAlive()
                attachExitMonitor(containerUUID: uuid, pid: effectivePID)
                ensurePollTimer()
            } else {
                LCSharedUtils.clearContainerLock(forFolderName: uuid)
                finalizeExitedSession(containerUUID: uuid, bundleId: sess.bundleIdentifier, pid: sess.pid)
            }
        }
    }

    private func registerSession(_ session: LCWorkerSession, postStartNotification: Bool) {
        lock.lock()
        activeSessions[session.containerUUID] = session
        savePersistedSessionsLocked()
        lock.unlock()

        attachExitMonitor(containerUUID: session.containerUUID, pid: session.pid)
        ensurePollTimer()

        if postStartNotification {
            let userInfo: [String: Any] = [
                "containerUUID": session.containerUUID,
                "bundleId": session.bundleIdentifier,
                "pid": Int(session.pid),
            ]
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .lcMultitaskContainerDidStart, object: nil, userInfo: userInfo)
            }
        }
    }

    private func attachExitMonitor(containerUUID: String, pid: Int32) {
        guard pid > 0 else { return }
        lock.lock()
        if let old = exitSources.removeValue(forKey: containerUUID) {
            old.cancel()
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: monitorQueue)
        source.setEventHandler { [weak self] in
            self?.handleObservedExit(containerUUID: containerUUID)
        }
        exitSources[containerUUID] = source
        lock.unlock()
        source.resume()
    }

    private func ensurePollTimer() {
        lock.lock()
        defer { lock.unlock() }
        guard pollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: monitorQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.pollActiveSessions()
        }
        pollTimer = timer
        timer.resume()
    }

    private func stopPollTimerIfIdleLocked() {
        guard activeSessions.isEmpty, let timer = pollTimer else { return }
        timer.cancel()
        pollTimer = nil
    }

    private func pollActiveSessions() {
        lock.lock()
        let snapshot = activeSessions
        lock.unlock()
        for (uuid, sess) in snapshot {
            let lockPID = LCSharedUtils.runningPID(forContainerFolderName: uuid)
            if lockPID <= 0 && !isPIDAlive(sess.pid) {
                handleObservedExit(containerUUID: uuid)
            }
        }
    }

    private func handleObservedExit(containerUUID: String) {
        lock.lock()
        guard let sess = activeSessions[containerUUID] else {
            lock.unlock()
            return
        }
        lock.unlock()

        // Double check kernel state before clearing to avoid spurious notifications.
        if LCSharedUtils.runningPID(forContainerFolderName: containerUUID) > 0 || isPIDAlive(sess.pid) {
            return
        }
        LCSharedUtils.clearContainerLock(forFolderName: containerUUID)
        finalizeExitedSession(containerUUID: containerUUID, bundleId: sess.bundleIdentifier, pid: sess.pid)
    }

    private func finalizeExitedSession(containerUUID: String, bundleId: String, pid: Int32) {
        var didRemove = false
        lock.lock()
        if let src = exitSources.removeValue(forKey: containerUUID) {
            src.cancel()
        }
        if activeSessions.removeValue(forKey: containerUUID) != nil {
            didRemove = true
            savePersistedSessionsLocked()
        }
        let stillActive = !activeSessions.isEmpty
        stopPollTimerIfIdleLocked()
        lock.unlock()

        if !stillActive {
            LCWorkerBridge.endBackgroundKeepAlive()
        }
        guard didRemove else { return }

        let userInfo: [String: Any] = [
            "containerUUID": containerUUID,
            "bundleId": bundleId,
            "pid": Int(pid),
        ]
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .lcMultitaskContainerDidExit, object: nil, userInfo: userInfo)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .lcMultitaskContainerDidExit, object: nil, userInfo: userInfo)
            }
        }
    }

    private func releaseKeepAliveIfIdle() {
        lock.lock()
        let idle = activeSessions.isEmpty
        lock.unlock()
        if idle {
            LCWorkerBridge.endBackgroundKeepAlive()
        }
    }

    // MARK: - Persistence & Helpers

    private func session(for containerUUID: String) -> LCWorkerSession? {
        lock.lock()
        defer { lock.unlock() }
        return activeSessions[containerUUID]
    }

    private func isSchemeTracked(_ scheme: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeSessions.values.contains(where: { $0.scheme.lowercased() == scheme.lowercased() })
    }

    private func isPIDAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func clearPendingTicketIfMatches(_ ticket: String) {
        let defaults = sharedDefaults
        guard defaults.string(forKey: "LCLaunchControlTicket") == ticket else { return }
        defaults.removeObject(forKey: "LCLaunchExtensionScheme")
        defaults.removeObject(forKey: "LCLaunchExtensionBundleID")
        defaults.removeObject(forKey: "LCLaunchExtensionContainerName")
        defaults.removeObject(forKey: "LCLaunchExtensionLaunchURL")
        defaults.removeObject(forKey: "LCLaunchExtensionLaunchDate")
        defaults.removeObject(forKey: "LCLaunchControlTicket")
        defaults.synchronize()
    }

    private func loadPersistedSessions() {
        guard let data = sharedDefaults.data(forKey: Self.persistedSessionsKey),
              let decoded = try? JSONDecoder().decode([String: LCWorkerSession].self, from: data) else {
            return
        }
        lock.lock()
        activeSessions = decoded
        lock.unlock()
    }

    private func savePersistedSessionsLocked() {
        if activeSessions.isEmpty {
            sharedDefaults.removeObject(forKey: Self.persistedSessionsKey)
        } else if let encoded = try? JSONEncoder().encode(activeSessions) {
            sharedDefaults.set(encoded, forKey: Self.persistedSessionsKey)
        }
        sharedDefaults.synchronize()
    }

    private func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for v in values where !v.isEmpty && !seen.contains(v) {
            seen.insert(v)
            result.append(v)
        }
        return result
    }
}
