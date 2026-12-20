//
//  LCControlModels.swift
//  LiveContainerSwiftUI
//
//  Data models and JSON-RPC wire contracts for the remote Control Center linkage.
//

import Foundation

enum LCControlSceneState: String, Codable {
    case noMaterial = "no_material"
    case idleReady = "idle_ready"
    case phoneActive = "phone_active"
    case phoneOrphaned = "phone_orphaned"
    case serverActive = "server_active"
    case cooldown = "cooldown"
    case blocked = "blocked"
}

struct LCControlBindingRecord: Codable, Equatable {
    var containerUuid: String
    var accountId: String
    var gameCode: String? = nil
    var appIdentifier: String? = nil
    var label: String
    var sceneState: String
    var integrationMode: String? = nil
    var bindingStatus: String? = nil
    var protoSyncStatus: String? = nil
    var leaseId: String? = nil
    var leaseEpoch: Int64? = nil
    var protoLiveStage: String? = nil
    var cooldownUntil: String? = nil
    var blockLaunch: Bool
    var needsSync: Bool? = nil
    var statusBadgeText: String

    var resolvedGameCode: LCManagedGameCode {
        LCGameRegistry.resolveGameCode(gameCode: gameCode, appIdentifier: appIdentifier)
    }

    var resolvedBundleIdentifier: String {
        LCGameRegistry.resolveBundleIdentifier(gameCode: gameCode, appIdentifier: appIdentifier)
    }
}

struct LCControlAccountCatalogItem: Codable, Identifiable, Equatable {
    var id: String { accountId }
    var accountId: String
    var gameCode: String? = nil
    var appIdentifier: String? = nil
    var label: String
    var fpid: String?
    var uid: Int64?
    var homeKid: Int?
    var furnaceLv: Int?
    var gameLanguage: String?
    var loginStatus: String?
    var countryCode: String?
    var gameId: String?
    var loginServerRoute: String?
    var lastLoginAt: String?
    var lastLoginMethod: String?
    var lastLoginDeviceId: String?
    var lastLoginDeviceName: String?
    var lastLoginOnThisDevice: Bool?
    var roleCreatedAt: String?
    var createdAt: String?
    var sceneState: String
    var statusText: String
    var leaseOwner: String
    var activeDeviceId: String?
    var activeDeviceName: String?
    var activeDeviceOnline: Bool
    var isActiveOnThisDevice: Bool
    var isActiveOnOtherDevice: Bool
    var isProtoCrawling: Bool
    var integrationMode: String?
    var bindingStatus: String?
    var protoSyncStatus: String?
    var protoUnavailable: Bool?
    var protoStatus: String?
    var protoLiveStage: String?
    var cooldownUntil: String?
    var retryAfterSec: Int?
    var currentBackupId: Int64?
    var latestBackupAt: String?
    var latestSourceDeviceId: String?
    var latestSourceDeviceName: String?
    var backupTeamIdentifier: String?
    var teamCompatible: Bool
    var thisDeviceContainerUuid: String?
    var thisDeviceGroupId: Int
    var thisDeviceSyncedBackupId: Int64?
    var hasLocalContainer: Bool
    var needsSyncOnThisDevice: Bool
    var canLaunchNow: Bool
    var canSyncNow: Bool

    var resolvedGameCode: LCManagedGameCode {
        LCGameRegistry.resolveGameCode(gameCode: gameCode, appIdentifier: appIdentifier)
    }

    var resolvedBundleIdentifier: String {
        LCGameRegistry.resolveBundleIdentifier(gameCode: gameCode, appIdentifier: appIdentifier)
    }

    var cooldownDate: Date? {
        Self.parseISO8601(cooldownUntil)
    }

    var lastLoginDate: Date? {
        Self.parseISO8601(lastLoginAt)
    }

    var roleCreatedDate: Date? {
        Self.parseISO8601(roleCreatedAt)
    }

    var createdDate: Date? {
        Self.parseISO8601(createdAt)
    }

    var latestBackupDate: Date? {
        Self.parseISO8601(latestBackupAt)
    }

    static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return d }
        let f2 = ISO8601DateFormatter()
        return f2.date(from: raw)
    }
}

struct LCControlPullSyncPayload: Codable {
    var accountId: String
    var gameCode: String? = nil
    var label: String
    var backupId: Int64
    var appIdentifier: String
    var teamIdentifier: String
    var existingContainerUuid: String?
    var suggestedContainerName: String
    var lckcB64: String
    var prefsB64: String?
}

