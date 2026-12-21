//
//  LCWOSNewAccountPanelView.swift
//  LiveContainerSwiftUI
//
//  Expandable inline panel rendered directly under the WOS banner while a newly created account
//  session is active, showing parsed game profile info and upload/resume/discard actions.
//

import SwiftUI

struct LCWOSNewAccountPanelView: View {
    @ObservedObject var appModel: LCAppModel
    @ObservedObject var manager: LCWOSNewAccountManager
    @ObservedObject private var giftController = LCWOSGiftRedeemController.shared

    @State private var customLabel: String = ""
    @State private var showDiscardConfirm: Bool = false
    @State private var isGiftResultsExpanded: Bool = true
    @State private var resolvedRole: LCWOSResolvedRoleInfo? = nil

    private var bundleId: String { appModel.bundleIdentifier }
    private var gameProfile: LCManagedGameProfile? { LCGameRegistry.profile(forBundleIdentifier: bundleId) }
    private var session: LCWOSNewAccountSession? { manager.session(for: bundleId) }
    private var profile: LCLocalGamePrefsProfile? { manager.profile(for: bundleId) }
    private var isUploading: Bool { manager.isUploading(for: bundleId) }
    private var isPreparing: Bool { manager.isPreparing(for: bundleId) }
    private var isRefreshing: Bool { manager.isRefreshingProfile(for: bundleId) }
    private var isRunning: Bool { manager.isRunning(for: bundleId) }
    private var hasProfile: Bool { profile?.hasValidGameAccount == true }
    private var displayKingdomId: Int? {
        if let kid = profile?.kingdomId, kid > 0 { return kid }
        if let kid = resolvedRole?.kid, kid > 0 { return kid }
        return nil
    }
    private var displayChiefFID: String? {
        guard let raw = resolvedRole?.fid?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }
    private var hasDisplayableProfile: Bool {
        hasProfile || displayKingdomId != nil || displayChiefFID != nil
    }

    private func reloadResolvedRole(for containerUUID: String) {
        resolvedRole = LCWOSGiftRedeemService.shared.resolveRoleInfo(containerUUID: containerUUID)
    }

    private func isGiftBusy(for containerUUID: String) -> Bool {
        giftController.targetContainerUUID == containerUUID && giftController.isBusy
    }

