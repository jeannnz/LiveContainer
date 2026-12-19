//
//  LCWOSGiftRedeemService.swift
//  LiveContainerSwiftUI
//
//  Client-side direct WOS ("com.gof.global") gift code fetcher and CenturyGame redeemer
//  invoked from the LiveContainer host process (never inside the guest game process).
//

import Combine
import CryptoKit
import Foundation

// MARK: - Signer

enum LCWOSGiftCodeSigner {
    static let salt = "tB87#kPtkxqOS2"

    /// Mirrors JavaScript `encodeURIComponent` semantics byte-for-byte so UTF-8 and special
    /// characters produce the exact signature expected by `wos-giftcode-api.centurygame.com`.
    static func encodeURIComponent(_ string: String) -> String {
        var result = ""
        result.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            if (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2D // -
                || byte == 0x5F // _
                || byte == 0x2E // .
                || byte == 0x21 // !
                || byte == 0x7E // ~
                || byte == 0x2A // *
                || byte == 0x27 // '
                || byte == 0x28 // (
                || byte == 0x29 // )
            {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    static func sign(_ params: [String: String]) -> String {
        let sortedKeys = params.keys.sorted()
        let joined = sortedKeys.compactMap { key -> String? in
            guard let value = params[key] else { return nil }
            return "\(key)=\(encodeURIComponent(value))"
        }.joined(separator: "&")

        let payload = joined + salt
        let digest = Insecure.MD5.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func signedParams(fid: String, kid: Int, cdk: String, timestamp: Int64) -> [String: String] {
        var params: [String: String] = [
            "fid": fid,
            "kid": String(kid),
            "cdk": cdk,
            "time": String(timestamp),
        ]
        params["sign"] = sign(params)
        return params
    }

    static func signedFormBody(fid: String, kid: Int, cdk: String, timestamp: Int64) -> Data {
        let signed = signedParams(fid: fid, kid: kid, cdk: cdk, timestamp: timestamp)
        let body = signed.keys.sorted().compactMap { key -> String? in
            guard let value = signed[key] else { return nil }
            return "\(encodeURIComponent(key))=\(encodeURIComponent(value))"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}

// MARK: - Classification & Models

enum LCWOSGiftRedeemOutcome: String, Codable, Equatable {
    case pending
    case running
    case succeeded
    case claimed
    case ineligible
    case codeExpired
    case codeInvalid
    case failed
    case stopped
}

struct LCWOSGiftRedeemClassification: Equatable {
    let outcome: LCWOSGiftRedeemOutcome
    let retryable: Bool
    let abortBatch: Bool
    let abortReasonKey: String?
    let detailKey: String
}

enum LCWOSGiftCodeClassifier {
    static let codeSuccess = 20000
    static let codeRoleNotFound = 40001
    static let codeLoginTooFrequent = 40002
    static let codeNoGiftCode = 40003
    static let codeServerBusy4 = 40004
    static let codeClaimLimit = 40005
    static let codeFurnaceLevel = 40006
    static let codeExpiredOrSame = 40007
    static let codeAlreadyClaimed = 40008
    static let codeNotLogin = 40009
    static let codeNotFoundOrSame11 = 40011
    static let codeRegAgeShort = 40012
    static let codeNotFound14 = 40014
    static let codeRewardDelayed = 40016
    static let codeAccountUnmet = 40017
    static let codeUnknownGiftErr = 40018
    static let codeUserInfoError = 40020
    static let codeNeedCaptcha = 40100
    static let codeServerBusy101 = 40101
    static let codeCaptchaExpired = 40102
    static let codeCaptchaWrong = 40103

    static func classify(errCode: Int, msg: String) -> LCWOSGiftRedeemClassification {
        let upper = msg.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let isSameType = upper.contains("SAME TYPE") || msg.contains("\u{540C}\u{7C7B}\u{578B}")
        let isAlready = upper.contains("RECEIVED") || upper.contains("ALREADY") || msg.contains("\u{5DF2}\u{9886}\u{53D6}")
        let isExpired = upper.contains("TIME ERROR") || upper.contains("EXPIRED") || upper.contains("TIMEOUT") || msg.contains("\u{8FC7}\u{671F}")
        let isNotFound = upper.contains("NOT FOUND") || upper.contains("NOT EXIST") || upper.contains("CDK ERROR") || msg.contains("\u{4E0D}\u{5B58}\u{5728}")
        let isLimitExhausted = upper.contains("USED") || upper.contains("EXHAUST") || upper.contains("LIMIT") || upper.contains("REACHED")

        switch errCode {
        case codeSuccess:
            return LCWOSGiftRedeemClassification(
                outcome: .succeeded,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.succeeded"
            )

        case codeAlreadyClaimed, codeRewardDelayed:
            return LCWOSGiftRedeemClassification(
                outcome: .claimed,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.claimed"
            )

        case codeFurnaceLevel:
            return LCWOSGiftRedeemClassification(
                outcome: .ineligible,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.reason.furnaceLow"
            )

        case codeRegAgeShort, codeAccountUnmet:
            return LCWOSGiftRedeemClassification(
                outcome: .ineligible,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.reason.accountUnmet"
            )

        case codeClaimLimit:
            if isLimitExhausted {
                return LCWOSGiftRedeemClassification(
                    outcome: .codeExpired,
                    retryable: false,
                    abortBatch: false,
                    abortReasonKey: nil,
                    detailKey: "lc.wos.gift.reason.limitExhausted"
                )
            }
            return LCWOSGiftRedeemClassification(
                outcome: .ineligible,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.ineligible"
            )

        case codeExpiredOrSame:
            if isSameType {
                return LCWOSGiftRedeemClassification(
                    outcome: .claimed,
                    retryable: false,
                    abortBatch: false,
                    abortReasonKey: nil,
                    detailKey: "lc.wos.gift.reason.sameTypeClaimed"
                )
            }
            return LCWOSGiftRedeemClassification(
                outcome: .codeExpired,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.codeExpired"
            )

        case codeNotFoundOrSame11:
            if isSameType || isAlready {
                return LCWOSGiftRedeemClassification(
                    outcome: .claimed,
                    retryable: false,
                    abortBatch: false,
                    abortReasonKey: nil,
                    detailKey: "lc.wos.gift.reason.sameTypeClaimed"
                )
            }
            return LCWOSGiftRedeemClassification(
                outcome: .codeInvalid,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.codeInvalid"
            )

        case codeNotFound14:
            return LCWOSGiftRedeemClassification(
                outcome: .codeInvalid,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.codeInvalid"
            )

        case codeLoginTooFrequent, codeServerBusy4, codeServerBusy101, codeUnknownGiftErr:
            return LCWOSGiftRedeemClassification(
                outcome: .failed,
                retryable: true,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.reason.upstreamBusy"
            )

        case codeNeedCaptcha, codeCaptchaExpired, codeCaptchaWrong:
            return LCWOSGiftRedeemClassification(
                outcome: .failed,
                retryable: false,
                abortBatch: true,
                abortReasonKey: "lc.wos.gift.abort.captchaRequired",
                detailKey: "lc.wos.gift.abort.captchaRequired"
            )

        case codeNotLogin:
            return LCWOSGiftRedeemClassification(
                outcome: .failed,
                retryable: false,
                abortBatch: true,
                abortReasonKey: "lc.wos.gift.abort.sessionRequired",
                detailKey: "lc.wos.gift.abort.sessionRequired"
            )

        case codeRoleNotFound:
            return LCWOSGiftRedeemClassification(
                outcome: .failed,
                retryable: false,
                abortBatch: true,
                abortReasonKey: "lc.wos.gift.abort.roleNotFound",
                detailKey: "lc.wos.gift.abort.roleNotFound"
            )

        case codeUserInfoError:
            return LCWOSGiftRedeemClassification(
                outcome: .failed,
                retryable: false,
                abortBatch: true,
                abortReasonKey: "lc.wos.gift.abort.userInfoMismatch",
                detailKey: "lc.wos.gift.abort.userInfoMismatch"
            )

        case codeNoGiftCode:
            return LCWOSGiftRedeemClassification(
                outcome: .failed,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.failed"
            )

        default:
            if isExpired {
                return LCWOSGiftRedeemClassification(
                    outcome: .codeExpired,
                    retryable: false,
                    abortBatch: false,
                    abortReasonKey: nil,
                    detailKey: "lc.wos.gift.outcome.codeExpired"
                )
            }
            if isNotFound {
                return LCWOSGiftRedeemClassification(
                    outcome: .codeInvalid,
                    retryable: false,
                    abortBatch: false,
                    abortReasonKey: nil,
                    detailKey: "lc.wos.gift.outcome.codeInvalid"
                )
            }
            return LCWOSGiftRedeemClassification(
                outcome: .failed,
                retryable: false,
                abortBatch: false,
                abortReasonKey: nil,
                detailKey: "lc.wos.gift.outcome.failed"
            )
        }
    }
}

struct LCWOSActiveGiftCode: Identifiable, Equatable {
    var id: String { code.lowercased() }
    let code: String
    let rewards: String?
    let expiry: String?
}

struct LCWOSGiftRedeemItem: Identifiable, Codable, Equatable {
    var id: String { code.lowercased() }
    let code: String
    let rewards: String?
    let expiry: String?
    var outcome: LCWOSGiftRedeemOutcome
    var detail: String
    var errCode: Int?
}

struct LCWOSGiftRedeemRecord: Codable, Equatable {
    var containerUUID: String
    var fid: String
    var kid: Int
    var updatedAtUnix: Int64
    var statusBanner: String?
    var errorBanner: String?
    var items: [LCWOSGiftRedeemItem]
}

struct LCWOSResolvedRoleInfo: Equatable {
    let containerUUID: String
    let containerName: String
    let fid: String?
    let kid: Int?
    let furnaceLv: Int?
}

// MARK: - API Payloads

private struct LCWosDevGiftAPIResp: Decodable {
    struct Entry: Decodable {
        let code: String?
        let rewards: String?
        let expiry: String?
        let dateAdded: String?
        let status: String?
        let isActive: Bool?
        let votes: LCWosDevAnyJSON?
    }

    let codes: [Entry]?
}

private enum LCWosDevAnyJSON: Decodable {
    case null
    case some

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else {
            self = .some
        }
    }
}

private struct LCCenturyGiftAPIResponse: Decodable {
    let code: Int?
    let msg: String?
    let errCode: FlexibleInt?

    enum CodingKeys: String, CodingKey {
        case code
        case msg
        case errCode = "err_code"
    }

    struct FlexibleInt: Decodable {
        let value: Int

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let intVal = try? container.decode(Int.self) {
                value = intVal
            } else if let strVal = try? container.decode(String.self),
                      let parsed = Int(strVal.trimmingCharacters(in: .whitespacesAndNewlines)) {
                value = parsed
            } else {
                value = 0
            }
        }
    }
}

// MARK: - Network Service

final class LCWOSGiftRedeemService {
    static let shared = LCWOSGiftRedeemService()

    static let giftCodesURL = URL(string: "https://whiteoutsurvival.dev/api/gift-codes")!
    static let centuryRedeemEndpoint = URL(string: "https://wos-giftcode-api.centurygame.com/api/gift_code")!
    static let centuryOrigin = "https://wos-giftcode.centurygame.com"
    static let centuryReferer = "https://wos-giftcode.centurygame.com/"
    static let centuryUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    static let wosDevUserAgent = "FrostwatchObservatory/1.0 (+https://whiteoutsurvival.dev attribution)"

    static let redeemIntervalSeconds: TimeInterval = 2.0
    static let networkMaxRetry = 2
    static let busyMaxRetry = 2
    static let backoffBaseSeconds: TimeInterval = 1.5

    private static let validCodeCharacterSet = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
    )

    private init() {}

    func makeIsolatedSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = HTTPCookieStorage()
        config.httpShouldSetCookies = true
        return URLSession(configuration: config)
    }

    func fetchActiveGiftCodes() async throws -> [LCWOSActiveGiftCode] {
        let session = makeIsolatedSession(timeout: 15.0)
        defer { session.invalidateAndCancel() }

        var bestPage = try await fetchWosDevPage(session: session)
        if !isPrimaryAuthoritativePage(bestPage) {
            for attempt in 1...2 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1.5 * 1_000_000_000))
                if let retryPage = try? await fetchWosDevPage(session: session) {
                    if isPrimaryAuthoritativePage(retryPage) {
                        bestPage = retryPage
                        break
                    }
                    if (retryPage.codes?.count ?? 0) > (bestPage.codes?.count ?? 0) {
                        bestPage = retryPage
                    }
                }
            }
        }