struct LCControlPendingReleaseItem: Codable, Identifiable {
    var id: String { effectiveItemId }
    var itemId: String?
    var requestId: String?
    var serverEndpointKey: String?
    var containerUuid: String
    var accountId: String
    var appIdentifier: String? = nil
    var leaseId: String
    var leaseEpoch: Int64?
    var abortedLaunch: Bool
    var lckcB64: String?
    var prefsB64: String?
    var appVersion: String
    var createdAtUnix: Int64

    var effectiveItemId: String {
        if let itemId, !itemId.isEmpty {
            return itemId
        }
        return "\(containerUuid)-\(createdAtUnix)"
    }

    var effectiveRequestId: String {
        if let requestId, !requestId.isEmpty {
            return requestId
        }
        return "ios-rel-\(effectiveItemId)"
    }

    init(
        itemId: String = UUID().uuidString,
        requestId: String? = nil,
        serverEndpointKey: String? = nil,
        containerUuid: String,
        accountId: String,
        appIdentifier: String? = nil,
        leaseId: String,
        leaseEpoch: Int64? = nil,
        abortedLaunch: Bool,
        lckcB64: String?,
        prefsB64: String?,
        appVersion: String,
        createdAtUnix: Int64
    ) {
        self.itemId = itemId
        self.requestId = requestId ?? "ios-rel-\(itemId)"
        self.serverEndpointKey = serverEndpointKey
        self.containerUuid = containerUuid
        self.accountId = accountId
        self.appIdentifier = appIdentifier
        self.leaseId = leaseId
        self.leaseEpoch = leaseEpoch
        self.abortedLaunch = abortedLaunch
        self.lckcB64 = lckcB64
        self.prefsB64 = prefsB64
        self.appVersion = appVersion
        self.createdAtUnix = createdAtUnix
    }
}

struct LCControlContainerSnapshot: Codable {
    var containerUuid: String
    var containerName: String
    var appIdentifier: String
    var appVersion: String
    var isShared: Bool
    var keychainGroupId: Int
    var isRunning: Bool
    var runningPid: Int
}

struct LCControlDeviceHelloPayload: Codable {
    var deviceModel: String
    var osVersion: String
    var appVersion: String
    var teamIdentifier: String
    var liveProcessReady: Bool
    var egressIp: String
    var containers: [LCControlContainerSnapshot]
}

struct LCControlWSEnvelope: Codable {
    var type: String
    var id: String?
    var method: String?
    var ok: Bool?
    var error: String?
    var ts: Int64
    var payload: Data?

    private enum CodingKeys: String, CodingKey {
        case type, id, method, ok, error, ts, payload
    }

    init(type: String, id: String? = nil, method: String? = nil, ok: Bool? = nil, error: String? = nil, ts: Int64 = Int64(Date().timeIntervalSince1970), payload: Data? = nil) {
        self.type = type
        self.id = id
        self.method = method
        self.ok = ok
        self.error = error
        self.ts = ts
        self.payload = payload
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        method = try container.decodeIfPresent(String.self, forKey: .method)
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        ts = (try? container.decode(Int64.self, forKey: .ts)) ?? 0
        if let rawVal = try? container.decode(LCJSONAny.self, forKey: .payload) {
            payload = try? JSONEncoder().encode(rawVal)
        } else {
            payload = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encodeIfPresent(method, forKey: .method)
        try container.encodeIfPresent(ok, forKey: .ok)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encode(ts, forKey: .ts)
        if let payload, let anyVal = try? JSONDecoder().decode(LCJSONAny.self, from: payload) {
            try container.encode(anyVal, forKey: .payload)
        }
    }
}

/// Arbitrary JSON value wrapper used to preserve nested `payload` objects inside `LCControlWSEnvelope`.
enum LCJSONAny: Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: LCJSONAny])
    case array([LCJSONAny])
    case null

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let b = try? single.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? single.decode(Double.self) {
            self = .number(n)
        } else if let s = try? single.decode(String.self) {
            self = .string(s)
        } else if let obj = try? single.decode([String: LCJSONAny].self) {
            self = .object(obj)
        } else if let arr = try? single.decode([LCJSONAny].self) {
            self = .array(arr)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .null: try single.encodeNil()
        case .bool(let b): try single.encode(b)
        case .number(let n):
            if n.rounded() == n && abs(n) < Double(Int64.max) {
                try single.encode(Int64(n))
            } else {
                try single.encode(n)
            }
        case .string(let s): try single.encode(s)
        case .object(let obj): try single.encode(obj)
        case .array(let arr): try single.encode(arr)
        }
    }
}

/// Local reader for `Library/Preferences/com.gof.global.plist` so local containers immediately display
/// Kingdom ID, Chief UID, FPID, Furnace Level, and Region even before uploading to Control Center.
struct LCLocalGamePrefsProfile: Equatable {
    var kingdomId: Int?
    var uid: Int64?
    var fpid: String?
    var furnaceLv: Int?
    var gameLanguage: String?
    var countryCode: String?
    var loginStatus: String?
    var lastLoginAt: Date?
    var roleCreatedAt: Date?

