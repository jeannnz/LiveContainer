//
//  LCControlAgent.swift
//  LiveContainerSwiftUI
//
//  Maintains the persistent WebSocket control link to lc-control-service, enforces Fail-Closed
//  mutual-exclusion launch gates, handles remote launch/terminate/backup/restore commands, and
//  automatically harvests + uploads fresh .lckc + plist credentials when a LiveProcess game exits.
//

import Foundation
import Network
import UIKit

enum LCControlConnectionState: Equatable {
    case unconfigured
    case disconnected
    case connecting
    case connected
    case failed(String)

    var statusText: String {
        switch self {
        case .unconfigured: return "lc.control.status.unconfigured".loc
        case .disconnected: return "lc.control.status.disconnected".loc
        case .connecting: return "lc.control.status.connecting".loc
        case .connected: return "lc.control.status.connected".loc
        case .failed(let msg): return "\("lc.control.status.error".loc): \(msg)"
        }
    }
}

enum LCControlGateError: LocalizedError {
    case offlineOrUnreachable(String)
    case deniedByServer(String, code: String? = nil)

    var errorDescription: String? {
        switch self {
        case .offlineOrUnreachable(let detail):
            return "\("lc.control.gate.offlineBlocked".loc)\n\(detail)"
        case .deniedByServer(let msg, _):
            return msg
        }
    }
}

@MainActor
final class LCControlAgent: ObservableObject {
    static let shared = LCControlAgent()

    @Published private(set) var connectionState: LCControlConnectionState = .unconfigured
    @Published private(set) var lastEventLog: String = ""
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var accountCatalog: [LCControlAccountCatalogItem] = []
    @Published private(set) var maxKingdomId: Int = LCGameRegistry.wos.defaultMaxKingdomId
    @Published private(set) var kingdomsById: [Int: LCControlKingdomItem] = [:]
    @Published private(set) var orderedKingdomIds: [Int] = []
    @Published private(set) var kingdomsVersion: String = ""
    @Published private(set) var maxKingdomIdByGame: [LCManagedGameCode: Int] = [
        .wos: LCGameRegistry.wos.defaultMaxKingdomId,
        .kingshot: LCGameRegistry.kingshot.defaultMaxKingdomId,
    ]
    @Published private(set) var kingdomsByGame: [LCManagedGameCode: [Int: LCControlKingdomItem]] = [:]
    @Published private(set) var orderedKingdomIdsByGame: [LCManagedGameCode: [Int]] = [:]
    @Published private(set) var kingdomsVersionByGame: [LCManagedGameCode: String] = [:]
    @Published private(set) var currentDeviceId: String = ""
    @Published private(set) var isRefreshingCatalog: Bool = false
    @Published private(set) var lastSyncWarning: String? = nil

    private let store = LCControlBindingStore.shared
    private var urlSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var pingTimer: Timer?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.livecontainer.control.nwmonitor")