        return extractActiveCodes(from: bestPage)
    }

    func redeemSingleCode(
        session: URLSession,
        fid: String,
        kid: Int,
        cdk: String,
        onAttemptRequest: (() async -> Void)? = nil
    ) async -> (classification: LCWOSGiftRedeemClassification, errCode: Int?, upstreamMsg: String) {
        var netAttempts = 0
        var busyAttempts = 0

        while true {
            if Task.isCancelled {
                return (
                    LCWOSGiftRedeemClassification(
                        outcome: .stopped,
                        retryable: false,
                        abortBatch: true,
                        abortReasonKey: nil,
                        detailKey: "lc.wos.gift.outcome.stopped"
                    ),
                    nil,
                    ""
                )
            }

            if let onAttemptRequest {
                await onAttemptRequest()
            }

            if Task.isCancelled {
                return (
                    LCWOSGiftRedeemClassification(
                        outcome: .stopped,
                        retryable: false,
                        abortBatch: true,
                        abortReasonKey: nil,
                        detailKey: "lc.wos.gift.outcome.stopped"
                    ),
                    nil,
                    ""
                )
            }

            do {
                let apiResp = try await performGiftCodeRequest(session: session, fid: fid, kid: kid, cdk: cdk)
                let errCode = apiResp.errCode?.value ?? 0
                let msg = (apiResp.msg ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let cls = LCWOSGiftCodeClassifier.classify(errCode: errCode, msg: msg)

                if cls.retryable {
                    busyAttempts += 1
                    if busyAttempts <= Self.busyMaxRetry {
                        let delay = Self.backoffBaseSeconds * pow(2.0, Double(min(busyAttempts - 1, 4)))
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        continue
                    }
                    return (
                        LCWOSGiftRedeemClassification(
                            outcome: .failed,
                            retryable: false,
                            abortBatch: false,
                            abortReasonKey: nil,
                            detailKey: "lc.wos.gift.reason.upstreamBusy"
                        ),
                        errCode,
                        msg
                    )
                }

                return (cls, errCode, msg)
            } catch is CancellationError {
                return (
                    LCWOSGiftRedeemClassification(
                        outcome: .stopped,
                        retryable: false,
                        abortBatch: true,
                        abortReasonKey: nil,
                        detailKey: "lc.wos.gift.outcome.stopped"
                    ),
                    nil,
                    ""
                )
            } catch {
                netAttempts += 1
                if netAttempts <= Self.networkMaxRetry {
                    let delay = Self.backoffBaseSeconds * pow(2.0, Double(min(netAttempts - 1, 4)))
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
                return (
                    LCWOSGiftRedeemClassification(
                        outcome: .failed,
                        retryable: false,
                        abortBatch: false,
                        abortReasonKey: nil,
                        detailKey: "lc.wos.gift.reason.networkError"
                    ),
                    nil,
                    error.localizedDescription
                )
            }
        }
    }

    private func fetchWosDevPage(session: URLSession) async throws -> LCWosDevGiftAPIResp {
        var req = URLRequest(url: Self.giftCodesURL)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(Self.wosDevUserAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "LCWOSGiftRedeemService",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }
        return try JSONDecoder().decode(LCWosDevGiftAPIResp.self, from: data)
    }

    private func isPrimaryAuthoritativePage(_ page: LCWosDevGiftAPIResp) -> Bool {
        guard let codes = page.codes, !codes.isEmpty else {
            return false
        }
        var hasDateAdded = false
        var hasVotes = false
        for item in codes {
            if let added = item.dateAdded?.trimmingCharacters(in: .whitespacesAndNewlines), !added.isEmpty {
                hasDateAdded = true
            }
            if case .some? = item.votes {
                hasVotes = true
            }
        }
        if !hasDateAdded && hasVotes {
            return false
        }
        return true
    }

    private func extractActiveCodes(from page: LCWosDevGiftAPIResp) -> [LCWOSActiveGiftCode] {
        var seen = Set<String>()
        var out: [LCWOSActiveGiftCode] = []

        for entry in page.codes ?? [] {
            guard let rawCode = entry.code?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isValidCodeFormat(rawCode) else {
                continue
            }
            if entry.isActive == false || entry.status?.lowercased() == "expired" {
                continue
            }
            let key = rawCode.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            let rewards = entry.rewards?.trimmingCharacters(in: .whitespacesAndNewlines)
            let expiry = entry.expiry?.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(LCWOSActiveGiftCode(
                code: rawCode,
                rewards: (rewards?.isEmpty == false) ? rewards : nil,
                expiry: (expiry?.isEmpty == false) ? expiry : nil
            ))
        }
        return out
    }

    private func isValidCodeFormat(_ code: String) -> Bool {
        guard code.count >= 2 && code.count <= 40 else { return false }
        return code.unicodeScalars.allSatisfy { Self.validCodeCharacterSet.contains($0) }
    }

    private func performGiftCodeRequest(
        session: URLSession,
        fid: String,
        kid: Int,
        cdk: String
    ) async throws -> LCCenturyGiftAPIResponse {
        var req = URLRequest(url: Self.centuryRedeemEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.centuryOrigin, forHTTPHeaderField: "Origin")
        req.setValue(Self.centuryReferer, forHTTPHeaderField: "Referer")
        req.setValue(Self.centuryUserAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = LCWOSGiftCodeSigner.signedFormBody(
            fid: fid,
            kid: kid,
            cdk: cdk,
            timestamp: Int64(Date().timeIntervalSince1970)
        )

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(
                domain: "LCWOSGiftRedeemService",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }
        return try JSONDecoder().decode(LCCenturyGiftAPIResponse.self, from: data)
    }

    // MARK: - Host-side Role Info Lookup (Read-only on Container Sandbox)

    @MainActor
    func resolveRoleInfo(containerUUID: String) -> LCWOSResolvedRoleInfo {
        let matched = LCMaterialService.shared.findContainerAndApp(containerUUID: containerUUID)
        let containerURL: URL = {
            if let url = matched?.1.containerURL {
                return url
            }
            let sharedURL = LCPath.lcGroupDataPath.appendingPathComponent(containerUUID)
            if FileManager.default.fileExists(atPath: sharedURL.path) {
                return sharedURL
            }
            return LCPath.dataPath.appendingPathComponent(containerUUID)
        }()

        let containerName = matched?.1.name ?? containerUUID
        let bundleId = matched?.0.bundleIdentifier ?? LCWOSNewAccountManager.wosBundleIdentifier
        let localProfile = LCLocalGamePrefsProfile.read(from: containerURL, bundleIdentifier: bundleId)

        let fid = Self.extractPublicChiefFID(from: containerURL)
        var kid: Int? = localProfile?.kingdomId.flatMap { $0 > 0 ? $0 : nil }
        var furnaceLv: Int? = localProfile?.furnaceLv

        if let binding = LCControlBindingStore.shared.binding(for: containerUUID),
           let catalogItem = LCControlAgent.shared.accountCatalog.first(where: { $0.accountId == binding.accountId }) {
            if kid == nil, let catalogKid = catalogItem.homeKid, catalogKid > 0 {
                kid = catalogKid
            }
            if furnaceLv == nil, let lv = catalogItem.furnaceLv, lv > 0 {
                furnaceLv = lv
            }
        }

        return LCWOSResolvedRoleInfo(
            containerUUID: containerUUID,
            containerName: containerName,
            fid: fid,
            kid: kid,
            furnaceLv: furnaceLv
        )
    }

    static func extractPublicChiefFID(from containerURL: URL) -> String? {
        if let fid = extractFIDFromHelpshiftPlist(containerURL: containerURL) {
            return fid
        }
        return extractFIDFromThinkingData(containerURL: containerURL)
    }

    private static let lordFIDExactRegex = try? NSRegularExpression(
        pattern: "^lord([0-9]{6,12})$",
        options: [.caseInsensitive]
    )

    private static let tdGameUserNameRegex = try? NSRegularExpression(
        pattern: "\"gameUserName\"\\s*:\\s*\"lord([0-9]{6,12})\"",
        options: [.caseInsensitive]
    )

    private static func extractFIDFromHelpshiftPlist(containerURL: URL) -> String? {
        let hsURL = containerURL
            .appendingPathComponent("Library/Preferences", isDirectory: true)
            .appendingPathComponent("com.helpshift.webchat.sdk.plist")
        guard let raw = try? Data(contentsOf: hsURL),
              let plist = try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil),
              let dict = plist as? [String: Any],
              let loggedInData = dict["loggedInUserData"] as? Data,
              let innerPlist = try? PropertyListSerialization.propertyList(from: loggedInData, options: [], format: nil),
              let innerDict = innerPlist as? [String: Any],
              let objects = innerDict["$objects"] as? [Any],
              let regex = lordFIDExactRegex else {
            return nil
        }

        for obj in objects {
            guard let text = (obj as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            let nsText = text as NSString
            if let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
               match.numberOfRanges >= 2 {
                return nsText.substring(with: match.range(at: 1))
            }
        }
        return nil
    }

    private static func extractFIDFromThinkingData(containerURL: URL) -> String? {
        let tdURL = containerURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("TDData-data.plist")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: tdURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size > 0,
              size <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: tdURL),
              let regex = tdGameUserNameRegex else {
            return nil
        }

        let content = String(decoding: data, as: UTF8.self)
        let nsText = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: nsText.length))
        guard let last = matches.last, last.numberOfRanges >= 2 else {
            return nil
        }
        return nsText.substring(with: last.range(at: 1))
    }
}