    var hasValidGameAccount: Bool {
        (fpid?.isEmpty == false) || (uid ?? 0) > 0 || (kingdomId ?? 0) > 0
    }

    static func read(from containerURL: URL, bundleIdentifier: String = "com.gof.global") -> LCLocalGamePrefsProfile? {
        let plistURL = containerURL
            .appendingPathComponent("Library/Preferences")
            .appendingPathComponent("\(bundleIdentifier).plist")
        guard let raw = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return nil
        }

        func int64Val(_ any: Any?) -> Int64? {
            if let n = any as? NSNumber { return n.int64Value }
            if let s = any as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if let i = Int64(t) { return i }
                if let d = Double(t) { return Int64(d) }
            }
            return nil
        }

        func intVal(_ any: Any?) -> Int? {
            int64Val(any).map { Int($0) }
        }

        func strVal(_ any: Any?) -> String? {
            if let s = any as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            if let n = any as? NSNumber { return n.stringValue }
            return nil
        }

        var kid: Int? = nil
        if let k = intVal(dict["__KEY_KINGDOM__"]), k > 0 {
            kid = k
        } else if let srv = intVal(dict["UserInfoUpdate_ServerId"]), srv > 0 {
            kid = srv
        }

        var fpid = strVal(dict["FunplusAccount_fpid"])
        var gameLang = strVal(dict["cg-language"])
        var uidWeights: [Int64: Int] = [:]
        var uidLawTS: [Int64: Int64] = [:]
        var fallbackFPID: Int64 = 0
        let minPlausible: Int64 = 1_577_836_800 // 2020-01-01
        let maxPlausible: Int64 = Int64(Date().timeIntervalSince1970) + 86_400 * 30

        for key in dict.keys {
            if key.hasPrefix("USER_SETTING_"),
               let val = Int64(key.dropFirst("USER_SETTING_".count)), val > 0 {
                uidWeights[val, default: 0] += 2
            } else if key.hasPrefix("SURVIVOR_LAW_POINT_TIME"),
                      let val = Int64(key.dropFirst("SURVIVOR_LAW_POINT_TIME".count)), val > 0 {
                uidWeights[val, default: 0] += 1
                if let ts = int64Val(dict[key]), ts >= minPlausible && ts <= maxPlausible {
                    uidLawTS[val] = ts
                }
            } else if fpid == nil, key.hasPrefix("diandian_level_up_"),
                      let val = Int64(key.dropFirst("diandian_level_up_".count)), val > fallbackFPID {
                fallbackFPID = val
            }
            if gameLang == nil && key.hasPrefix("CGSDK_CS_Lang_") {
                let rest = key.dropFirst("CGSDK_CS_Lang_".count)
                if let idx = rest.firstIndex(of: "_") {
                    let candidate = String(rest[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty { gameLang = candidate }
                }
            }
        }
        if fpid == nil && fallbackFPID > 0 {
            fpid = String(fallbackFPID)
        }

        let bestUID = uidWeights.max { a, b in
            if a.value != b.value { return a.value < b.value }
            return a.key < b.key
        }?.key

        var furnace: Int? = nil
        let cityLevelKeys = [
            "Login_BG_Prefab_Furnace_Lv",
            "Login_BG_Prefab_Town_Lv",
            "Login_BG_Prefab_City_Lv",
            "TownCenter_Lv",
            "City_Lv",
        ]
        for key in cityLevelKeys {
            if let lv = intVal(dict[key]), lv > 0 {
                furnace = lv
                break
            }
        }
        if furnace == nil, let bg = strVal(dict["Launch_BG_Prefab_Name"]) {
            for marker in ["CityLv", "TownLv", "CastleLv", "FurnaceLv"] {
                if let range = bg.range(of: marker) {
                    let tail = bg[range.upperBound...]
                    let digits = tail.prefix { $0.isNumber }
                    if let lv = Int(digits), lv > 0 {
                        furnace = lv
                        break
                    }
                }
            }
        }

        var latestLoginSec: Int64 = 0
        func considerTS(_ sec: Int64?) {
            guard let sec, sec >= minPlausible && sec <= maxPlausible, sec > latestLoginSec else { return }
            latestLoginSec = sec
        }
        if let bestUID { considerTS(uidLawTS[bestUID]) }
        for ts in uidLawTS.values { considerTS(ts) }
        if let expTS = int64Val(dict["FunplusAccount_session_expire_ts"]), expTS > 315_576_000 + minPlausible {
            considerTS(expTS - 315_576_000)
        }
        considerTS(int64Val(dict["FunplusAccount_first_open_time"]))
        let lastLoginDate = latestLoginSec > 0 ? Date(timeIntervalSince1970: TimeInterval(latestLoginSec)) : nil

        var roleCreatedDate: Date? = nil
        if var createRaw = int64Val(dict["fp_uid_create_ts"]), createRaw > 0 {
            if createRaw > 100_000_000_000 { createRaw /= 1000 }
            if createRaw >= minPlausible && createRaw <= maxPlausible {
                roleCreatedDate = Date(timeIntervalSince1970: TimeInterval(createRaw))
            }
        }

        let cc = strVal(dict["__KEY_COUNTRY_CODE__"])?.uppercased()
        let status = strVal(dict["funplus_account_login_status"])

        return LCLocalGamePrefsProfile(
            kingdomId: kid,
            uid: bestUID,
            fpid: fpid,
            furnaceLv: furnace,
            gameLanguage: gameLang,
            countryCode: cc,
            loginStatus: status,
            lastLoginAt: lastLoginDate,
            roleCreatedAt: roleCreatedDate
        )
    }
}