    /// Active phone leases held locally during the current session (`containerUUID -> leaseId`).
    private var activeLocalLeases: [String: String] = [:]
    /// Active phone lease epochs held locally during the current session (`containerUUID -> leaseEpoch`).
    private var activeLocalLeaseEpochs: [String: Int64] = [:]
    /// Containers whose exit export was deferred because the device was locked at exit time.
    private var deferredLockedExits: [String: (accountId: String, leaseId: String, leaseEpoch: Int64)] = [:]
    /// Containers currently being stopped by `cmd.stop_game` (suppresses duplicate notification release).
    private var remoteStoppingContainers: Set<String> = []
    /// Tracks the last active server endpoint key so switching servers clears stale catalog/session state.
    private var lastConfiguredServerKey: String = ""
    /// Pending client-initiated RPC calls over the active WebSocket tunnel (`reqId -> continuation`).
    private var pendingWSCalls: [String: CheckedContinuation<LCControlWSEnvelope, Error>] = [:]
    /// Serial execution chain for server-initiated `cmd.*` requests so `task.receive()` never blocks or deadlocks while keeping remote commands strictly ordered.
    private var remoteCommandTail: Task<Void, Never>?
    private var isFlushingPendingReleases = false
    private var refreshingKingdomGames: Set<LCManagedGameCode> = []
    private var pendingKingdomRemoteVersions: [LCManagedGameCode: String] = [:]
    private var pendingKingdomForceRefreshGames: Set<LCManagedGameCode> = []
    private struct LCControlKingdomCacheEnvelope: Codable {
        let serverEndpointKey: String
        let version: String
        let maxKingdomId: Int
        let kingdoms: [LCControlKingdomItem]
    }
    private func kingdomCacheFileURL(for game: LCManagedGameCode) -> URL {
        LCPath.lcGroupDocPath.appendingPathComponent("control_kingdoms_cache_\(game.rawValue).json")
    }
    private var legacyKingdomCacheFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("control_kingdoms_cache.json")
    }

    func maxKingdomId(for game: LCManagedGameCode) -> Int {
        let fallback = LCGameRegistry.profile(forGameCode: game).defaultMaxKingdomId
        return maxKingdomIdByGame[game] ?? fallback
    }

    func kingdomsById(for game: LCManagedGameCode) -> [Int: LCControlKingdomItem] {
        kingdomsByGame[game] ?? [:]
    }

    func orderedKingdomIds(for game: LCManagedGameCode) -> [Int] {
        orderedKingdomIdsByGame[game] ?? []
    }

    func kingdomsVersion(for game: LCManagedGameCode) -> String {
        kingdomsVersionByGame[game] ?? ""
    }
    private lazy var directHTTPSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.waitsForConnectivity = false
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg)
    }()
    private var started = false

    private init() {}

    func startIfNeeded() {
        guard !started else { return }
        started = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleContainerDidStart(_:)),
            name: .lcMultitaskContainerDidStart,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleContainerDidExit(_:)),
            name: .lcMultitaskContainerDidExit,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleProtectedDataDidBecomeAvailable),
            name: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil
        )
        lastConfiguredServerKey = store.currentServerEndpointKey
        for game in LCManagedGameCode.allCases {
            loadCachedKingdomCatalog(for: lastConfiguredServerKey, game: game)
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            if path.status == .satisfied {
                Task { @MainActor [weak self] in
                    self?.ensureConnected()
                }
            }
        }
        pathMonitor.start(queue: monitorQueue)
        ensureConnected()
    }

    func reloadConfigurationAndReconnect() {
        let newServerKey = store.currentServerEndpointKey
        if newServerKey != lastConfiguredServerKey {
            lastConfiguredServerKey = newServerKey
            accountCatalog = []
            maxKingdomId = LCGameRegistry.wos.defaultMaxKingdomId
            kingdomsById = [:]
            orderedKingdomIds = []
            kingdomsVersion = ""
            maxKingdomIdByGame = [
                .wos: LCGameRegistry.wos.defaultMaxKingdomId,
                .kingshot: LCGameRegistry.kingshot.defaultMaxKingdomId,
            ]
            kingdomsByGame = [:]
            orderedKingdomIdsByGame = [:]
            kingdomsVersionByGame = [:]
            pendingKingdomRemoteVersions = [:]
            pendingKingdomForceRefreshGames = []
            for game in LCManagedGameCode.allCases {
                try? FileManager.default.removeItem(at: kingdomCacheFileURL(for: game))
            }
            try? FileManager.default.removeItem(at: legacyKingdomCacheFileURL)
            lastSyncWarning = nil
            activeLocalLeases.removeAll()
            deferredLockedExits.removeAll()
        }
        disconnect()
        reconnectAttempt = 0
        ensureConnected()
    }

    func disconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        pingTimer?.invalidate()
        pingTimer = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        failAllPendingWSCalls("WebSocket disconnected")
        connectionState = store.isConfigured ? .disconnected : .unconfigured
    }

    private func failAllPendingWSCalls(_ reason: String) {
        guard !pendingWSCalls.isEmpty else { return }
        let waiters = pendingWSCalls
        pendingWSCalls.removeAll()
        let err = LCControlGateError.offlineOrUnreachable(reason)
        for (_, cont) in waiters {
            cont.resume(throwing: err)
        }
    }

    func ensureConnected() {
        guard store.isConfigured, let wsURL = store.normalizedWebSocketURL else {
            disconnect()
            return
        }
        if connectionState == .connected || connectionState == .connecting {
            return
        }

        connectionState = .connecting
        if urlSession == nil {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 15
            cfg.waitsForConnectivity = false
            cfg.connectionProxyDictionary = [:]
            urlSession = URLSession(configuration: cfg)
        }

        let request = makeDeviceRequest(url: wsURL, method: "GET", timeout: 15.0)
        let task = urlSession!.webSocketTask(with: request)
        task.maximumMessageSize = 8 * 1024 * 1024
        wsTask = task
        task.resume()

        Task { [weak self] in
            await self?.performHandshakeAndReceiveLoop(for: task)
        }
    }

    private func performHandshakeAndReceiveLoop(for task: URLSessionWebSocketTask) async {
        do {
            try await sendDeviceHello(on: task)
            guard wsTask === task else { return }
            reconnectAttempt = 0
            connectionState = .connected
            lastSyncedAt = Date()
            logEvent("Connected to Control Center")
            startPingTimer(for: task)
            // Must run asynchronously after entering the receive loop below, otherwise WS lease.release waits for a reply that receive() hasn't started reading yet.
            Task { [weak self] in
                await self?.flushPendingReleases()
                try? await self?.refreshAccountCatalog()
            }

            while wsTask === task {
                let message = try await task.receive()
                let rawData: Data
                switch message {
                case .string(let text):
                    rawData = Data(text.utf8)
                case .data(let data):
                    rawData = data
                @unknown default:
                    continue
                }
                if let env = try? JSONDecoder().decode(LCControlWSEnvelope.self, from: rawData) {
                    handleIncomingEnvelope(env, on: task)
                }
            }
        } catch {
            guard wsTask === task else { return }
            pingTimer?.invalidate()
            pingTimer = nil
            wsTask = nil
            failAllPendingWSCalls(error.localizedDescription)
            connectionState = .failed(error.localizedDescription)
            scheduleReconnect()
        }
    }

    private func startPingTimer(for task: URLSessionWebSocketTask) {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            task.sendPing { err in
                if let err {
                    Task { @MainActor [weak self] in
                        guard let self, self.wsTask === task else { return }
                        self.wsTask?.cancel()
                        self.wsTask = nil
                        self.failAllPendingWSCalls(err.localizedDescription)
                        self.connectionState = .failed(err.localizedDescription)
                        self.scheduleReconnect()
                    }
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard store.isConfigured else { return }
        reconnectTask?.cancel()
        let delaySec = min(20.0, pow(1.6, Double(min(reconnectAttempt, 6))))
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.ensureConnected()
        }
    }

    // MARK: - Device Snapshot & Incoming WS Frames

    func sendDeviceHelloNow() async {
        guard let task = wsTask, connectionState == .connected else { return }
        try? await sendDeviceHello(on: task)
    }

    private func sendDeviceHello(on task: URLSessionWebSocketTask) async throws {
        let helloPayload = buildDeviceHelloSnapshot()
        let payloadData = try JSONEncoder().encode(helloPayload)
        let env = LCControlWSEnvelope(
            type: "req",
            id: "hello-\(Int(Date().timeIntervalSince1970))",
            method: "device.hello",
            payload: payloadData
        )
        try await sendEnvelope(env, on: task)
    }

    private func buildDeviceHelloSnapshot() -> LCControlDeviceHelloPayload {
        let machine = store.hardwareModelIdentifier
        let lcVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let teamId = LCSharedUtils.teamIdentifier() ?? ""
        let hasNativeLP: Bool = {
            if #available(iOS 16.0, *) {
                return LCUtils.liveProcessBundleIdentifier() != nil
            }
            return false
        }()
        let lpReady = hasNativeLP || LCWorkerRuntime.shared.hasAvailableWorker

        var snapshots: [LCControlContainerSnapshot] = []
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        for app in allApps {
            for container in app.uiContainers {
                container.reloadInfoPlist()
                let running = MultitaskManager.isUsing(container: container.folderName)
                let pid = running ? Int(MultitaskManager.runningPID(for: container.folderName)) : 0
                snapshots.append(LCControlContainerSnapshot(
                    containerUuid: container.folderName,
                    containerName: container.name,
                    appIdentifier: app.bundleIdentifier,
                    appVersion: app.version,
                    isShared: container.isShared,
                    keychainGroupId: container.keychainGroupId,
                    isRunning: running,
                    runningPid: pid
                ))
            }
        }

        return LCControlDeviceHelloPayload(
            deviceModel: machine,
            osVersion: UIDevice.current.systemVersion,
            appVersion: lcVersion,
            teamIdentifier: teamId,
            liveProcessReady: lpReady,
            egressIp: "",
            containers: snapshots
        )
    }

    private func sendEnvelope(_ env: LCControlWSEnvelope, on task: URLSessionWebSocketTask) async throws {
        let data = try JSONEncoder().encode(env)
        let text = String(data: data, encoding: .utf8) ?? "{}"
        try await task.send(.string(text))
    }

    private struct RemoteCommandOutcome {
        let replyDict: [String: Any]
        var postReplyDeviceHello: Bool = false
        var fallbackReleaseOnSendFailure: LCControlPendingReleaseItem? = nil
    }

    private func handleIncomingEnvelope(_ env: LCControlWSEnvelope, on task: URLSessionWebSocketTask) {
        if env.type == "resp", let respId = env.id, let waiter = pendingWSCalls.removeValue(forKey: respId) {
            waiter.resume(returning: env)
            return
        }
        if env.type == "resp", env.method == "device.hello", let payload = env.payload {
            applyBindingsPayload(payload)
            return
        }
        if env.type == "event", env.method == "account.bindings_push", let payload = env.payload {
            applyBindingsPayload(payload)
            return
        }
        if env.type == "event", env.method == "account.catalog_push", let payload = env.payload {
            applyCatalogPayload(payload)
            return
        }
        guard env.type == "req", let reqId = env.id, let method = env.method else {
            return
        }

        let previousCommand = remoteCommandTail
        remoteCommandTail = Task { @MainActor [weak self] in
            await previousCommand?.value
            guard let self else { return }
            await self.executeRemoteRequest(reqId: reqId, method: method, payloadData: env.payload, on: task)
        }
    }

    private func executeRemoteRequest(reqId: String, method: String, payloadData: Data?, on task: URLSessionWebSocketTask) async {
        do {
            let outcome = try await dispatchRemoteCommand(method: method, payloadData: payloadData)
            let replyData = try JSONSerialization.data(withJSONObject: outcome.replyDict)
            let resp = LCControlWSEnvelope(type: "resp", id: reqId, method: method, ok: true, payload: replyData)
            do {
                guard wsTask === task, connectionState == .connected else {
                    throw LCControlGateError.offlineOrUnreachable("WebSocket replaced or disconnected before reply")
                }
                try await sendEnvelope(resp, on: task)
                if outcome.postReplyDeviceHello {
                    await sendDeviceHelloNow()
                }
            } catch {
                // If sending cmd.stop_game reply failed due to network drop, fall back to direct HTTP release or persist offline spool so rotated credentials are never lost
                if let fallback = outcome.fallbackReleaseOnSendFailure {
                    let lckc = fallback.lckcB64.flatMap { Data(base64Encoded: $0) }
                    let prefs = fallback.prefsB64.flatMap { Data(base64Encoded: $0) }
                    let rel = await postReleaseLeaseHTTP(
                        requestId: fallback.effectiveRequestId,
                        containerUUID: fallback.containerUuid,
                        accountId: fallback.accountId,
                        leaseId: fallback.leaseId,
                        leaseEpoch: fallback.leaseEpoch ?? 0,
                        abortedLaunch: fallback.abortedLaunch,
                        lckcData: lckc,
                        prefsData: prefs,
                        appVersion: fallback.appVersion
                    )
                    switch rel {
                    case .networkFailed, .legacyEpochRequired:
                        store.enqueuePendingRelease(fallback)
                        logEvent("WS reply dropped/deferred during \(method) -> spooled offline release for \(fallback.accountId)")
                    case .rejectedPermanently(let code, let msg):
                        logEvent("WS fallback release ignored stale lease (\(code)) for \(fallback.accountId): \(msg)")
                    case .released(let backupSaved, _):
                        if lckc != nil && !fallback.abortedLaunch && !backupSaved {
                            let warn = "lc.control.error.backupNotSaved".loc
                            lastSyncWarning = warn
                            logEvent("WS fallback release succeeded without saving backup for \(fallback.accountId)")
                        }
                    }
                }
            }
        } catch {
            var errPayload: Data? = nil
            if let rcErr = error as? LCRemoteCommandError {
                errPayload = try? JSONSerialization.data(withJSONObject: [
                    "code": rcErr.code,
                    "processRunning": rcErr.processRunning,
                ])
            } else {
                errPayload = try? JSONSerialization.data(withJSONObject: [
                    "code": "launch_uncertain",
                    "processRunning": true,
                ])
            }
            let resp = LCControlWSEnvelope(type: "resp", id: reqId, method: method, ok: false, error: error.localizedDescription, payload: errPayload)
            try? await sendEnvelope(resp, on: task)
            logEvent("Command \(method) failed: \(error.localizedDescription)")
        }
    }

    struct LCRemoteCommandError: LocalizedError {
        let code: String
        let processRunning: Bool
        let message: String
        var errorDescription: String? { message }
    }

    private func applyBindingsPayload(_ data: Data) {
        struct BindingsWrap: Decodable {
            let bindings: [LCControlBindingRecord]
        }
        if let decoded = try? JSONDecoder().decode(BindingsWrap.self, from: data) {
            store.replaceBindings(decoded.bindings)
            lastSyncedAt = Date()
        }
    }

    private func applyCatalogPayload(_ data: Data) {
        struct CatalogWrap: Decodable {
            let deviceId: String?
            let maxKingdomId: Int?
            let maxKingdomIds: [String: Int]?
            let kingdomsVersion: String?
            let kingdomsVersions: [String: String]?
            let accounts: [LCControlAccountCatalogItem]
        }
        if let decoded = try? JSONDecoder().decode(CatalogWrap.self, from: data) {
            if let devId = decoded.deviceId, !devId.isEmpty {
                currentDeviceId = devId
            }
            if let maxK = decoded.maxKingdomId, maxK > 0 {
                maxKingdomId = maxK
                maxKingdomIdByGame[.wos] = maxK
            }
            if let map = decoded.maxKingdomIds {
                for (rawCode, val) in map where val > 0 {
                    if let game = LCManagedGameCode(rawValue: rawCode.lowercased()) {
                        maxKingdomIdByGame[game] = val
                        if game == .wos {
                            maxKingdomId = val
                        }
                    }
                }
            }
            accountCatalog = decoded.accounts
            lastSyncedAt = Date()
            let remoteVersion = decoded.kingdomsVersion
            let versionsMap = decoded.kingdomsVersions
            Task { [weak self] in
                guard let self else { return }
                await self.refreshKingdomCatalogIfNeeded(game: .wos, remoteVersion: versionsMap?["wos"] ?? remoteVersion)
                if let ksVer = versionsMap?["kingshot"] {
                    await self.refreshKingdomCatalogIfNeeded(game: .kingshot, remoteVersion: ksVer)
                }
            }
        }
    }

    func refreshKingdomCatalogIfNeeded(game: LCManagedGameCode = .wos, remoteVersion: String?, force: Bool = false) async {
        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else { return }
        let trimmedRemote = (remoteVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if refreshingKingdomGames.contains(game) {
            if !trimmedRemote.isEmpty {
                pendingKingdomRemoteVersions[game] = trimmedRemote
            }
            if force {
                pendingKingdomForceRefreshGames.insert(game)
            }
            return
        }
        let currentMap = kingdomsById(for: game)
        let currentVer = kingdomsVersion(for: game)
        let shouldFetch = force || currentMap.isEmpty || (!trimmedRemote.isEmpty && trimmedRemote != currentVer)
        guard shouldFetch else { return }

        refreshingKingdomGames.insert(game)
        let requestServerKey = store.currentServerEndpointKey
        var channel = "ws"
        var rawPayload: Data? = nil

        do {
            rawPayload = try await callControlWS(method: "kingdom.list", payloadObj: ["gameCode": game.rawValue, "force": force], timeout: 15.0)
        } catch {
            channel = "http"
            logEvent("WS kingdom.list (\(game.rawValue)) failed, falling back to HTTP: \(error.localizedDescription)")
        }

        if rawPayload == nil {
            var queryItems = [URLQueryItem(name: "gameCode", value: game.rawValue)]
            if force {
                queryItems.append(URLQueryItem(name: "refresh", value: "1"))
            }
            let url = buildEndpointURL(baseURL, path: "api/device/v1/kingdoms", queryItems: queryItems)
            let req = makeDeviceRequest(url: url, method: "GET", timeout: 15.0)
            do {
                let (data, resp) = try await directHTTPSession.data(for: req)
                if let httpResp = resp as? HTTPURLResponse, httpResp.statusCode == 200 {
                    rawPayload = data
                } else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    logEvent("HTTP kingdom catalog sync (\(game.rawValue)) failed: status=\(code)")
                }
            } catch {
                logEvent("Kingdom catalog sync (\(game.rawValue)) failed: \(error.localizedDescription)")
            }
        }

        guard let payloadData = rawPayload else {
            finishKingdomRefreshAndCheckPending(for: game)
            return
        }

        do {
            let parsed = try await Task.detached(priority: .utility) { () -> (version: String, maxKingdomId: Int, map: [Int: LCControlKingdomItem], sortedIds: [Int], sortedItems: [LCControlKingdomItem], withChiefs: Int) in
                struct CompressedWrap: Decodable {
                    let encoding: String?
                    let dataB64: String?
                }
                let jsonData: Data
                if let wrap = try? JSONDecoder().decode(CompressedWrap.self, from: payloadData),
                   wrap.encoding == "deflate-raw+base64",
                   let b64 = wrap.dataB64,
                   let compressed = Data(base64Encoded: b64) {
                    jsonData = try (compressed as NSData).decompressed(using: .zlib) as Data
                } else {
                    jsonData = payloadData
                }
                let decoded = try JSONDecoder().decode(LCControlKingdomCatalogResponse.self, from: jsonData)
                var map: [Int: LCControlKingdomItem] = [:]
                map.reserveCapacity(decoded.kingdoms.count)
                var withChiefs = 0
                for item in decoded.kingdoms where item.kingdomId > 0 {
                    map[item.kingdomId] = item
                    if item.positiveRegisteredChiefCount > 0 {
                        withChiefs += 1
                    }
                }
                let sortedIds = map.keys.sorted()
                let sortedItems = sortedIds.compactMap { map[$0] }
                return (decoded.version, decoded.maxKingdomId, map, sortedIds, sortedItems, withChiefs)
            }.value
            guard store.currentServerEndpointKey == requestServerKey else {
                finishKingdomRefreshAndCheckPending(for: game)
                return
            }
            applyParsedKingdomCatalog(
                game: game,
                version: parsed.version,
                catalogMaxKingdomId: parsed.maxKingdomId,
                map: parsed.map,
                sortedIds: parsed.sortedIds,
                sortedItems: parsed.sortedItems,
                serverKey: requestServerKey
            )
            logEvent("Kingdom catalog synced [\(game.rawValue)] (\(channel)): total=\(parsed.sortedIds.count), withChiefs=\(parsed.withChiefs), max=\(parsed.maxKingdomId), ver=\(parsed.version)")
        } catch {
            logEvent("Kingdom catalog decode failed [\(game.rawValue)] (\(channel)): \(error.localizedDescription)")
        }
        finishKingdomRefreshAndCheckPending(for: game)
    }

    private func finishKingdomRefreshAndCheckPending(for game: LCManagedGameCode) {
        refreshingKingdomGames.remove(game)
        let nextForce = pendingKingdomForceRefreshGames.remove(game) != nil
        let nextRemote = pendingKingdomRemoteVersions.removeValue(forKey: game)
        if nextForce || (nextRemote != nil && nextRemote != kingdomsVersion(for: game)) {
            Task { [weak self] in
                await self?.refreshKingdomCatalogIfNeeded(game: game, remoteVersion: nextRemote, force: nextForce)
            }
        }
    }

    private func applyParsedKingdomCatalog(
        game: LCManagedGameCode,
        version: String,
        catalogMaxKingdomId: Int,
        map: [Int: LCControlKingdomItem],
        sortedIds: [Int],
        sortedItems: [LCControlKingdomItem],
        serverKey: String
    ) {
        kingdomsByGame[game] = map
        orderedKingdomIdsByGame[game] = sortedIds
        kingdomsVersionByGame[game] = version
        var resolvedMax = maxKingdomId(for: game)
        if catalogMaxKingdomId > 0 {
            resolvedMax = max(resolvedMax, catalogMaxKingdomId)
        }
        if let topId = sortedIds.last {
            resolvedMax = max(resolvedMax, topId)
        }
        maxKingdomIdByGame[game] = resolvedMax
        if game == .wos {
            kingdomsById = map
            orderedKingdomIds = sortedIds
            kingdomsVersion = version
            maxKingdomId = resolvedMax
        }
        saveCachedKingdomCatalog(
            game: game,
            serverKey: serverKey,
            version: version,
            maxKingdomId: resolvedMax,
            kingdoms: sortedItems
        )
    }

    private func loadCachedKingdomCatalog(for serverKey: String, game: LCManagedGameCode) {
        guard !serverKey.isEmpty else { return }
        let fileURL = kingdomCacheFileURL(for: game)
        let legacyURL = game == .wos ? legacyKingdomCacheFileURL : nil
        Task.detached(priority: .utility) { [weak self] in
            let data = (try? Data(contentsOf: fileURL)) ?? legacyURL.flatMap { try? Data(contentsOf: $0) }
            guard let data,
                  let envelope = try? JSONDecoder().decode(LCControlKingdomCacheEnvelope.self, from: data),
                  envelope.serverEndpointKey == serverKey else {
                return
            }
            var map: [Int: LCControlKingdomItem] = [:]
            map.reserveCapacity(envelope.kingdoms.count)
            for item in envelope.kingdoms where item.kingdomId > 0 {
                map[item.kingdomId] = item
            }
            let sortedIds = map.keys.sorted()
            let finalMap = map
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.store.currentServerEndpointKey == serverKey,
                      self.kingdomsById(for: game).isEmpty else {
                    return
                }
                self.kingdomsByGame[game] = finalMap
                self.orderedKingdomIdsByGame[game] = sortedIds
                self.kingdomsVersionByGame[game] = envelope.version
                if envelope.maxKingdomId > 0 {
                    self.maxKingdomIdByGame[game] = max(self.maxKingdomId(for: game), envelope.maxKingdomId)
                }
                if game == .wos {
                    self.kingdomsById = finalMap
                    self.orderedKingdomIds = sortedIds
                    self.kingdomsVersion = envelope.version
                    if envelope.maxKingdomId > 0 {
                        self.maxKingdomId = max(self.maxKingdomId, envelope.maxKingdomId)
                    }
                }
            }
        }
    }

    private func saveCachedKingdomCatalog(game: LCManagedGameCode, serverKey: String, version: String, maxKingdomId: Int, kingdoms: [LCControlKingdomItem]) {
        guard !serverKey.isEmpty else { return }
        let fileURL = kingdomCacheFileURL(for: game)
        let envelope = LCControlKingdomCacheEnvelope(
            serverEndpointKey: serverKey,
            version: version,
            maxKingdomId: maxKingdomId,
            kingdoms: kingdoms
        )
        Task.detached(priority: .utility) {
            guard let encoded = try? JSONEncoder().encode(envelope) else { return }
            try? encoded.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: - Remote Command Execution

    private func dispatchRemoteCommand(method: String, payloadData: Data?) async throws -> RemoteCommandOutcome {
        let jsonObj = (payloadData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]

        switch method {
        case "cmd.launch_game":
            let containerUUID = (jsonObj["containerUuid"] as? String) ?? ""
            let leaseId = (jsonObj["leaseId"] as? String) ?? ""
            let leaseEpoch = (jsonObj["leaseEpoch"] as? NSNumber)?.int64Value ?? 0
            let reusedExisting = (jsonObj["reusedExisting"] as? Bool) ?? false
            guard let (appModel, _) = LCMaterialService.shared.findContainerAndApp(containerUUID: containerUUID) else {
                throw LCRemoteCommandError(
                    code: "launch_not_started",
                    processRunning: false,
                    message: LCMaterialError.containerNotFound(containerUUID).localizedDescription
                )
            }
            // 已有运行窗口：写入/保留当前租约并切回前台，绝不释放现有运行租约
            if MultitaskManager.isUsing(container: containerUUID) {
                if !leaseId.isEmpty {
                    activeLocalLeases[containerUUID] = leaseId
                    if leaseEpoch > 0 {
                        activeLocalLeaseEpochs[containerUUID] = leaseEpoch
                    }
                }
                UserDefaults.standard.set(true, forKey: "LCTransientLaunchMaximized")
                try await appModel.runApp(
                    multitask: true,
                    containerFolderName: containerUUID,
                    preAcquiredLeaseId: leaseId.isEmpty ? nil : leaseId
                )
                let runningPid = MultitaskManager.runningPID(for: containerUUID)
                logEvent("Brought already-running container \(containerUUID) to foreground (PID=\(runningPid), reused=\(reusedExisting))")
                return RemoteCommandOutcome(replyDict: [
                    "ok": true,
                    "launchState": "already_running",
                    "pid": Int(runningPid),
                ])
            }

            // P0-2：未在运行的容器严禁在服务端标记为“复用旧租约 (reusedExisting=true)”的情况下拉起全新进程，
            // 否则旧退出补交可能携带相同租约与版本误释放新进程！
            if reusedExisting {
                throw LCRemoteCommandError(
                    code: "process_not_running_for_reenter",
                    processRunning: false,
                    message: "Server marked launch as re-enter existing lease, but container process is not running on device."
                )
            }
            // 启动全新进程前必须先确认本容器不存在未完成提交的离线释放记录
            do {
                try await ensureNoPendingReleaseBeforeLaunch(containerUUID: containerUUID)
            } catch {
                throw LCRemoteCommandError(
                    code: "launch_not_started",
                    processRunning: false,
                    message: error.localizedDescription
                )
            }

            if !leaseId.isEmpty {
                activeLocalLeases[containerUUID] = leaseId
                if leaseEpoch > 0 {
                    activeLocalLeaseEpochs[containerUUID] = leaseEpoch
                }
            }

            MultitaskManager.clearLaunchError(container: containerUUID)
            // Launch maximized in LiveProcess multitask mode without mutating the global user preference
            UserDefaults.standard.set(true, forKey: "LCTransientLaunchMaximized")
            do {
                try await appModel.runApp(
                    multitask: true,
                    containerFolderName: containerUUID,
                    preAcquiredLeaseId: leaseId.isEmpty ? nil : leaseId
                )
            } catch let rcErr as LCRemoteCommandError {
                throw rcErr
            } catch {
                let stillRunning = MultitaskManager.isUsing(container: containerUUID)
                if !stillRunning {
                    activeLocalLeases.removeValue(forKey: containerUUID)
                    activeLocalLeaseEpochs.removeValue(forKey: containerUUID)
                    throw LCRemoteCommandError(
                        code: "launch_not_started",
                        processRunning: false,
                        message: error.localizedDescription
                    )
                }
                throw LCRemoteCommandError(
                    code: "launch_uncertain",
                    processRunning: true,
                    message: error.localizedDescription
                )
            }

            var pid: Int32 = 0
            for _ in 0..<25 {
                if let errText = MultitaskManager.consumeLaunchError(for: containerUUID) {
                    let stopped = await MultitaskManager.terminateContainer(containerUUID)
                    let stillRunning = !stopped || MultitaskManager.isUsing(container: containerUUID)
                    if !stillRunning {
                        activeLocalLeases.removeValue(forKey: containerUUID)
                        activeLocalLeaseEpochs.removeValue(forKey: containerUUID)
                        throw LCRemoteCommandError(code: "launch_not_started", processRunning: false, message: errText)
                    }
                    throw LCRemoteCommandError(code: "launch_uncertain", processRunning: true, message: errText)
                }
                pid = MultitaskManager.runningPID(for: containerUUID)
                if pid > 0 { break }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            // Verify child process survives initial bootstrap (e.g. dyld / bundle load inside LiveProcess)
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 130_000_000)
                if let errText = MultitaskManager.consumeLaunchError(for: containerUUID) {
                    let stopped = await MultitaskManager.terminateContainer(containerUUID)
                    let stillRunning = !stopped || MultitaskManager.isUsing(container: containerUUID)
                    if !stillRunning {
                        activeLocalLeases.removeValue(forKey: containerUUID)
                        activeLocalLeaseEpochs.removeValue(forKey: containerUUID)
                        throw LCRemoteCommandError(code: "launch_not_started", processRunning: false, message: errText)
                    }
                    throw LCRemoteCommandError(code: "launch_uncertain", processRunning: true, message: errText)
                }
                if !MultitaskManager.isUsing(container: containerUUID) {
                    activeLocalLeases.removeValue(forKey: containerUUID)
                    activeLocalLeaseEpochs.removeValue(forKey: containerUUID)
                    throw LCRemoteCommandError(
                        code: "launch_not_started",
                        processRunning: false,
                        message: "LiveProcess exited immediately during bootstrap"
                    )
                }
            }
            pid = MultitaskManager.runningPID(for: containerUUID)
            logEvent("Remote launched container \(containerUUID) (PID=\(pid))")
            return RemoteCommandOutcome(replyDict: [
                "ok": true,
                "launchState": "launched",
                "pid": Int(pid),
            ])

        case "cmd.stop_game":
            let containerUUID = (jsonObj["containerUuid"] as? String) ?? ""
            let accountId = (jsonObj["accountId"] as? String) ?? store.binding(for: containerUUID)?.accountId ?? ""
            // P1-2：终止进程前先严格校验停止指令携带的 leaseId / leaseEpoch，防止迟到指令误杀新启动的游戏进程
            let expectedLeaseId = (jsonObj["leaseId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let expectedLeaseEpoch = (jsonObj["leaseEpoch"] as? NSNumber)?.int64Value ?? 0
            let currentLocalLease = activeLocalLeases[containerUUID] ?? ""
            let currentLocalEpoch = activeLocalLeaseEpochs[containerUUID] ?? 0
            if (!expectedLeaseId.isEmpty && !currentLocalLease.isEmpty && currentLocalLease != expectedLeaseId) ||
               (expectedLeaseEpoch > 0 && currentLocalEpoch > expectedLeaseEpoch) {
                logEvent("Rejected stale cmd.stop_game for \(containerUUID): expected=(\(expectedLeaseId)#\(expectedLeaseEpoch)), active=(\(currentLocalLease)#\(currentLocalEpoch))")
                throw LCRemoteCommandError(
                    code: "stale_stop_command",
                    processRunning: MultitaskManager.isUsing(container: containerUUID),
                    message: "Stale stop command rejected: container is running under a newer lease"
                )
            }
            remoteStoppingContainers.insert(containerUUID)
            defer { remoteStoppingContainers.remove(containerUUID) }

            let stopped = await MultitaskManager.terminateContainer(containerUUID, graceSeconds: 0.5)
            guard stopped else {
                logEvent("Remote stop failed (\(containerUUID)): child process did not exit; lock retained")
                throw "lc.control.error.stopTimeout".loc
            }
            // Allow cfprefsd and Keychain daemon 500ms to flush the exited child process writes
            try? await Task.sleep(nanoseconds: 500_000_000)

            var snap: LCMaterialSnapshot? = nil
            var exportWarning: String = ""
            do {
                snap = try await LCMaterialService.shared.exportContainerMaterial(containerUUID: containerUUID, requireStopped: true)
            } catch {
                exportWarning = error.localizedDescription
                lastSyncWarning = exportWarning
                logEvent("Stop export warning (\(containerUUID)): \(exportWarning)")
            }
            let heldLease = activeLocalLeases.removeValue(forKey: containerUUID) ?? (jsonObj["leaseId"] as? String) ?? store.binding(for: containerUUID)?.leaseId ?? ""
            let heldEpoch = activeLocalLeaseEpochs.removeValue(forKey: containerUUID) ?? (jsonObj["leaseEpoch"] as? NSNumber)?.int64Value ?? store.binding(for: containerUUID)?.leaseEpoch ?? 0
            let lckcB64 = snap?.lckcData.base64EncodedString()
            let prefsB64 = snap?.prefsData?.base64EncodedString()
            let appVersion = snap?.appVersion ?? ""

            let fallbackItem = LCControlPendingReleaseItem(
                serverEndpointKey: store.currentServerEndpointKey,
                containerUuid: containerUUID,
                accountId: accountId,
                appIdentifier: snap?.bundleIdentifier ?? store.binding(for: containerUUID)?.resolvedBundleIdentifier,
                leaseId: heldLease,
                leaseEpoch: heldEpoch > 0 ? heldEpoch : nil,
                abortedLaunch: false,
                lckcB64: lckcB64,
                prefsB64: prefsB64,
                appVersion: appVersion,
                createdAtUnix: Int64(Date().timeIntervalSince1970)
            )

            logEvent("Remote terminated container \(containerUUID)" + (snap != nil ? " & harvested materials" : " (no material exported)"))
            return RemoteCommandOutcome(
                replyDict: [
                    "ok": true,
                    "alreadyReleased": false,
                    "appVersion": appVersion,
                    "lckcB64": lckcB64 ?? "",
                    "prefsB64": prefsB64 ?? "",
                    "exportWarning": exportWarning,
                ],
                postReplyDeviceHello: false,
                fallbackReleaseOnSendFailure: fallbackItem
            )

        case "cmd.upload_material":
            let containerUUID = (jsonObj["containerUuid"] as? String) ?? ""
            let snap = try await LCMaterialService.shared.exportContainerMaterial(containerUUID: containerUUID, requireStopped: true)
            logEvent("Exported material for \(snap.containerName)")
            return RemoteCommandOutcome(
                replyDict: [
                    "ok": true,
                    "uploadedViaHttp": false,
                    "containerName": snap.containerName,
                    "appVersion": snap.appVersion,
                    "lckcB64": snap.lckcData.base64EncodedString(),
                    "prefsB64": snap.prefsData?.base64EncodedString() ?? "",
                ]
            )

        case "cmd.restore_keychain":
            let backupId = (jsonObj["backupId"] as? NSNumber)?.int64Value ?? 0
            let createNew = (jsonObj["createNewContainer"] as? Bool) ?? true
            let targetUUID = jsonObj["targetContainerUuid"] as? String
            let newName = jsonObj["newContainerName"] as? String
            let accountId = (jsonObj["accountId"] as? String) ?? ""
            let accountLabel = (jsonObj["accountLabel"] as? String) ?? accountId
            var prefsData = (jsonObj["prefsB64"] as? String).flatMap { Data(base64Encoded: $0) }

            let lckcData: Data
            if let inlineB64 = jsonObj["lckcB64"] as? String, !inlineB64.isEmpty,
               let decoded = Data(base64Encoded: inlineB64), !decoded.isEmpty {
                lckcData = decoded
            } else {
                let downloaded = try await downloadBackupArchive(backupId: backupId)
                lckcData = downloaded.lckc
                if prefsData == nil {
                    prefsData = downloaded.prefs
                }
            }
            if createNew && accountCatalog.isEmpty {
                try? await refreshAccountCatalog()
            }
            let outcome = try await LCMaterialService.shared.restoreKeychainArchive(
                lckcData: lckcData,
                prefsData: prefsData,
                createNewContainer: createNew,
                targetContainerUUID: targetUUID,
                newContainerName: newName,
                incomingAccountId: accountId,
                catalogSnapshot: accountCatalog,
                allowHotSlotReuse: true
            )
            if !accountId.isEmpty {
                store.upsertBinding(LCControlBindingRecord(
                    containerUuid: outcome.containerUUID,
                    accountId: accountId,
                    label: accountLabel,
                    sceneState: LCControlSceneState.idleReady.rawValue,
                    leaseId: nil,
                    protoLiveStage: nil,
                    cooldownUntil: nil,
                    blockLaunch: false,
                    statusBadgeText: "lc.control.badge.ready".loc
                ))
            }
            let modeDesc = outcome.reusedHotSlot
                ? "Reused hot slot (evicted \(outcome.evictedAccountId ?? "-"))"
                : "Restored"
            logEvent("\(modeDesc) backup #\(backupId) -> \(outcome.containerName) (shared.\(outcome.keychainGroupId))")
            return RemoteCommandOutcome(
                replyDict: [
                    "containerUuid": outcome.containerUUID,
                    "keychainGroupId": outcome.keychainGroupId,
                    "added": outcome.added,
                    "updated": outcome.updated,
                    "failureCount": outcome.failureCount,
                ],
                postReplyDeviceHello: true
            )

        default:
            throw "Unsupported remote command: \(method)"
        }
    }

    // MARK: - WebSocket RPC Tunnel + Direct Proxy-Free HTTP Fallback

    private func makeDeviceRequest(url: URL, method: String = "GET", timeout: TimeInterval = 15.0, jsonBody: Bool = false) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(store.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue(store.localDeviceID, forHTTPHeaderField: "X-Device-Id")
        if let encodedName = store.defaultDeviceDisplayName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            req.setValue(encodedName, forHTTPHeaderField: "X-Device-Name")
        }
        if jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func buildEndpointURL(_ baseURL: URL, path: String, queryItems: [URLQueryItem]? = nil) -> URL {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let basePath = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if basePath.isEmpty {
            comps.path = "/" + trimmed
        } else {
            comps.path = "/" + basePath + "/" + trimmed
        }
        if let queryItems, !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        return comps.url ?? baseURL.appendingPathComponent(trimmed)
    }

    private func callControlWS(method: String, payloadObj: [String: Any], timeout: TimeInterval = 12.0) async throws -> Data {
        if connectionState != .connected || wsTask == nil {
            ensureConnected()
            for _ in 0..<25 {
                if connectionState == .connected, wsTask != nil {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard connectionState == .connected, let activeTask = wsTask else {
            throw LCControlGateError.offlineOrUnreachable("WebSocket tunnel is not connected")
        }

        let reqId = "ios-\(UUID().uuidString)"
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObj)
        let reqEnv = LCControlWSEnvelope(type: "req", id: reqId, method: method, payload: payloadData)

        let respEnv: LCControlWSEnvelope = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<LCControlWSEnvelope, Error>) in
            self.pendingWSCalls[reqId] = cont

            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.sendEnvelope(reqEnv, on: activeTask)
                } catch {
                    if let waiter = self.pendingWSCalls.removeValue(forKey: reqId) {
                        waiter.resume(throwing: LCControlGateError.offlineOrUnreachable(error.localizedDescription))
                    }
                }
            }

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self else { return }
                if let waiter = self.pendingWSCalls.removeValue(forKey: reqId) {
                    waiter.resume(throwing: LCControlGateError.offlineOrUnreachable("Control Center WS timeout (\(method))"))
                }
            }
        }

        if respEnv.ok == false {
            let msg = (respEnv.error?.isEmpty == false) ? respEnv.error! : "Denied by Control Center"
            let payloadDict = respEnv.payload.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let code = (payloadDict?["code"] as? String) ?? (payloadDict?["reasonCode"] as? String)
            throw LCControlGateError.deniedByServer(msg, code: code)
        }
        return respEnv.payload ?? Data("{}".utf8)
    }

    // MARK: - Fail-Closed Local Launch Gate & Exit Harvesting

    /// Ensures there is no unsynced offline release pending for `containerUUID` before spawning a new process.
    private func ensureNoPendingReleaseBeforeLaunch(containerUUID: String) async throws {
        let serverKey = store.currentServerEndpointKey
        if !serverKey.isEmpty,
           store.snapshotPendingReleases(forServerKey: serverKey).contains(where: { $0.containerUuid == containerUUID }) {
            await flushPendingReleases()
            if store.snapshotPendingReleases(forServerKey: serverKey).contains(where: { $0.containerUuid == containerUUID }) {
                throw LCControlGateError.deniedByServer(
                    "Previous exit release for this container has not finished syncing; launch blocked to protect account lease.",
                    code: "pending_release_in_progress"
                )
            }
        }
    }

    /// Synchronously verifies and acquires the phone lease for a managed container before launching.
    /// Throws `LCControlGateError` on conflict, cooldown, corrupted bindings, or network failure (strictly Fail-Closed).
    func acquireLeaseBeforeLaunch(containerUUID: String, preAcquiredLeaseId: String? = nil) async throws -> String? {
        if store.isBindingsStoreCorrupted {
            throw LCControlGateError.offlineOrUnreachable("lc.control.error.bindingsCorrupted".loc)
        }
        guard let binding = store.binding(for: containerUUID) else {
            if store.isManagedContainer(containerUUID) {
                throw LCControlGateError.offlineOrUnreachable("lc.control.error.bindingsCorrupted".loc)
            }
            return nil
        }
        // P0-2：即便是远程预申请拿到的 preAcquiredLeaseId，在拉起非运行中容器的新进程前仍须拦截未收敛的离线退出记录！
        if !MultitaskManager.isUsing(container: containerUUID) {
            try await ensureNoPendingReleaseBeforeLaunch(containerUUID: containerUUID)
        }
        if let preAcquiredLeaseId, !preAcquiredLeaseId.isEmpty {
            activeLocalLeases[containerUUID] = preAcquiredLeaseId
            return preAcquiredLeaseId
        }
        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else {
            throw LCControlGateError.offlineOrUnreachable("Control Center URL or token is not configured for managed account \(binding.accountId).")
        }

        let acquireRequestId = "ios-acq-\(UUID().uuidString)"
        let reqBody: [String: Any] = [
            "requestId": acquireRequestId,
            "containerUuid": containerUUID,
            "accountId": binding.accountId,
            "reenterExisting": false,
        ]

        // 1. Primary path: multiplex directly over the active WebSocket connection (immune to iOS HTTP proxy hijacking)
        do {
            let wsData = try await callControlWS(method: "lease.acquire", payloadObj: reqBody, timeout: 8.0)
            let bodyDict = (try? JSONSerialization.jsonObject(with: wsData) as? [String: Any]) ?? [:]
            let leaseId = (bodyDict["leaseId"] as? String) ?? "local-granted"
            let leaseEpoch = (bodyDict["leaseEpoch"] as? NSNumber)?.int64Value ?? 0
            activeLocalLeases[containerUUID] = leaseId
            if leaseEpoch > 0 {
                activeLocalLeaseEpochs[containerUUID] = leaseEpoch
            }
            logEvent("Acquired phone lease via WS for \(binding.accountId)")
            return leaseId
        } catch let LCControlGateError.deniedByServer(msg, code) {
            throw LCControlGateError.deniedByServer(msg, code: code)
        } catch {
            // Fall through to proxy-free direct HTTP fallback only on transport/connection failure
        }

        // 2. Fallback path: direct proxy-free HTTP request
        let endpoint = buildEndpointURL(baseURL, path: "api/device/v1/leases/acquire")
        var req = makeDeviceRequest(url: endpoint, method: "POST", timeout: 6.0, jsonBody: true)
        req.httpBody = try JSONSerialization.data(withJSONObject: reqBody)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await directHTTPSession.data(for: req)
        } catch {
            throw LCControlGateError.offlineOrUnreachable(error.localizedDescription)
        }

        guard let httpResp = response as? HTTPURLResponse else {
            throw LCControlGateError.offlineOrUnreachable("Invalid response from Control Center")
        }
        let bodyDict = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if httpResp.statusCode == 200, (bodyDict["granted"] as? Bool) == true {
            let leaseId = (bodyDict["leaseId"] as? String) ?? "local-granted"
            let leaseEpoch = (bodyDict["leaseEpoch"] as? NSNumber)?.int64Value ?? 0
            activeLocalLeases[containerUUID] = leaseId
            if leaseEpoch > 0 {
                activeLocalLeaseEpochs[containerUUID] = leaseEpoch
            }
            logEvent("Acquired phone lease via HTTP for \(binding.accountId)")
            return leaseId
        }
        let serverMsg = (bodyDict["error"] as? String) ?? "Launch denied by Control Center (HTTP \(httpResp.statusCode))"
        let serverCode = bodyDict["code"] as? String
        throw LCControlGateError.deniedByServer(serverMsg, code: serverCode)
    }

    func abortLeaseOnLaunchFailure(containerUUID: String, leaseId: String?) async {
        let held = leaseId ?? activeLocalLeases.removeValue(forKey: containerUUID) ?? ""
        let heldEpoch = activeLocalLeaseEpochs.removeValue(forKey: containerUUID) ?? store.binding(for: containerUUID)?.leaseEpoch ?? 0
        activeLocalLeases.removeValue(forKey: containerUUID)
        guard let binding = store.binding(for: containerUUID) else { return }
        let reqId = "ios-abort-\(UUID().uuidString)"
        let outcome = await postReleaseLeaseHTTP(
            requestId: reqId,
            containerUUID: containerUUID,
            accountId: binding.accountId,
            leaseId: held,
            leaseEpoch: heldEpoch,
            abortedLaunch: true,
            lckcData: nil,
            prefsData: nil,
            appVersion: ""
        )
        if case .networkFailed = outcome {
            store.enqueuePendingRelease(LCControlPendingReleaseItem(
                requestId: reqId,
                serverEndpointKey: store.currentServerEndpointKey,
                containerUuid: containerUUID,
                accountId: binding.accountId,
                appIdentifier: binding.resolvedBundleIdentifier,
                leaseId: held,
                leaseEpoch: heldEpoch > 0 ? heldEpoch : nil,
                abortedLaunch: true,
                lckcB64: nil,
                prefsB64: nil,
                appVersion: "",
                createdAtUnix: Int64(Date().timeIntervalSince1970)
            ))
        }
    }

    func manualUploadContainerBackup(containerUUID: String) async throws -> Int64 {
        let snap = try await LCMaterialService.shared.exportContainerMaterial(containerUUID: containerUUID, requireStopped: true)
        let accountId = store.binding(for: containerUUID)?.accountId ?? ""
        let backupId = try await uploadMaterialViaHTTP(snap: snap, accountId: accountId, trigger: "manual")
        lastSyncWarning = nil
        await sendDeviceHelloNow()
        try? await refreshAccountCatalog()
        return backupId
    }

    // MARK: - Multi-Device Account Catalog & One-Tap Switching

    func refreshAccountCatalog() async throws {
        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else {
            throw LCControlGateError.offlineOrUnreachable("lc.accounts.error.notConfigured".loc)
        }
        isRefreshingCatalog = true
        defer { isRefreshingCatalog = false }

        do {
            let wsData = try await callControlWS(method: "account.list", payloadObj: [:], timeout: 10.0)
            applyCatalogPayload(wsData)
            return
        } catch let LCControlGateError.deniedByServer(msg, _) {
            throw msg
        } catch {
            // Fall through to direct proxy-free HTTP fallback
        }

        let req = makeDeviceRequest(url: buildEndpointURL(baseURL, path: "api/device/v1/accounts"), method: "GET", timeout: 10.0)

        let (data, resp) = try await directHTTPSession.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse else {
            throw "Invalid response from Control Center"
        }
        guard httpResp.statusCode == 200 else {
            let dict = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            throw (dict["error"] as? String) ?? "HTTP \(httpResp.statusCode)"
        }
        applyCatalogPayload(data)
    }

    @discardableResult
    func syncAccountToThisDevice(accountId: String) async throws -> LCRestoreKeychainOutcome {
        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else {
            throw LCControlGateError.offlineOrUnreachable("lc.accounts.error.notConfigured".loc)
        }

        // 1. Pull latest decrypted .lckc + plist bundle (WS primary, direct HTTP fallback)
        let pullData: Data
        do {
            pullData = try await callControlWS(method: "account.pull_sync", payloadObj: ["accountId": accountId], timeout: 20.0)
        } catch let LCControlGateError.deniedByServer(msg, _) {
            throw msg
        } catch {
            var pullReq = makeDeviceRequest(url: buildEndpointURL(baseURL, path: "api/device/v1/accounts/pull-sync"), method: "POST", timeout: 20.0, jsonBody: true)
            pullReq.httpBody = try JSONSerialization.data(withJSONObject: ["accountId": accountId])

            let (httpData, pullResp) = try await directHTTPSession.data(for: pullReq)
            guard let pullHTTP = pullResp as? HTTPURLResponse else {
                throw "Invalid pull-sync response"
            }
            guard pullHTTP.statusCode == 200 else {
                let dict = (try? JSONSerialization.jsonObject(with: httpData) as? [String: Any]) ?? [:]
                throw (dict["error"] as? String) ?? "Pull sync failed (\(pullHTTP.statusCode))"
            }
            pullData = httpData
        }

        let bundle = try JSONDecoder().decode(LCControlPullSyncPayload.self, from: pullData)
        guard let lckcData = Data(base64Encoded: bundle.lckcB64), !lckcData.isEmpty else {
            throw "Invalid keychain archive payload from Control Center"
        }
        let prefsData = bundle.prefsB64.flatMap { Data(base64Encoded: $0) }

        // 2. Reuse existing local container if present and stopped, otherwise allocate a new isolated keychain group container
        var targetUUID: String?
        if let existing = bundle.existingContainerUuid, !existing.isEmpty,
           LCMaterialService.shared.findContainerAndApp(containerUUID: existing) != nil {
            targetUUID = existing
        }

        if targetUUID == nil && accountCatalog.isEmpty {
            try? await refreshAccountCatalog()
        }

        let outcome = try await LCMaterialService.shared.restoreKeychainArchive(
            lckcData: lckcData,
            prefsData: prefsData,
            createNewContainer: targetUUID == nil,
            targetContainerUUID: targetUUID,
            newContainerName: bundle.suggestedContainerName,
            incomingAccountId: bundle.accountId,
            expectedAppIdentifier: bundle.appIdentifier,
            catalogSnapshot: accountCatalog,
            allowHotSlotReuse: true
        )

        store.upsertBinding(LCControlBindingRecord(
            containerUuid: outcome.containerUUID,
            accountId: bundle.accountId,
            gameCode: bundle.gameCode ?? LCGameRegistry.resolveGameCode(gameCode: nil, appIdentifier: bundle.appIdentifier).rawValue,
            appIdentifier: bundle.appIdentifier,
            label: bundle.label.isEmpty ? bundle.accountId : bundle.label,
            sceneState: LCControlSceneState.idleReady.rawValue,
            leaseId: nil,
            protoLiveStage: nil,
            cooldownUntil: nil,
            blockLaunch: false,
            needsSync: false,
            statusBadgeText: "lc.control.badge.ready".loc
        ))

        // 3. Report container list & confirm sync version with Control Center (WS primary, direct HTTP fallback)
        await sendDeviceHelloNow()

        let confirmPayload: [String: Any] = [
            "accountId": bundle.accountId,
            "containerUuid": outcome.containerUUID,
            "keychainGroupId": outcome.keychainGroupId,
            "backupId": bundle.backupId,
        ]
        do {
            _ = try await callControlWS(method: "account.confirm_sync", payloadObj: confirmPayload, timeout: 12.0)
        } catch let LCControlGateError.deniedByServer(msg, _) {
            throw msg
        } catch {
            var confReq = makeDeviceRequest(url: buildEndpointURL(baseURL, path: "api/device/v1/accounts/confirm-sync"), method: "POST", timeout: 12.0, jsonBody: true)
            confReq.httpBody = try JSONSerialization.data(withJSONObject: confirmPayload)
            let (confData, confResp) = try await directHTTPSession.data(for: confReq)
            if let confHTTP = confResp as? HTTPURLResponse, !(200..<300).contains(confHTTP.statusCode) {
                let dict = (try? JSONSerialization.jsonObject(with: confData) as? [String: Any]) ?? [:]
                throw (dict["error"] as? String) ?? "Confirm sync failed (\(confHTTP.statusCode))"
            }
        }

        logEvent("Synced account \(bundle.accountId) (#\(bundle.backupId)) -> \(outcome.containerName) (shared.\(outcome.keychainGroupId))")
        try? await refreshAccountCatalog()
        return outcome
    }

    func switchAndLaunchAccount(item: LCControlAccountCatalogItem) async throws {
        var containerUUID = item.thisDeviceContainerUuid ?? ""
        let hasNativeLiveProcess: Bool = {
            if #available(iOS 16.0, *) {
                return LCUtils.liveProcessBundleIdentifier() != nil
            }
            return false
        }()
        // In single-slot Worker mode (iOS 15 TrollStore), auto-stop & reclaim the active account before switching.
        if !hasNativeLiveProcess && LCWorkerRuntime.shared.hasAvailableWorker && !LCWorkerRuntime.shared.hasFreeWorkerSlot {
            let activeOthers = LCWorkerRuntime.shared.activeContainerUUIDs.filter { $0 != containerUUID }
            for otherUUID in activeOthers {
                let otherAccountId = accountCatalog.first(where: { $0.thisDeviceContainerUuid == otherUUID })?.accountId
                    ?? store.binding(for: otherUUID)?.accountId
                    ?? ""
                guard !otherAccountId.isEmpty else {
                    throw "Another game container is running in Worker LC without a bound Control Center account. Stop it first before switching."
                }
                logEvent("Auto-stopping running worker account \(otherAccountId) (\(otherUUID)) before switching to \(item.accountId)")
                try await stopLocalContainer(containerUUID: otherUUID, accountId: otherAccountId)
            }
        }
        if !item.hasLocalContainer || item.needsSyncOnThisDevice || containerUUID.isEmpty {
            let outcome = try await syncAccountToThisDevice(accountId: item.accountId)
            containerUUID = outcome.containerUUID
        }
        guard !containerUUID.isEmpty,
              let (appModel, _) = LCMaterialService.shared.findContainerAndApp(containerUUID: containerUUID) else {
            throw LCMaterialError.containerNotFound(containerUUID)
        }
        try await appModel.runApp(multitask: true, containerFolderName: containerUUID)
        try? await refreshAccountCatalog()
    }

    func stopLocalRunningAccount(item: LCControlAccountCatalogItem) async throws {
        var containerUUID = item.thisDeviceContainerUuid ?? ""
        if containerUUID.isEmpty {
            if let matched = store.bindingsByContainer.values.first(where: { $0.accountId == item.accountId }) {
                containerUUID = matched.containerUuid
            }
        }
        guard !containerUUID.isEmpty else {
            throw "Cannot locate local running container for \(item.accountId)"
        }
        try await stopLocalContainer(containerUUID: containerUUID, accountId: item.accountId)
    }

    private func stopLocalContainer(containerUUID: String, accountId: String) async throws {
        remoteStoppingContainers.insert(containerUUID)
        defer { remoteStoppingContainers.remove(containerUUID) }

        let stopped = await MultitaskManager.terminateContainer(containerUUID, graceSeconds: 0.5)
        guard stopped else {
            throw "lc.control.error.stopTimeout".loc
        }
        try? await Task.sleep(nanoseconds: 500_000_000)

        let snap = try await LCMaterialService.shared.exportContainerMaterial(containerUUID: containerUUID, requireStopped: true)
        let heldLease = activeLocalLeases.removeValue(forKey: containerUUID) ?? store.binding(for: containerUUID)?.leaseId ?? ""
        let heldEpoch = activeLocalLeaseEpochs.removeValue(forKey: containerUUID) ?? store.binding(for: containerUUID)?.leaseEpoch ?? 0
        let reqId = "ios-stop-\(UUID().uuidString)"
        let relOutcome = await postReleaseLeaseHTTP(
            requestId: reqId,
            containerUUID: containerUUID,
            accountId: accountId,
            leaseId: heldLease,
            leaseEpoch: heldEpoch,
            abortedLaunch: false,
            lckcData: snap.lckcData,
            prefsData: snap.prefsData,
            appVersion: snap.appVersion
        )
        switch relOutcome {
        case .networkFailed, .legacyEpochRequired:
            store.enqueuePendingRelease(LCControlPendingReleaseItem(
                requestId: reqId,
                serverEndpointKey: store.currentServerEndpointKey,
                containerUuid: containerUUID,
                accountId: accountId,
                appIdentifier: snap.bundleIdentifier,
                leaseId: heldLease,
                leaseEpoch: heldEpoch > 0 ? heldEpoch : nil,
                abortedLaunch: false,
                lckcB64: snap.lckcData.base64EncodedString(),
                prefsB64: snap.prefsData?.base64EncodedString(),
                appVersion: snap.appVersion,
                createdAtUnix: Int64(Date().timeIntervalSince1970)
            ))
            throw "Failed to release lease immediately; credentials have been queued locally and will auto-sync on reconnect."
        case .rejectedPermanently(let code, let msg):
            await sendDeviceHelloNow()
            try? await refreshAccountCatalog()
            logEvent("Stop release rejected permanently (\(code)) for \(accountId): \(msg)")
            throw msg
        case .released(let backupSaved, let backupId):
            await sendDeviceHelloNow()
            try? await refreshAccountCatalog()
            if !backupSaved {
                let warn = "lc.control.error.backupNotSaved".loc
                lastSyncWarning = warn
                logEvent("Lease released for \(accountId), but server skipped saving backup")
                throw warn
            }
            lastSyncWarning = nil
            logEvent("Stopped \(accountId) & archived backup #\(backupId)")
        }
    }

    func reclaimAccountFromOtherDevice(accountId: String) async throws {
        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else {
            throw LCControlGateError.offlineOrUnreachable("lc.accounts.error.notConfigured".loc)
        }
        do {
            _ = try await callControlWS(method: "account.reclaim", payloadObj: ["accountId": accountId], timeout: 35.0)
            try? await refreshAccountCatalog()
            return
        } catch let LCControlGateError.deniedByServer(msg, _) {
            throw msg
        } catch {
            // Fall through to direct proxy-free HTTP fallback
        }

        var req = makeDeviceRequest(url: buildEndpointURL(baseURL, path: "api/device/v1/accounts/reclaim"), method: "POST", timeout: 35.0, jsonBody: true)
        req.httpBody = try JSONSerialization.data(withJSONObject: ["accountId": accountId])

        let (data, resp) = try await directHTTPSession.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse else {
            throw "Invalid reclaim response"
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            let dict = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            throw (dict["error"] as? String) ?? "Reclaim failed (\(httpResp.statusCode))"
        }
        try? await refreshAccountCatalog()
    }

    func registerLocalContainerToPool(containerUUID: String, customLabel: String?) async throws -> Int64 {
        let snap = try await LCMaterialService.shared.exportContainerMaterial(containerUUID: containerUUID, requireStopped: true)
        let trimmed = (customLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSnap = LCMaterialSnapshot(
            containerUUID: snap.containerUUID,
            containerName: trimmed.isEmpty ? snap.containerName : trimmed,
            bundleIdentifier: snap.bundleIdentifier,
            appVersion: snap.appVersion,
            lckcData: snap.lckcData,
            prefsData: snap.prefsData
        )
        let existingAccId = store.binding(for: containerUUID)?.accountId ?? ""
        let backupId = try await uploadMaterialViaHTTP(snap: effectiveSnap, accountId: existingAccId, trigger: "manual")
        lastSyncWarning = nil
        await sendDeviceHelloNow()
        try? await refreshAccountCatalog()
        return backupId
    }

    // MARK: - Transport Helpers (WS Primary + Direct HTTP Fallback) & Offline Spool

    private enum ReleaseLeaseOutcome {
        case released(backupSaved: Bool, backupId: Int64)
        case rejectedPermanently(code: String, message: String)
        case legacyEpochRequired(message: String)
        case networkFailed
    }

    private var legacyEpochPreservedItemIds: Set<String> = []

    private static let permanentReleaseErrorCodes: Set<String> = [
        "stale_lease",
        "already_released",
        "lease_id_required",
        "lease_expired",
        "lease_owner_mismatch",
        "binding_mismatch",
        "account_banned",
    ]

    private func postReleaseLeaseHTTP(
        requestId: String = "ios-rel-\(UUID().uuidString)",
        containerUUID: String,
        accountId: String,
        leaseId: String,
        leaseEpoch: Int64 = 0,
        abortedLaunch: Bool,
        lckcData: Data?,
        prefsData: Data?,
        appVersion: String
    ) async -> ReleaseLeaseOutcome {
        var payload: [String: Any] = [
            "requestId": requestId,
            "containerUuid": containerUUID,
            "accountId": accountId,
            "leaseId": leaseId,
            "abortedLaunch": abortedLaunch,
            "appVersion": appVersion,
        ]
        if leaseEpoch > 0 {
            payload["leaseEpoch"] = leaseEpoch
        }
        if let lckcData {
            payload["lckcB64"] = lckcData.base64EncodedString()
        }
        if let prefsData {
            payload["prefsB64"] = prefsData.base64EncodedString()
        }

        let parseReleaseDict: ([String: Any]) -> ReleaseLeaseOutcome = { dict in
            if let released = dict["released"] as? Bool, !released {
                let code = (dict["code"] as? String) ?? ""
                let msg = (dict["error"] as? String) ?? "Release denied"
                if code == "lease_epoch_required" {
                    return .legacyEpochRequired(message: msg)
                }
                if Self.permanentReleaseErrorCodes.contains(code) {
                    return .rejectedPermanently(code: code, message: msg)
                }
                return .networkFailed
            }
            let matUpload = dict["materialUpload"] as? [String: Any]
            let backupId = (matUpload?["backupId"] as? NSNumber)?.int64Value ?? 0
            return .released(backupSaved: backupId > 0, backupId: backupId)
        }

        do {
            let wsData = try await callControlWS(method: "lease.release", payloadObj: payload, timeout: 15.0)
            let dict = (try? JSONSerialization.jsonObject(with: wsData) as? [String: Any]) ?? [:]
            return parseReleaseDict(dict)
        } catch let LCControlGateError.deniedByServer(msg, code) {
            if code == "lease_epoch_required" {
                return .legacyEpochRequired(message: msg)
            }
            if let code, Self.permanentReleaseErrorCodes.contains(code) {
                return .rejectedPermanently(code: code, message: msg)
            }
        } catch {
            // Fall through to proxy-free HTTP fallback on transport error
        }

        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else { return .networkFailed }
        var req = makeDeviceRequest(url: buildEndpointURL(baseURL, path: "api/device/v1/leases/release"), method: "POST", timeout: 15.0, jsonBody: true)
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        guard let (data, resp) = try? await directHTTPSession.data(for: req),
              let httpResp = resp as? HTTPURLResponse else {
            return .networkFailed
        }
        let dict = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if !(200..<300).contains(httpResp.statusCode) {
            let code = (dict["code"] as? String) ?? ""
            let msg = (dict["error"] as? String) ?? "HTTP \(httpResp.statusCode)"
            if code == "lease_epoch_required" {
                return .legacyEpochRequired(message: msg)
            }
            if Self.permanentReleaseErrorCodes.contains(code) {
                return .rejectedPermanently(code: code, message: msg)
            }
            return .networkFailed
        }
        return parseReleaseDict(dict)
    }

    private func uploadMaterialViaHTTP(snap: LCMaterialSnapshot, accountId: String, trigger: String) async throws -> Int64 {
        var body: [String: Any] = [
            "accountId": accountId,
            "appIdentifier": snap.bundleIdentifier,
            "containerUuid": snap.containerUUID,
            "containerName": snap.containerName,
            "appVersion": snap.appVersion,
            "lckcB64": snap.lckcData.base64EncodedString(),
            "captureTrigger": trigger,
            "autoAssociate": true,
        ]
        if let prefsData = snap.prefsData {
            body["prefsB64"] = prefsData.base64EncodedString()
        }

        do {
            let wsData = try await callControlWS(method: "material.upload", payloadObj: body, timeout: 20.0)
            let dict = (try? JSONSerialization.jsonObject(with: wsData) as? [String: Any]) ?? [:]
            let backupId = (dict["backupId"] as? NSNumber)?.int64Value ?? 0
            guard backupId > 0 else {
                throw "lc.control.error.backupNotSaved".loc
            }
            return backupId
        } catch let LCControlGateError.deniedByServer(msg, _) {
            throw msg
        } catch {
            // Fall through to direct proxy-free HTTP fallback
        }

        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else {
            throw LCControlGateError.offlineOrUnreachable("Control Center is not configured")
        }
        var req = makeDeviceRequest(url: buildEndpointURL(baseURL, path: "api/device/v1/materials/upload"), method: "POST", timeout: 20.0, jsonBody: true)
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await directHTTPSession.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse else {
            throw "Invalid upload response"
        }
        let dict = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard (200..<300).contains(httpResp.statusCode) else {
            throw (dict["error"] as? String) ?? "Upload failed (\(httpResp.statusCode))"
        }
        let backupId = (dict["backupId"] as? NSNumber)?.int64Value ?? 0
        guard backupId > 0 else {
            throw "lc.control.error.backupNotSaved".loc
        }
        return backupId
    }

    private func downloadBackupArchive(backupId: Int64) async throws -> (lckc: Data, prefs: Data?) {
        do {
            let wsData = try await callControlWS(method: "backup.download", payloadObj: ["backupId": backupId], timeout: 20.0)
            let dict = (try? JSONSerialization.jsonObject(with: wsData) as? [String: Any]) ?? [:]
            if let lckcB64 = dict["lckcB64"] as? String, let lckc = Data(base64Encoded: lckcB64), !lckc.isEmpty {
                let prefs = (dict["prefsB64"] as? String).flatMap { Data(base64Encoded: $0) }
                return (lckc, prefs)
            }
        } catch let LCControlGateError.deniedByServer(msg, _) {
            throw msg
        } catch {
            // Fall through to direct proxy-free HTTP fallback
        }

        guard store.isConfigured, let baseURL = store.normalizedHTTPBaseURL else {
            throw LCControlGateError.offlineOrUnreachable("Control Center is not configured")
        }
        let dlURL = buildEndpointURL(baseURL, path: "api/device/v1/backups/download", queryItems: [
            URLQueryItem(name: "backupId", value: String(backupId))
        ])
        let req = makeDeviceRequest(url: dlURL, method: "GET", timeout: 20.0)
        let (data, resp) = try await directHTTPSession.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse, httpResp.statusCode == 200 else {
            let dict = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            throw (dict["error"] as? String) ?? "Failed to download keychain archive #\(backupId)"
        }
        return (data, nil)
    }

    private func flushPendingReleases() async {
        guard !isFlushingPendingReleases else { return }
        let activeServerKey = store.currentServerEndpointKey
        guard store.isConfigured, !activeServerKey.isEmpty else { return }
        let items = store.snapshotPendingReleases(forServerKey: activeServerKey)
        guard !items.isEmpty else { return }
        isFlushingPendingReleases = true
        defer { isFlushingPendingReleases = false }
        for item in items {
            let lckc = item.lckcB64.flatMap { Data(base64Encoded: $0) }
            let prefs = item.prefsB64.flatMap { Data(base64Encoded: $0) }
            // P1-3：兼容旧版离线释放队列（缺失 leaseEpoch）：先尝试从当前绑定快照补齐同 leaseId 的 leaseEpoch
            var effectiveEpoch = item.leaseEpoch ?? 0
            if effectiveEpoch <= 0,
               let binding = store.binding(for: item.containerUuid),
               binding.leaseId == item.leaseId,
               let bindingEpoch = binding.leaseEpoch, bindingEpoch > 0 {
                effectiveEpoch = bindingEpoch
            }
            let outcome = await postReleaseLeaseHTTP(
                requestId: item.effectiveRequestId,
                containerUUID: item.containerUuid,
                accountId: item.accountId,
                leaseId: item.leaseId,
                leaseEpoch: effectiveEpoch,
                abortedLaunch: item.abortedLaunch,
                lckcData: lckc,
                prefsData: prefs,
                appVersion: item.appVersion
            )
            switch outcome {
            case .networkFailed:
                continue
            case .legacyEpochRequired(let msg):
                // 严禁直接丢弃旧版离线队列里的待回传凭据材料！先将 .lckc/plist 安全备份入库，保留队列项待补齐 epoch 或管理员回收
                if let lckc, !item.abortedLaunch, !legacyEpochPreservedItemIds.contains(item.effectiveItemId) {
                    let resolvedBundleId = item.appIdentifier
                        ?? LCMaterialService.shared.findContainerAndApp(containerUUID: item.containerUuid)?.0.bundleIdentifier
                        ?? store.binding(for: item.containerUuid)?.resolvedBundleIdentifier
                        ?? LCGameRegistry.wos.bundleIdentifier
                    let snap = LCMaterialSnapshot(
                        containerUUID: item.containerUuid,
                        containerName: item.containerUuid,
                        bundleIdentifier: resolvedBundleId,
                        appVersion: item.appVersion,
                        lckcData: lckc,
                        prefsData: prefs
                    )
                    if let savedBackupId = try? await uploadMaterialViaHTTP(snap: snap, accountId: item.accountId, trigger: "legacy_offline_recovery") {
                        legacyEpochPreservedItemIds.insert(item.effectiveItemId)
                        logEvent("Preserved legacy offline release material for \(item.accountId) as backup #\(savedBackupId) (awaiting leaseEpoch/admin recovery)")
                    }
                }
                lastSyncWarning = msg
                logEvent("Deferred legacy offline release (missing leaseEpoch) for \(item.accountId): \(msg)")
            case .rejectedPermanently(let code, let msg):
                legacyEpochPreservedItemIds.remove(item.effectiveItemId)
                store.removePendingRelease(id: item.effectiveItemId)
                logEvent("Discarded stale offline release (\(code)) for \(item.accountId): \(msg)")
            case .released(let backupSaved, let backupId):
                legacyEpochPreservedItemIds.remove(item.effectiveItemId)
                store.removePendingRelease(id: item.effectiveItemId)
                if lckc != nil && !item.abortedLaunch && !backupSaved {
                    lastSyncWarning = "lc.control.error.backupNotSaved".loc
                    logEvent("Flushed release for \(item.accountId), but server skipped saving backup")
                } else {
                    logEvent("Flushed queued offline release for \(item.accountId)" + (backupId > 0 ? " (#\(backupId))" : ""))
                }
            }
        }
    }

    // MARK: - Notification Observers

    @objc private func handleAppWillEnterForeground() {
        ensureConnected()
        Task {
            await retryDeferredLockedExitsIfUnlocked()
            await sendDeviceHelloNow()
        }
    }

    @objc private func handleProtectedDataDidBecomeAvailable() {
        Task { await retryDeferredLockedExitsIfUnlocked() }
    }

    private func retryDeferredLockedExitsIfUnlocked() async {
        guard UIApplication.shared.isProtectedDataAvailable, !deferredLockedExits.isEmpty else { return }
        let pending = deferredLockedExits
        for (uuid, info) in pending {
            guard !MultitaskManager.isUsing(container: uuid) else {
                deferredLockedExits.removeValue(forKey: uuid)
                continue
            }
            deferredLockedExits.removeValue(forKey: uuid)
            await finalizeExitExportAndRelease(containerUUID: uuid, accountId: info.accountId, heldLease: info.leaseId, heldEpoch: info.leaseEpoch)
        }
    }

    @objc private func handleContainerDidStart(_ note: Notification) {
        guard let uuid = note.userInfo?["containerUUID"] as? String else { return }
        deferredLockedExits.removeValue(forKey: uuid)
        store.touchSlotUsed(uuid)
        let pid = (note.userInfo?["pid"] as? Int) ?? 0
        Task {
            guard let task = wsTask, connectionState == .connected else { return }
            if let payload = try? JSONSerialization.data(withJSONObject: [
                "containerUuid": uuid,
                "isRunning": true,
                "runningPid": pid,
            ]) {
                try? await sendEnvelope(LCControlWSEnvelope(type: "event", method: "container.state_changed", payload: payload), on: task)
            }
        }
    }

    @objc private func handleContainerDidExit(_ note: Notification) {
        guard let uuid = note.userInfo?["containerUUID"] as? String else { return }
        store.touchSlotUsed(uuid)
        guard !remoteStoppingContainers.contains(uuid) else { return }
        guard let binding = store.binding(for: uuid) else { return }

        let heldLease = activeLocalLeases.removeValue(forKey: uuid) ?? binding.leaseId ?? ""
        let heldEpoch = activeLocalLeaseEpochs.removeValue(forKey: uuid) ?? binding.leaseEpoch ?? 0
        Task {
            // Wait 500ms for LiveProcess & cfprefsd to finish flushing preferences and Keychain items
            try? await Task.sleep(nanoseconds: 500_000_000)
            await finalizeExitExportAndRelease(containerUUID: uuid, accountId: binding.accountId, heldLease: heldLease, heldEpoch: heldEpoch)
        }
    }

    private func finalizeExitExportAndRelease(containerUUID uuid: String, accountId: String, heldLease: String, heldEpoch: Int64) async {
        var snap: LCMaterialSnapshot? = nil
        do {
            snap = try await LCMaterialService.shared.exportContainerMaterial(containerUUID: uuid, requireStopped: true)
        } catch LCMaterialError.deviceLocked {
            deferredLockedExits[uuid] = (accountId: accountId, leaseId: heldLease, leaseEpoch: heldEpoch)
            lastSyncWarning = "lc.control.error.deviceLocked".loc
            logEvent("Game exited while device locked -> deferred backup & lease release until unlock (\(accountId))")
            return
        } catch {
            lastSyncWarning = error.localizedDescription
            logEvent("Game exited export failed (\(accountId)): \(error.localizedDescription)")
        }

        let reqId = "ios-exit-\(UUID().uuidString)"
        let outcome = await postReleaseLeaseHTTP(
            requestId: reqId,
            containerUUID: uuid,
            accountId: accountId,
            leaseId: heldLease,
            leaseEpoch: heldEpoch,
            abortedLaunch: false,
            lckcData: snap?.lckcData,
            prefsData: snap?.prefsData,
            appVersion: snap?.appVersion ?? ""
        )
        switch outcome {
        case .networkFailed, .legacyEpochRequired:
            store.enqueuePendingRelease(LCControlPendingReleaseItem(
                requestId: reqId,
                serverEndpointKey: store.currentServerEndpointKey,
                containerUuid: uuid,
                accountId: accountId,
                appIdentifier: snap?.bundleIdentifier ?? store.binding(for: uuid)?.resolvedBundleIdentifier,
                leaseId: heldLease,
                leaseEpoch: heldEpoch > 0 ? heldEpoch : nil,
                abortedLaunch: false,
                lckcB64: snap?.lckcData.base64EncodedString(),
                prefsB64: snap?.prefsData?.base64EncodedString(),
                appVersion: snap?.appVersion ?? "",
                createdAtUnix: Int64(Date().timeIntervalSince1970)
            ))
            logEvent("Game exited offline/deferred -> queued credentials & lease release for \(accountId)")
        case .rejectedPermanently(let code, let msg):
            logEvent("Game exited -> ignored stale lease (\(code)) for \(accountId): \(msg)")
            await sendDeviceHelloNow()
        case .released(let backupSaved, let backupId):
            if snap != nil && backupSaved {
                lastSyncWarning = nil
                logEvent("Game exited -> uploaded fresh .lckc/plist (#\(backupId)) & released lease (\(accountId))")
            } else {
                lastSyncWarning = "lc.control.error.backupNotSaved".loc
                logEvent("Game exited -> lease released WITHOUT saving fresh backup (\(accountId))")
            }
            await sendDeviceHelloNow()
        }
    }

    private func logEvent(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        lastEventLog = "[\(formatter.string(from: Date()))] \(text)"
        NSLog("[LCControl] %@", text)
    }
}