// MARK: - UI Controller

@MainActor
final class LCWOSGiftRedeemController: ObservableObject {
    static let shared = LCWOSGiftRedeemController()

    @Published var targetContainerUUID: String = ""
    @Published var targetContainerName: String = ""
    @Published var fidInput: String = ""
    @Published var kidInput: String = ""
    @Published var furnaceLv: Int? = nil

    @Published private(set) var isFetchingCodes: Bool = false
    @Published private(set) var isRedeeming: Bool = false
    @Published private(set) var items: [LCWOSGiftRedeemItem] = []
    @Published private(set) var recordsByContainer: [String: LCWOSGiftRedeemRecord] = [:]
    @Published var errorBanner: String? = nil
    @Published var statusBanner: String? = nil

    private var redeemTask: Task<Void, Never>? = nil
    private var nextAllowedRequestAt: Date? = nil

    private var recordsFileURL: URL {
        LCPath.lcGroupDocPath.appendingPathComponent("wos_gift_redeem_records.json")
    }

    private init() {
        loadRecordsFromDisk()
    }

    func record(for containerUUID: String) -> LCWOSGiftRedeemRecord? {
        recordsByContainer[containerUUID]
    }

    func clearRecord(for containerUUID: String) {
        recordsByContainer.removeValue(forKey: containerUUID)
        saveRecordsToDisk()
        if targetContainerUUID == containerUUID && !isBusy {
            items = []
            errorBanner = nil
            statusBanner = nil
        }
    }