struct LCControlKingdomItem: Codable, Identifiable, Equatable {
    var id: Int { kingdomId }
    var kingdomId: Int
    var name: String?
    var languageId: Int?
    var languageKey: String?
    var flagId: Int?
    var migrantState: Int?
    var mergedIntoKid: Int?
    var isNewDiscovered: Bool?
    var registeredChiefCount: Int?

    var positiveRegisteredChiefCount: Int {
        max(0, registeredChiefCount ?? 0)
    }

    private static let allianceLanguageKeyByID: [Int: String] = [
        2: "en",
        3: "ru",
        4: "de",
        5: "fr",
        6: "ko",
        7: "ja",
        8: "it",
        9: "zh_tw",
        10: "pl",
        11: "pt",
        13: "id",
        14: "th",
        16: "es",
        17: "tr",
        19: "arab",
        21: "zh_cn",
    ]

    private static let shortBadgeByKey: [String: String] = [
        "en": "EN",
        "ru": "RU",
        "de": "DE",
        "fr": "FR",
        "ko": "KO",
        "ja": "JA",
        "it": "IT",
        "pl": "PL",
        "pt": "PT",
        "id": "ID",
        "th": "TH",
        "es": "ES",
        "tr": "TR",
        "arab": "AR",
    ]

    var resolvedLanguageKey: String {
        let trimmed = (languageKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        guard let languageId else { return "" }
        return Self.allianceLanguageKeyByID[languageId] ?? ""
    }

    var shortLanguageBadge: String? {
        let key = resolvedLanguageKey
        if key == "zh_cn" {
            return "lc.accounts.lang.short.zh_cn".loc
        }
        if key == "zh_tw" {
            return "lc.accounts.lang.short.zh_tw".loc
        }
        if let badge = Self.shortBadgeByKey[key] {
            return badge
        }
        if key.isEmpty && languageId == 1 {
            return "lc.accounts.lang.short.all".loc
        }
        return nil
    }

    var displayLanguageName: String? {
        let key = resolvedLanguageKey
        if !key.isEmpty && (key == "zh_cn" || key == "zh_tw" || Self.shortBadgeByKey[key] != nil) {
            return "lc.accounts.kingdom.lang.\(key)".loc
        }
        if key.isEmpty && languageId == 1 {
            return "lc.accounts.kingdom.lang.all".loc
        }
        return nil
    }

    static func localizedSearchMap() -> [String: (badge: String, display: String)] {
        var map: [String: (badge: String, display: String)] = [:]
        map["all"] = (
            "lc.accounts.lang.short.all".loc.lowercased(),
            "lc.accounts.kingdom.lang.all".loc.lowercased()
        )
        map["zh_cn"] = (
            "lc.accounts.lang.short.zh_cn".loc.lowercased(),
            "lc.accounts.kingdom.lang.zh_cn".loc.lowercased()
        )
        map["zh_tw"] = (
            "lc.accounts.lang.short.zh_tw".loc.lowercased(),
            "lc.accounts.kingdom.lang.zh_tw".loc.lowercased()
        )
        for (key, badge) in shortBadgeByKey {
            map[key] = (
                badge.lowercased(),
                "lc.accounts.kingdom.lang.\(key)".loc.lowercased()
            )
        }
        return map
    }
}

struct LCControlKingdomCatalogResponse: Codable {
    var version: String
    var maxKingdomId: Int
    var totalCount: Int?
    var syncedAt: String?
    var kingdoms: [LCControlKingdomItem]
}