    var body: some View {
        if let session {
            VStack(alignment: .leading, spacing: 12) {
                headerRow(session: session)

                Divider()

                if hasDisplayableProfile {
                    profileGrid(profile: profile)
                } else {
                    waitingHintView
                }

                if gameProfile?.supportsGiftRedeem == true,
                   let giftSnapshot = giftDisplaySnapshot(for: session.containerUUID) {
                    giftRedeemSection(snapshot: giftSnapshot)
                }

                TextField("lc.accounts.customLabelPlaceholder".loc, text: $customLabel)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                    .disabled(isUploading)

                actionBar

                if gameProfile?.supportsGiftRedeem == true {
                    giftRedeemActionButton(for: session)
                }
            }
            .padding(14)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.05), radius: 6, y: 2)
            .onAppear {
                reloadResolvedRole(for: session.containerUUID)
                Task {
                    await manager.refreshProfile(for: appModel)
                    reloadResolvedRole(for: session.containerUUID)
                }
            }
            .onChange(of: session.containerUUID) { newUUID in
                reloadResolvedRole(for: newUUID)
                Task {
                    await manager.refreshProfile(for: appModel)
                    reloadResolvedRole(for: newUUID)
                }
            }
            .onChange(of: isRefreshing) { refreshing in
                if !refreshing {
                    reloadResolvedRole(for: session.containerUUID)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                Task {
                    await manager.refreshProfile(for: appModel)
                    reloadResolvedRole(for: session.containerUUID)
                }
            }
            .alert("lc.wos.newAccount.discardTitle".loc, isPresented: $showDiscardConfirm) {
                Button("lc.wos.newAccount.discardConfirm".loc, role: .destructive) {
                    Task {
                        customLabel = ""
                        await manager.discardActiveSession(for: appModel)
                    }
                }
                Button("lc.common.cancel".loc, role: .cancel) {}
            } message: {
                Text("lc.wos.newAccount.discardMsg".loc)
            }
        }
    }

    private func headerRow(session: LCWOSNewAccountSession) -> some View {
        HStack(spacing: 8) {
            statusPill

            Text("g\(session.keychainGroupId)")
                .font(.system(.caption2, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(UIColor.tertiarySystemFill))
                .foregroundStyle(.secondary)
                .clipShape(Capsule())

            Text(session.containerName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Button {
                Task {
                    await manager.refreshProfile(for: appModel)
                    reloadResolvedRole(for: session.containerUUID)
                }
            } label: {
                if isRefreshing {
                    ProgressView()
                        .scaleEffect(0.75)
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22, height: 22)
                }
            }
            .buttonStyle(.plain)
            .disabled(isRefreshing || isUploading)
            .accessibilityLabel(Text("lc.accounts.action.refresh".loc))
        }
    }

    private var statusPill: some View {
        let (title, color): (String, Color) = {
            if isRunning {
                return ("lc.wos.newAccount.status.running".loc, .blue)
            }
            if hasProfile {
                return ("lc.wos.newAccount.status.ready".loc, .green)
            }
            return ("lc.wos.newAccount.status.waiting".loc, .orange)
        }()

        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14))
        .foregroundStyle(color)
        .clipShape(Capsule())
    }

    private func profileGrid(profile: LCLocalGamePrefsProfile?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let kid = displayKingdomId, kid > 0 {
                    badgeChip(text: "#\(kid)", tint: .accentColor)
                }
                if let lv = profile?.furnaceLv ?? resolvedRole?.furnaceLv, lv > 0 {
                    let badgeKey = gameProfile?.cityLevelBadgeLocKey ?? "lc.accounts.furnaceBadge %lld"
                    badgeChip(text: badgeKey.localizeWithFormat(Int64(lv)), tint: .orange)
                }
                if let lang = profile?.gameLanguage, !lang.isEmpty {
                    badgeChip(text: lang, tint: .secondary)
                }
                if let country = profile?.countryCode, !country.isEmpty {
                    badgeChip(text: country, tint: .secondary)
                }
                Spacer()
            }

            VStack(spacing: 5) {
                if let fid = displayChiefFID {
                    keyValueRow(label: "lc.wos.gift.fidLabel".loc, value: fid, monospaced: true)
                }
                if let uid = profile?.uid, uid > 0 {
                    keyValueRow(label: "lc.accounts.detail.uid".loc, value: String(uid), monospaced: true)
                }
                if let fpid = profile?.fpid, !fpid.isEmpty {
                    keyValueRow(label: "lc.accounts.detail.fpid".loc, value: fpid, monospaced: true)
                }
                if let status = profile?.loginStatus, !status.isEmpty {
                    keyValueRow(label: "lc.accounts.detail.loginType".loc, value: status, monospaced: false)
                }
            }
        }
    }

    private var waitingHintView: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text("lc.wos.newAccount.waitingHint".loc)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button {
                let labelToSend = customLabel
                Task {
                    await manager.uploadActiveAccount(for: appModel, customLabel: labelToSend)
                    if manager.session(for: bundleId) == nil {
                        customLabel = ""
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isUploading {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.85)
                    } else {
                        Image(systemName: "icloud.and.arrow.up.fill")
                    }
                    Text(isUploading ? "lc.wos.newAccount.uploading".loc : "lc.wos.newAccount.uploadButton".loc)
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isUploading || isPreparing)

            Button {
                Task { await manager.reopenSessionGame(for: appModel) }
            } label: {
                Label(
                    isRunning ? "lc.wos.newAccount.switchBack".loc : "lc.wos.newAccount.continueGame".loc,
                    systemImage: "play.fill"
                )
                .font(.caption.weight(.semibold))
                .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .disabled(isUploading || isPreparing)

            Button(role: .destructive) {
                showDiscardConfirm = true
            } label: {
                Image(systemName: "trash")
                    .font(.caption.weight(.semibold))
                    .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .disabled(isUploading || isPreparing)
            .accessibilityLabel(Text("lc.wos.newAccount.discard".loc))
        }
    }

    private func badgeChip(text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }

    private func keyValueRow(label: String, value: String, monospaced: Bool) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value)
                .font(monospaced ? .system(.caption, design: .monospaced) : .caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private func giftRedeemActionButton(for session: LCWOSNewAccountSession) -> some View {
        let busy = isGiftBusy(for: session.containerUUID)
        let hasHistory = (giftDisplaySnapshot(for: session.containerUUID)?.items.isEmpty == false)
        if busy {
            Button(role: .destructive) {
                giftController.cancelRedeem()
            } label: {
                Label("lc.wos.gift.stop".loc, systemImage: "stop.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .disabled(isUploading || isPreparing)
        } else {
            Button {
                Task {
                    await manager.refreshProfile(for: appModel)
                    reloadResolvedRole(for: session.containerUUID)
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isGiftResultsExpanded = true
                    }
                    giftController.openForContainer(containerUUID: session.containerUUID, autoStart: true)
                }
            } label: {
                HStack(spacing: 6) {
                    Image("GiftCodeIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 18, height: 18)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    Text(hasHistory ? "lc.wos.gift.redeemAgain".loc : "lc.wos.gift.title".loc)
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .disabled(isUploading || isPreparing)
        }
    }

    private struct GiftDisplaySnapshot {
        let items: [LCWOSGiftRedeemItem]
        let isBusy: Bool
        let errorBanner: String?
        let statusBanner: String?
    }

    private func giftDisplaySnapshot(for containerUUID: String) -> GiftDisplaySnapshot? {
        let matchesActiveTarget = (giftController.targetContainerUUID == containerUUID)
        if matchesActiveTarget && (giftController.isBusy || !giftController.items.isEmpty || (giftController.errorBanner?.isEmpty == false) || (giftController.statusBanner?.isEmpty == false)) {
            return GiftDisplaySnapshot(
                items: giftController.items,
                isBusy: giftController.isBusy,
                errorBanner: giftController.errorBanner,
                statusBanner: giftController.statusBanner
            )
        }
        if let rec = giftController.record(for: containerUUID),
           (!rec.items.isEmpty || (rec.errorBanner?.isEmpty == false) || (rec.statusBanner?.isEmpty == false)) {
            return GiftDisplaySnapshot(
                items: rec.items,
                isBusy: false,
                errorBanner: rec.errorBanner,
                statusBanner: rec.statusBanner
            )
        }
        return nil
    }

    private func giftRedeemSection(snapshot: GiftDisplaySnapshot) -> some View {
        let completed = snapshot.items.filter { $0.outcome != .pending && $0.outcome != .running }.count
        let succeeded = snapshot.items.filter { $0.outcome == .succeeded }.count
        let claimed = snapshot.items.filter { $0.outcome == .claimed }.count
        let ineligible = snapshot.items.filter { $0.outcome == .ineligible }.count
        let unavailable = snapshot.items.filter {
            $0.outcome == .codeExpired || $0.outcome == .codeInvalid || $0.outcome == .failed
        }.count

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isGiftResultsExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image("GiftCodeIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 16, height: 16)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                    Text("lc.wos.gift.panelSectionTitle".loc)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)

                    if snapshot.isBusy {
                        ProgressView()
                            .scaleEffect(0.65)
                        if !snapshot.items.isEmpty {
                            Text(verbatim: "\(completed)/\(snapshot.items.count)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 4)

                    if !snapshot.items.isEmpty {
                        HStack(spacing: 4) {
                            giftSummaryPill(
                                text: "lc.wos.gift.stat.succeeded %lld".localizeWithFormat(Int64(succeeded)),
                                tint: .green
                            )
                            giftSummaryPill(
                                text: "lc.wos.gift.stat.claimed %lld".localizeWithFormat(Int64(claimed)),
                                tint: .blue
                            )
                            if ineligible > 0 {
                                giftSummaryPill(
                                    text: "lc.wos.gift.stat.ineligible %lld".localizeWithFormat(Int64(ineligible)),
                                    tint: .orange
                                )
                            }
                            if unavailable > 0 {
                                giftSummaryPill(
                                    text: "lc.wos.gift.stat.unavailable %lld".localizeWithFormat(Int64(unavailable)),
                                    tint: .secondary
                                )
                            }
                        }
                    }

                    Image(systemName: isGiftResultsExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isGiftResultsExpanded {
                if let err = snapshot.errorBanner, !err.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .padding(.top, 1)
                        Text(verbatim: err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let status = snapshot.statusBanner, !status.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.blue)
                            .padding(.top, 1)
                        Text(verbatim: status)
                            .font(.caption2)
                            .foregroundStyle(.blue)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if snapshot.isBusy && snapshot.items.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.75)
                        Text("lc.wos.gift.fetchingCodes".loc)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if !snapshot.items.isEmpty {
                    if snapshot.items.count > 5 {
                        ScrollView {
                            giftItemsStack(items: snapshot.items)
                        }
                        .frame(maxHeight: 180)
                    } else {
                        giftItemsStack(items: snapshot.items)
                    }
                }
            }
        }
        .padding(10)
        .background(Color(UIColor.tertiarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func giftItemsStack(items: [LCWOSGiftRedeemItem]) -> some View {
        LazyVStack(spacing: 5) {
            ForEach(items) { item in
                giftItemRow(item: item)
            }
        }
    }

    private func giftItemRow(item: LCWOSGiftRedeemItem) -> some View {
        let style = giftOutcomeStyle(for: item.outcome)
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.code)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if item.outcome != .succeeded && item.outcome != .claimed && item.outcome != .pending && item.outcome != .running {
                    Text(verbatim: item.detail)
                        .font(.system(size: 10))
                        .foregroundStyle(style.tint)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if item.outcome == .running {
                ProgressView()
                    .scaleEffect(0.65)
            } else {
                Text(verbatim: style.badge)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(style.tint.opacity(0.14))
                    .foregroundStyle(style.tint)
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func giftSummaryPill(text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }

    private func giftOutcomeStyle(for outcome: LCWOSGiftRedeemOutcome) -> (badge: String, tint: Color) {
        switch outcome {
        case .pending:
            return ("lc.wos.gift.outcome.pending".loc, .secondary)
        case .running:
            return ("lc.wos.gift.outcome.running".loc, .blue)
        case .succeeded:
            return ("lc.wos.gift.outcome.succeeded".loc, .green)
        case .claimed:
            return ("lc.wos.gift.outcome.claimed".loc, .blue)
        case .ineligible:
            return ("lc.wos.gift.outcome.ineligible".loc, .orange)
        case .codeExpired:
            return ("lc.wos.gift.outcome.codeExpired".loc, .secondary)
        case .codeInvalid:
            return ("lc.wos.gift.outcome.codeInvalid".loc, .secondary)
        case .failed:
            return ("lc.wos.gift.outcome.failed".loc, .red)
        case .stopped:
            return ("lc.wos.gift.outcome.stopped".loc, .secondary)
        }
    }
}