    var isBusy: Bool {
        isFetchingCodes || isRedeeming
    }

    var isRoleInputValid: Bool {
        let fid = fidInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let kidStr = kidInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard fid.count >= 4 && fid.count <= 20 && fid.allSatisfy(\.isNumber) else {
            return false
        }
        guard let kid = Int(kidStr), kid > 0 else {
            return false
        }
        return true
    }

    var completedCount: Int {
        items.filter { $0.outcome != .pending && $0.outcome != .running }.count
    }

    var totalCount: Int {
        items.count
    }

    var succeededCount: Int {
        items.filter { $0.outcome == .succeeded }.count
    }

    var claimedCount: Int {
        items.filter { $0.outcome == .claimed }.count
    }

    var ineligibleCount: Int {
        items.filter { $0.outcome == .ineligible }.count
    }

    var unavailableCount: Int {
        items.filter {
            $0.outcome == .codeExpired || $0.outcome == .codeInvalid || $0.outcome == .failed
        }.count
    }

    func openForContainer(containerUUID: String, autoStart: Bool = true) {
        if isBusy && targetContainerUUID == containerUUID {
            return
        }

        let switchedContainer = (targetContainerUUID != containerUUID)
        if isBusy && switchedContainer {
            cancelRedeem()
        }

        let resolved = LCWOSGiftRedeemService.shared.resolveRoleInfo(containerUUID: containerUUID)
        targetContainerUUID = containerUUID
        targetContainerName = resolved.containerName
        kidInput = resolved.kid.map(String.init) ?? ""
        furnaceLv = resolved.furnaceLv

        if switchedContainer {
            if let cached = recordsByContainer[containerUUID] {
                items = cached.items
                errorBanner = cached.errorBanner
                statusBanner = cached.statusBanner
                fidInput = resolved.fid ?? (!cached.fid.isEmpty ? cached.fid : "")
            } else {
                items = []
                errorBanner = nil
                statusBanner = nil
                fidInput = resolved.fid ?? ""
            }
        } else if fidInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let resolvedFid = resolved.fid {
            fidInput = resolvedFid
        }

        if autoStart && !isBusy && isRoleInputValid {
            startRedeemAll()
        } else if !isRoleInputValid && errorBanner == nil {
            statusBanner = "lc.wos.gift.missingRoleHint".loc
        }
    }

