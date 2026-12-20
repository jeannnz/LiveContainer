//
//  LCGameRegistry.swift
//  LiveContainerSwiftUI
//
//  Central registry of managed games (Whiteout Survival & Kingshot) for isolated new-account
//  creation, Control Center account pool switching, static asset cloning, and UI terminology.
//

import Foundation

enum LCManagedGameCode: String, CaseIterable, Codable, Identifiable {
    case wos = "wos"
    case kingshot = "kingshot"

    var id: String { rawValue }
}

struct LCManagedGameProfile: Equatable {
    let code: LCManagedGameCode
    let bundleIdentifier: String
    let shortName: String
    let badgeCode: String
    let localizationKey: String
    let defaultMaxKingdomId: Int
    let supportsGiftRedeem: Bool
    let cityLevelBadgeLocKey: String
    let staticAssetDirNames: Set<String>
    let staticAssetPrefixes: [String]
}

enum LCGameRegistry {
    static let wos = LCManagedGameProfile(
        code: .wos,
        bundleIdentifier: "com.gof.global",
        shortName: "WOS",
        badgeCode: "WOS",
        localizationKey: "lc.accounts.game.wos",
        defaultMaxKingdomId: 4905,
        supportsGiftRedeem: true,
        cityLevelBadgeLocKey: "lc.accounts.furnaceBadge %lld",
        staticAssetDirNames: ["data"],
        staticAssetPrefixes: ["patch_", "split_"]
    )

    static let kingshot = LCManagedGameProfile(
        code: .kingshot,
        bundleIdentifier: "com.run.tower.defense",
        shortName: "Kingshot",
        badgeCode: "KS",
        localizationKey: "lc.accounts.game.kingshot",
        defaultMaxKingdomId: 2683,
        supportsGiftRedeem: false,
        cityLevelBadgeLocKey: "lc.accounts.townCenterBadge %lld",
        staticAssetDirNames: ["data"],
        staticAssetPrefixes: ["patch_", "split_"]
    )

    static let allProfiles: [LCManagedGameProfile] = [wos, kingshot]

    static func profile(forGameCode code: LCManagedGameCode) -> LCManagedGameProfile {
        switch code {
        case .wos: return wos
        case .kingshot: return kingshot
        }
    }

    static func profile(forBundleIdentifier bundleId: String?) -> LCManagedGameProfile? {
        guard let normalized = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        return allProfiles.first(where: { $0.bundleIdentifier.lowercased() == normalized })
    }

    static func isManagedGame(bundleIdentifier bundleId: String?) -> Bool {
        profile(forBundleIdentifier: bundleId) != nil
    }

    static func resolveGameCode(gameCode: String?, appIdentifier: String?) -> LCManagedGameCode {
        if let matched = profile(forBundleIdentifier: appIdentifier) {
            return matched.code
        }
        if let raw = gameCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsed = LCManagedGameCode(rawValue: raw) {
            return parsed
        }
        return .wos
    }

    static func resolveBundleIdentifier(gameCode: String?, appIdentifier: String?) -> String {
        if let trimmed = appIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return trimmed
        }
        return profile(forGameCode: resolveGameCode(gameCode: gameCode, appIdentifier: nil)).bundleIdentifier
    }

    static func isStaticAssetEntry(name: String, bundleIdentifier: String?) -> Bool {
        let prof = profile(forBundleIdentifier: bundleIdentifier) ?? wos
        if prof.staticAssetDirNames.contains(name) {
            return true
        }
        return prof.staticAssetPrefixes.contains(where: { name.hasPrefix($0) })
    }
}