    func refreshRoleInfo() {
        guard !targetContainerUUID.isEmpty else { return }
        let resolved = LCWOSGiftRedeemService.shared.resolveRoleInfo(containerUUID: targetContainerUUID)
        targetContainerName = resolved.containerName
        if let fid = resolved.fid, !fid.isEmpty {
            fidInput = fid
        }
        if let kid = resolved.kid, kid > 0 {
            kidInput = String(kid)
        }
        furnaceLv = resolved.furnaceLv
        if isRoleInputValid {
            errorBanner = nil
            if !isBusy && items.isEmpty {
                statusBanner = nil
            }
        } else {
            statusBanner = "lc.wos.gift.missingRoleHint".loc
        }
    }

    func startRedeemAll() {
        guard !isBusy else { return }
        let fid = fidInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let kidStr = kidInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard fid.count >= 4 && fid.count <= 20 && fid.allSatisfy(\.isNumber),
              let kid = Int(kidStr), kid > 0 else {
            errorBanner = "lc.wos.gift.invalidRoleError".loc
            return
        }

        errorBanner = nil
        statusBanner = "lc.wos.gift.fetchingCodes".loc
        items = []
        isFetchingCodes = true
        nextAllowedRequestAt = nil

        redeemTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isFetchingCodes = false
                self.isRedeeming = false
                self.redeemTask = nil
            }

            let activeCodes: [LCWOSActiveGiftCode]
            do {
                activeCodes = try await LCWOSGiftRedeemService.shared.fetchActiveGiftCodes()
            } catch is CancellationError {
                self.statusBanner = "lc.wos.gift.stoppedBanner".loc
                return
            } catch {
                self.errorBanner = "lc.wos.gift.fetchFailed %@".localizeWithFormat(error.localizedDescription)
                self.statusBanner = nil
                self.syncCurrentRecordToStore(persist: true)
                return
            }

            guard !Task.isCancelled else {
                self.statusBanner = "lc.wos.gift.stoppedBanner".loc
                return
            }

            self.isFetchingCodes = false
            guard !activeCodes.isEmpty else {
                self.statusBanner = "lc.wos.gift.noActiveCodes".loc
                return
            }

            self.items = activeCodes.map {
                LCWOSGiftRedeemItem(
                    code: $0.code,
                    rewards: $0.rewards,
                    expiry: $0.expiry,
                    outcome: .pending,
                    detail: "lc.wos.gift.outcome.pending".loc,
                    errCode: nil
                )
            }
            self.isRedeeming = true
            self.statusBanner = nil
            self.syncCurrentRecordToStore(persist: true)

            let session = LCWOSGiftRedeemService.shared.makeIsolatedSession(timeout: 20.0)
            defer { session.invalidateAndCancel() }

            for index in self.items.indices {
                if Task.isCancelled {
                    self.markRemainingStopped(from: index)
                    self.statusBanner = "lc.wos.gift.stoppedBanner".loc
                    self.syncCurrentRecordToStore(persist: true)
                    return
                }

                let cdk = self.items[index].code
                self.items[index].outcome = .running
                self.items[index].detail = "lc.wos.gift.outcome.running".loc

                let result = await LCWOSGiftRedeemService.shared.redeemSingleCode(
                    session: session,
                    fid: fid,
                    kid: kid,
                    cdk: cdk,
                    onAttemptRequest: { [weak self] in
                        await self?.waitForRateSlot()
                    }
                )

                if Task.isCancelled || result.classification.outcome == .stopped {
                    self.items[index].outcome = .stopped
                    self.items[index].detail = "lc.wos.gift.outcome.stopped".loc
                    self.markRemainingStopped(from: index + 1)
                    self.statusBanner = "lc.wos.gift.stoppedBanner".loc
                    self.syncCurrentRecordToStore(persist: true)
                    return
                }

                let detailText = Self.formatDetail(
                    classification: result.classification,
                    errCode: result.errCode,
                    upstreamMsg: result.upstreamMsg
                )
                self.items[index].outcome = result.classification.outcome
                self.items[index].detail = detailText
                self.items[index].errCode = result.errCode

                if result.classification.abortBatch {
                    let abortText = result.classification.abortReasonKey?.loc ?? detailText
                    self.errorBanner = abortText
                    self.markRemainingStopped(from: index + 1)
                    self.syncCurrentRecordToStore(persist: true)
                    return
                }

                self.syncCurrentRecordToStore(persist: true)
            }

            self.statusBanner = "lc.wos.gift.completedSummary %lld %lld".localizeWithFormat(
                Int64(self.succeededCount),
                Int64(self.claimedCount)
            )
            self.syncCurrentRecordToStore(persist: true)
        }
    }

    func cancelRedeem() {
        redeemTask?.cancel()
        redeemTask = nil
        isFetchingCodes = false
        isRedeeming = false
        for index in items.indices where items[index].outcome == .pending || items[index].outcome == .running {
            items[index].outcome = .stopped
            items[index].detail = "lc.wos.gift.outcome.stopped".loc
        }
        statusBanner = "lc.wos.gift.stoppedBanner".loc
        syncCurrentRecordToStore(persist: true)
    }

    private func syncCurrentRecordToStore(persist: Bool) {
        let uuid = targetContainerUUID
        guard !uuid.isEmpty else { return }
        if items.isEmpty && (errorBanner?.isEmpty ?? true) {
            return
        }
        let rec = LCWOSGiftRedeemRecord(
            containerUUID: uuid,
            fid: fidInput.trimmingCharacters(in: .whitespacesAndNewlines),
            kid: Int(kidInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0,
            updatedAtUnix: Int64(Date().timeIntervalSince1970),
            statusBanner: statusBanner,
            errorBanner: errorBanner,
            items: items
        )
        recordsByContainer[uuid] = rec
        if persist {
            saveRecordsToDisk()
        }
    }

    private func loadRecordsFromDisk() {
        guard let data = try? Data(contentsOf: recordsFileURL),
              var decoded = try? JSONDecoder().decode([String: LCWOSGiftRedeemRecord].self, from: data) else {
            return
        }
        for (uuid, var rec) in decoded {
            var changed = false
            for idx in rec.items.indices where rec.items[idx].outcome == .pending || rec.items[idx].outcome == .running {
                rec.items[idx].outcome = .stopped
                rec.items[idx].detail = "lc.wos.gift.outcome.stopped".loc
                changed = true
            }
            if changed {
                decoded[uuid] = rec
            }
        }
        recordsByContainer = decoded
    }

    private func saveRecordsToDisk() {
        let dir = recordsFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(recordsByContainer) {
            try? data.write(to: recordsFileURL, options: .atomic)
        }
    }

    private func waitForRateSlot() async {
        let now = Date()
        if let scheduled = nextAllowedRequestAt, scheduled > now {
            let delay = scheduled.timeIntervalSince(now)
            nextAllowedRequestAt = scheduled.addingTimeInterval(LCWOSGiftRedeemService.redeemIntervalSeconds)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        } else {
            nextAllowedRequestAt = now.addingTimeInterval(LCWOSGiftRedeemService.redeemIntervalSeconds)
        }
    }

    private func markRemainingStopped(from startIndex: Int) {
        guard startIndex < items.count else { return }
        for idx in startIndex..<items.count where items[idx].outcome == .pending {
            items[idx].outcome = .stopped
            items[idx].detail = "lc.wos.gift.outcome.stopped".loc
        }
    }

    private static func formatDetail(
        classification: LCWOSGiftRedeemClassification,
        errCode: Int?,
        upstreamMsg: String
    ) -> String {
        let base = classification.detailKey.loc
        if classification.outcome == .succeeded || classification.outcome == .claimed {
            return base
        }
        let cleaned = upstreamMsg.trimmingCharacters(in: .whitespacesAndNewlines)
        if let errCode, errCode > 0 {
            if !cleaned.isEmpty {
                return "\(base) (\(errCode): \(cleaned))"
            }
            return "\(base) (\(errCode))"
        }
        return cleaned.isEmpty ? base : "\(base) (\(cleaned))"
    }
}
