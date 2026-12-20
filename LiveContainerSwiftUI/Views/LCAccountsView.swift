//
//  LCAccountsView.swift
//  LiveContainerSwiftUI
//
//  Apple-styled multi-column Kingdom grid with inline account drawer & long-press full detail sheet.
//

import SwiftUI
import UIKit
import Combine

enum LCAccountFilterTab: String, CaseIterable, Identifiable {
    case all
    case idle
    case phoneBusy
    case protoBusy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "lc.accounts.filter.all".loc
        case .idle: return "lc.accounts.filter.idle".loc
        case .phoneBusy: return "lc.accounts.filter.phoneBusy".loc
        case .protoBusy: return "lc.accounts.filter.protoBusy".loc
        }
    }
}

private struct LCKingdomRangeBucket: Identifiable, Equatable {
    let id: String
    let title: String
    let lower: Int
    let upper: Int
}

private struct LCKingdomGridRow: Identifiable {
    let id: Int
    let kingdoms: [Int]
}

struct LCAccountsView: View {
    @ObservedObject private var bindingStore = LCControlBindingStore.shared
    @ObservedObject private var agent = LCControlAgent.shared
    @EnvironmentObject private var sharedModel: SharedModel

    // Navigation & Search (collapsed by default)
    @State private var isSearchVisible: Bool = false
    @State private var searchText: String = ""
    @FocusState private var isSearchFieldFocused: Bool

    // Game & Grid View State
    @AppStorage("LCAccountsSelectedGameCode") private var selectedGameRaw: String = LCManagedGameCode.wos.rawValue
    @State private var onlyOwnedKingdoms: Bool = false
    @State private var onlyRegisteredChiefKingdoms: Bool = false
    @State private var selectedFilter: LCAccountFilterTab = .all
    @State private var selectedRangeId: String = "all"
    @State private var sortDescending: Bool = true
    @State private var expandedKingdomId: Int? = nil

    // Local Container Snapshot & Sheets
    @State private var localProfilesByContainer: [String: LCLocalGamePrefsProfile] = [:]
    @State private var unmanagedCountByGame: [LCManagedGameCode: Int] = [:]
    @State private var localSnapshotTask: Task<Void, Never>? = nil
    @State private var detailAccount: LCControlAccountCatalogItem? = nil
    @State private var reclaimCandidate: LCControlAccountCatalogItem? = nil
    @State private var showRegisterSheet: Bool = false
    @State private var showControlSettings: Bool = false

    private var selectedGame: LCManagedGameCode {
        LCManagedGameCode(rawValue: selectedGameRaw) ?? .wos
    }

    private var selectedGameProfile: LCManagedGameProfile {
        LCGameRegistry.profile(forGameCode: selectedGame)
    }

    private var gameScopedCatalog: [LCControlAccountCatalogItem] {
        agent.accountCatalog.filter { $0.resolvedGameCode == selectedGame }
    }

    private var selectedKingdomsById: [Int: LCControlKingdomItem] {
        agent.kingdomsById(for: selectedGame)
    }

    private var selectedOrderedKingdomIds: [Int] {
        agent.orderedKingdomIds(for: selectedGame)
    }

    private var unmanagedGameContainerCount: Int {
        unmanagedCountByGame[selectedGame] ?? 0
    }

    // Runtime Action Feedback
    @State private var busyAccountId: String? = nil
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var showAlert: Bool = false
    @State private var nowDate: Date = Date()
    @State private var hadActiveCooldown: Bool = false

    private let secondTicker = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()
    private var gridColumns: Int { SharedModel.isPhone ? 5 : 8 }

    var body: some View {
        NavigationView {
            ZStack {
                NavigationLink(isActive: $showControlSettings) {
                    LCControlCenterSettingsView()
                } label: {
                    EmptyView()
                }
                .hidden()

                if !bindingStore.isConfigured {
                    unconfiguredGuideView
                } else {
                    configuredGridWorkspace
                }
            }
            .navigationTitle("lc.tabView.accounts".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if bindingStore.isConfigured {
                        HStack(spacing: 14) {
                            Button {
                                Task { await reloadCatalog(silent: false, forceKingdoms: true) }
                            } label: {
                                if agent.isRefreshingCatalog {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .accessibilityLabel(Text("lc.accounts.action.refresh".loc))

                            Button {
                                toggleSearchBar()
                            } label: {
                                Image(systemName: (isSearchVisible || !searchText.isEmpty) ? "magnifyingglass.circle.fill" : "magnifyingglass")
                                    .foregroundStyle((isSearchVisible || !searchText.isEmpty) ? Color.accentColor : Color.primary)
                            }
                            .accessibilityLabel(Text("lc.accounts.action.search".loc))
                        }
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    if bindingStore.isConfigured {
                        Menu {
                            Button {
                                showRegisterSheet = true
                            } label: {
                                let title = unmanagedGameContainerCount > 0
                                    ? "\("lc.accounts.menu.importLocal".loc) (\(unmanagedGameContainerCount))"
                                    : "lc.accounts.menu.importLocal".loc
                                Label(title, systemImage: "tray.and.arrow.up")
                            }

                            Divider()

                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    sortDescending.toggle()
                                }
                            } label: {
                                Label(
                                    sortDescending ? "lc.accounts.menu.sortAsc".loc : "lc.accounts.menu.sortDesc".loc,
                                    systemImage: "arrow.up.arrow.down"
                                )
                            }

                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    onlyOwnedKingdoms.toggle()
                                    if onlyOwnedKingdoms { selectedRangeId = "all" }
                                }
                            } label: {
                                Label(
                                    onlyOwnedKingdoms ? "lc.accounts.grid.showAllKingdoms".loc : "lc.accounts.grid.onlyOwnedKingdoms".loc,
                                    systemImage: onlyOwnedKingdoms ? "square.grid.3x3" : "sparkles.rectangle.stack"
                                )
                            }

                            Divider()

                            Button {
                                showControlSettings = true
                            } label: {
                                Label("lc.accounts.openControlSettings".loc, systemImage: "bolt.horizontal.circle")
                            }
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "ellipsis.circle")
                                if unmanagedGameContainerCount > 0 {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 7, height: 7)
                                        .offset(x: 2, y: -1)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            refreshLocalProfilesSnapshot()
            if bindingStore.isConfigured {
                agent.ensureConnected()
                Task { await reloadCatalog(silent: true) }
            }
        }
        .onChange(of: sharedModel.selectedTab) { tab in
            if tab == .accounts {
                refreshLocalProfilesSnapshot()
                if bindingStore.isConfigured {
                    Task { await reloadCatalog(silent: true) }
                }
            }
        }
        .onChange(of: sharedModel.isHiddenAppUnlocked) { _ in
            refreshLocalProfilesSnapshot()
        }
        .onChange(of: agent.accountCatalog) { _ in
            refreshLocalProfilesSnapshot()
        }
        .onReceive(secondTicker) { tick in
            nowDate = tick
            checkCooldownExpiration(at: tick)
        }
        .sheet(isPresented: $showRegisterSheet) {
            LCRegisterLocalContainerSheet(initialGame: selectedGame, isPresented: $showRegisterSheet) { msg in
                refreshLocalProfilesSnapshot()
                alertTitle = "lc.common.success".loc
                alertMessage = msg
                showAlert = true
            }
        }
        .sheet(item: $detailAccount) { selected in
            let latestItem = agent.accountCatalog.first(where: { $0.accountId == selected.accountId }) ?? selected
            LCAccountDetailSheet(
                item: latestItem,
                localProfile: localFallbackProfile(for: latestItem),
                nowDate: nowDate,
                isBusy: busyAccountId == latestItem.accountId,
                onLaunchOrSwitch: {
                    detailAccount = nil
                    Task { await performSwitchAndLaunch(latestItem) }
                },
                onSyncOnly: {
                    detailAccount = nil
                    Task { await performSyncOnly(latestItem) }
                },
                onStopLocal: {
                    detailAccount = nil
                    Task { await performStopLocal(latestItem) }
                },
                onReclaimOther: {
                    detailAccount = nil
                    reclaimCandidate = latestItem
                }
            )
        }
        .alert(alertTitle, isPresented: $showAlert) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .alert("lc.accounts.reclaimConfirmTitle".loc, isPresented: Binding<Bool>(
            get: { reclaimCandidate != nil },
            set: { if !$0 { reclaimCandidate = nil } }
        )) {
            Button("lc.accounts.reclaimConfirmAction".loc, role: .destructive) {
                if let target = reclaimCandidate {
                    reclaimCandidate = nil
                    Task { await performReclaim(target) }
                }
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                reclaimCandidate = nil
            }
        } message: {
            if let target = reclaimCandidate {
                Text("lc.accounts.reclaimConfirmMsg %@ %@".localizeWithFormat(
                    displayTitle(for: target),
                    target.activeDeviceName ?? target.activeDeviceId ?? ""
                ))
            }
        }
    }

    // MARK: - Unconfigured Guide

    private var unconfiguredGuideView: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.2.slash")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("lc.accounts.unconfiguredTitle".loc)
                .font(.headline)
            Text("lc.accounts.unconfiguredDesc".loc)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 28)

            Button {
                showControlSettings = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.horizontal.circle.fill")
                    Text("lc.accounts.openControlSettings".loc)
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Main Configured Grid Workspace

    private var configuredGridWorkspace: some View {
        let grouped = accountsByKingdomMap
        let unassigned = unassignedKingdomAccounts
        let rows = buildGridRows(grouped: grouped)

        return VStack(spacing: 0) {
            compactHeaderStrip(ownedKingdomCount: grouped.count)
            if let syncWarning = agent.lastSyncWarning, !syncWarning.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                    Text(syncWarning)
                        .font(.caption)
                        .lineLimit(2)
                    Spacer()
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
            }
            Divider()

            if rows.isEmpty && unassigned.isEmpty {
                emptyFilterStateView
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            Color.clear
                                .frame(height: 1)
                                .id("grid-top")

                            ForEach(rows) { row in
                                VStack(spacing: 8) {
                                    HStack(spacing: 7) {
                                        ForEach(0..<gridColumns, id: \.self) { colIdx in
                                            if colIdx < row.kingdoms.count {
                                                let kid = row.kingdoms[colIdx]
                                                let kAccounts = grouped[kid] ?? []
                                                kingdomGridTile(
                                                    kingdomId: kid,
                                                    accounts: kAccounts,
                                                    isExpanded: expandedKingdomId == kid
                                                )
                                            } else {
                                                Color.clear
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 58)
                                            }
                                        }
                                    }

                                    if let activeKid = expandedKingdomId,
                                       row.kingdoms.contains(activeKid),
                                       let activeAccounts = grouped[activeKid],
                                       !activeAccounts.isEmpty {
                                        expandedKingdomDrawer(kingdomId: activeKid, accounts: activeAccounts)
                                            .transition(.asymmetric(
                                                insertion: .opacity.combined(with: .scale(scale: 0.98, anchor: .top)),
                                                removal: .opacity
                                            ))
                                    }
                                }
                                .padding(.horizontal, 12)
                            }

                            if !unassigned.isEmpty {
                                unassignedAccountsSection(unassigned)
                                    .padding(.horizontal, 12)
                                    .padding(.top, 6)
                            }
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 20)
                    }
                    .background(Color(UIColor.systemGroupedBackground))
                    .refreshable {
                        await reloadCatalog(silent: true, forceKingdoms: true)
                    }
                    .onChange(of: selectedRangeId) { _ in
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("grid-top", anchor: .top)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Compact Header Strip (Search + Status + Mode + Range + Filter)

    private func compactHeaderStrip(ownedKingdomCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if isSearchVisible {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("lc.accounts.searchPrompt".loc, text: $searchText)
                            .font(.subheadline)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($isSearchFieldFocused)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color(UIColor.tertiarySystemFill))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

                    Button("lc.accounts.searchCollapse".loc) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            searchText = ""
                            isSearchVisible = false
                            isSearchFieldFocused = false
                        }
                    }
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            // Row 0: Game Switcher (WOS / Kingshot)
            HStack(spacing: 6) {
                ForEach(LCManagedGameCode.allCases) { game in
                    let prof = LCGameRegistry.profile(forGameCode: game)
                    let isSelected = selectedGame == game
                    let count = agent.accountCatalog.filter { $0.resolvedGameCode == game }.count
                    Button {
                        guard selectedGame != game else { return }
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedGameRaw = game.rawValue
                            expandedKingdomId = nil
                            selectedRangeId = "all"
                            onlyRegisteredChiefKingdoms = false
                        }
                        Task {
                            await agent.refreshKingdomCatalogIfNeeded(game: game, remoteVersion: nil)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(prof.localizationKey.loc)
                                .font(.caption.weight(.semibold))
                            Text("\(count)")
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(isSelected ? Color.white.opacity(0.24) : Color(UIColor.tertiarySystemFill))
                                .clipShape(Capsule())
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(isSelected ? Color.accentColor : Color(UIColor.secondarySystemGroupedBackground))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(isSelected ? Color.clear : Color(UIColor.separator).opacity(0.35), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.top, isSearchVisible ? 2 : 8)

            // Row 1: Connection Status + Kingdom Coverage + All/Owned Toggle
            HStack(spacing: 6) {
                Circle()
                    .fill(connectionDotColor)
                    .frame(width: 7, height: 7)
                Text(verbatim: "lc.accounts.grid.coverage %@ %@".localizeWithFormat(
                    String(ownedKingdomCount),
                    String(effectiveMaxKingdomId)
                ))
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                if unmanagedGameContainerCount > 0 {
                    Button {
                        showRegisterSheet = true
                    } label: {
                        Text("+\(unmanagedGameContainerCount)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.16))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 4)

                // Apple-style subtle segmented capsule switch: All Kingdoms vs Owned Only
                HStack(spacing: 2) {
                    modeSegmentButton(title: "lc.accounts.grid.modeAll".loc, selected: !onlyOwnedKingdoms) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            onlyOwnedKingdoms = false
                        }
                    }
                    modeSegmentButton(title: "lc.accounts.grid.modeOwned".loc, selected: onlyOwnedKingdoms) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            onlyOwnedKingdoms = true
                            selectedRangeId = "all"
                        }
                    }
                }
                .padding(2)
                .background(Color(UIColor.tertiarySystemFill))
                .clipShape(Capsule())
            }
            .padding(.horizontal, 12)
            .padding(.top, isSearchVisible ? 0 : 7)

            // Row 2: Status Filter Chips + Kingdom Range Jump Chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(LCAccountFilterTab.allCases) { tab in
                        let selected = (selectedFilter == tab)
                        let count = countForFilter(tab)
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                selectedFilter = tab
                            }
                        } label: {
                            HStack(spacing: 3.5) {
                                if tab != .all {
                                    Circle()
                                        .fill(selected ? Color.white : filterAccentColor(tab))
                                        .frame(width: 5.5, height: 5.5)
                                }
                                Text(tab.title)
                                    .font(.caption)
                                    .fontWeight(selected ? .semibold : .regular)
                                Text("\(count)")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .opacity(selected ? 0.92 : 0.65)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(selected ? Color.accentColor : Color(UIColor.secondarySystemFill))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        if tab == .all {
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    onlyRegisteredChiefKingdoms.toggle()
                                    if onlyRegisteredChiefKingdoms {
                                        selectedRangeId = "all"
                                    }
                                }
                            } label: {
                                HStack(spacing: 3.5) {
                                    Image(systemName: "person.2.fill")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(onlyRegisteredChiefKingdoms ? Color.white : Color.blue)
                                    Text("lc.accounts.filter.registeredChiefs".loc)
                                        .font(.caption)
                                        .fontWeight(onlyRegisteredChiefKingdoms ? .semibold : .regular)
                                    Text("\(registeredChiefKingdomCount)")
                                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                                        .opacity(onlyRegisteredChiefKingdoms ? 0.92 : 0.65)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4.5)
                                .background(onlyRegisteredChiefKingdoms ? Color.blue : Color(UIColor.secondarySystemFill))
                                .foregroundStyle(onlyRegisteredChiefKingdoms ? Color.white : Color.primary)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !onlyOwnedKingdoms && !onlyRegisteredChiefKingdoms && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.25))
                            .frame(width: 1, height: 14)
                            .padding(.horizontal, 2)

                        ForEach(kingdomRangeBuckets) { bucket in
                            let selected = (selectedRangeId == bucket.id)
                            let hasOwnedInBucket = bucketContainsOwnedKingdom(bucket)
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    selectedRangeId = bucket.id
                                }
                            } label: {
                                HStack(spacing: 3.5) {
                                    if hasOwnedInBucket && bucket.id != "all" {
                                        Circle()
                                            .fill(selected ? Color.white : Color.accentColor)
                                            .frame(width: 5, height: 5)
                                    }
                                    Text(verbatim: bucket.title)
                                        .font(.system(size: 11, weight: selected ? .semibold : .regular, design: .rounded))
                                }
                                .padding(.horizontal, 8.5)
                                .padding(.vertical, 4.5)
                                .background(selected ? Color.primary.opacity(0.82) : Color(UIColor.tertiarySystemFill))
                                .foregroundStyle(selected ? Color(UIColor.systemBackground) : Color.secondary)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 7)
            }
        }
        .background(Color(UIColor.systemGroupedBackground))
    }

    private func modeSegmentButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(selected ? Color(UIColor.systemBackground) : Color.clear)
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .clipShape(Capsule())
                .shadow(color: selected ? Color.black.opacity(0.08) : .clear, radius: 1, y: 0.5)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Kingdom Grid Tile (Highlighted vs Muted)

    @ViewBuilder
    private func kingdomGridTile(kingdomId: Int, accounts: [LCControlAccountCatalogItem], isExpanded: Bool) -> some View {
        let hasAccounts = !accounts.isEmpty
        let meta = selectedKingdomsById[kingdomId]
        let chiefCount = meta?.positiveRegisteredChiefCount ?? 0
        let subLabel: String? = {
            if let mergedTo = meta?.mergedIntoKid, mergedTo > 0 {
                return "→\(mergedTo)"
            }
            return meta?.shortLanguageBadge
        }()

        if hasAccounts {
            let stateBorderColor = kingdomAggregateStateColor(for: accounts)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    expandedKingdomId = (expandedKingdomId == kingdomId) ? nil : kingdomId
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    VStack(spacing: 1.5) {
                        Text(verbatim: String(kingdomId))
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(isExpanded ? Color.white : Color.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        if let subLabel {
                            Text(verbatim: subLabel)
                                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                .foregroundStyle(isExpanded ? Color.white.opacity(0.88) : Color.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }

                        if chiefCount > 0 {
                            Text(verbatim: "lc.accounts.kingdom.chiefsShort %lld".localizeWithFormat(Int64(chiefCount)))
                                .font(.system(size: 9, weight: .semibold, design: .rounded))
                                .foregroundStyle(isExpanded ? Color.white.opacity(0.92) : Color.accentColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.72)
                        }
                    }
                    .padding(.top, accounts.count > 1 ? 3 : 0)
                    .frame(maxWidth: .infinity)
                    .frame(height: 58)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(isExpanded ? stateBorderColor : Color(UIColor.secondarySystemGroupedBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(
                                stateBorderColor.opacity(isExpanded ? 1.0 : 0.82),
                                lineWidth: isExpanded ? 2.0 : 1.8
                            )
                    )
                    .shadow(
                        color: isExpanded ? stateBorderColor.opacity(0.28) : Color.black.opacity(0.045),
                        radius: isExpanded ? 5 : 2,
                        y: isExpanded ? 2 : 1
                    )

                    if accounts.count > 1 {
                        Text(verbatim: String(accounts.count))
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(isExpanded ? stateBorderColor : Color.white)
                            .frame(minWidth: 14, minHeight: 14)
                            .padding(.horizontal, 2)
                            .background(isExpanded ? Color.white : stateBorderColor)
                            .clipShape(Capsule())
                            .offset(x: -2.5, y: 2.5)
                    }
                }
            }
            .buttonStyle(.plain)
        } else {
            // Muted inactive kingdom tile (no accounts)
            VStack(spacing: 1.5) {
                Text(verbatim: String(kingdomId))
                    .font(.system(size: 12.5, weight: .regular, design: .rounded))
                    .foregroundStyle(Color(UIColor.quaternaryLabel))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if let subLabel {
                    Text(verbatim: subLabel)
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }

                if chiefCount > 0 {
                    Text(verbatim: "lc.accounts.kingdom.chiefsShort %lld".localizeWithFormat(Int64(chiefCount)))
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.blue)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color(UIColor.tertiarySystemFill).opacity(0.45))
            )
            .allowsHitTesting(false)
        }
    }

    private func kingdomAggregateStateColor(for accounts: [LCControlAccountCatalogItem]) -> Color {
        if accounts.contains(where: { $0.isProtoCrawling || $0.sceneState == LCControlSceneState.serverActive.rawValue }) {
            return .purple
        }
        if accounts.contains(where: { $0.isActiveOnThisDevice }) {
            return .blue
        }
        if accounts.contains(where: { acc in
            let rem = remainingCooldownSeconds(for: acc)
            let eff = effectiveSceneState(for: acc, remCooldown: rem)
            return acc.isActiveOnOtherDevice || eff == LCControlSceneState.cooldown.rawValue
        }) {
            return .orange
        }
        if accounts.contains(where: { $0.sceneState == LCControlSceneState.blocked.rawValue }) {
            return .red
        }
        if accounts.allSatisfy({ $0.currentBackupId == nil || $0.sceneState == LCControlSceneState.noMaterial.rawValue }) {
            return .gray
        }
        return .green
    }

    // MARK: - Inline Expanded Kingdom Account Drawer

    private func expandedKingdomDrawer(kingdomId: Int, accounts: [LCControlAccountCatalogItem]) -> some View {
        let accent = kingdomAggregateStateColor(for: accounts)
        let meta = selectedKingdomsById[kingdomId]
        let trimmedName = (meta?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let langName = meta?.displayLanguageName
        let flagId = (meta?.flagId ?? 0) > 0 ? meta?.flagId : nil
        let mergedTo = (meta?.mergedIntoKid ?? 0) > 0 ? meta?.mergedIntoKid : nil
        let chiefCount = meta?.positiveRegisteredChiefCount ?? 0
        let hasMetaStrip = !trimmedName.isEmpty || langName != nil || flagId != nil || mergedTo != nil || chiefCount > 0

        return VStack(spacing: 0) {
            // Subtle Drawer Header
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(verbatim: "lc.accounts.kingdomTitle %@".localizeWithFormat(String(kingdomId)))
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)

                    Text(verbatim: "lc.accounts.drawerCount %lld".localizeWithFormat(Int64(accounts.count)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(Capsule())

                    Spacer()

                    Text("lc.accounts.longPressHint".loc)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)

                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            expandedKingdomId = nil
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(Color(UIColor.tertiaryLabel))
                    }
                    .buttonStyle(.plain)
                }

                if hasMetaStrip {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if !trimmedName.isEmpty {
                                Text(verbatim: trimmedName)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .clipShape(Capsule())
                            }
                            if let langName {
                                HStack(spacing: 3) {
                                    Image(systemName: "globe")
                                        .font(.system(size: 9.5, weight: .medium))
                                    Text(verbatim: langName)
                                        .font(.caption2.weight(.medium))
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color(UIColor.tertiarySystemFill))
                                .clipShape(Capsule())
                            }
                            if let flagId {
                                HStack(spacing: 3) {
                                    Image(systemName: "flag.fill")
                                        .font(.system(size: 9.5, weight: .medium))
                                    Text(verbatim: "lc.accounts.kingdom.flag %lld".localizeWithFormat(Int64(flagId)))
                                        .font(.caption2.weight(.medium))
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color(UIColor.tertiarySystemFill))
                                .clipShape(Capsule())
                            }
                            if chiefCount > 0 {
                                HStack(spacing: 3) {
                                    Image(systemName: "person.2.fill")
                                        .font(.system(size: 9.5, weight: .medium))
                                    Text(verbatim: "lc.accounts.kingdom.registeredChiefs %lld".localizeWithFormat(Int64(chiefCount)))
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.12))
                                .clipShape(Capsule())
                            }
                            if let mergedTo {
                                Text(verbatim: "lc.accounts.kingdom.mergedTo %lld".localizeWithFormat(Int64(mergedTo)))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8.5)
            .background(Color(UIColor.tertiarySystemGroupedBackground).opacity(0.55))

            Divider()

            ForEach(Array(accounts.enumerated()), id: \.element.id) { idx, acc in
                briefAccountDrawerRow(for: acc)
                if idx < accounts.count - 1 {
                    Divider()
                        .padding(.leading, 14)
                }
            }
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(accent.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.06), radius: 8, y: 3)
    }

    private func briefAccountDrawerRow(for item: LCControlAccountCatalogItem) -> some View {
        let remCooldown = remainingCooldownSeconds(for: item)
        let effectiveState = effectiveSceneState(for: item, remCooldown: remCooldown)
        let isBusy = (busyAccountId == item.accountId)
        let barColor = statusColor(for: item, effectiveState: effectiveState)
        let furnace = effectiveFurnaceLv(for: item)
        let langTag = formattedShortLanguage(effectiveLanguage(for: item))
        let createdLabel = formattedCreatedDateText(for: item)
        let loginInfo = formattedLoginSummary(for: item, effectiveState: effectiveState)

        return HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(barColor)
                .frame(width: 3.5, height: 34)

            VStack(alignment: .leading, spacing: 4) {
                // Row 1: Brief Status + Furnace Level + Game Language
                HStack(spacing: 5) {
                    briefStatusPill(for: item, effectiveState: effectiveState, remCooldown: remCooldown)

                    if let lv = furnace, lv > 0 {
                        let gProf = LCGameRegistry.profile(forGameCode: item.resolvedGameCode)
                        HStack(spacing: 2) {
                            Image(systemName: item.resolvedGameCode == .kingshot ? "building.columns.fill" : "flame.fill")
                                .font(.system(size: 8.5))
                            Text(verbatim: gProf.cityLevelBadgeLocKey.localizeWithFormat(Int64(lv)))
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14))
                        .foregroundStyle(.orange)
                        .clipShape(Capsule())
                    }

                    if let langTag {
                        Text(langTag)
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(UIColor.tertiarySystemFill))
                            .foregroundStyle(.secondary)
                            .clipShape(Capsule())
                    }
                }

                // Row 2: Created Date + Last Login Time & Login Method (clearly separated with icons & labels)
                HStack(spacing: 10) {
                    if !createdLabel.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "calendar")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color(UIColor.tertiaryLabel))
                            Text(verbatim: createdLabel)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    HStack(spacing: 3) {
                        Image(systemName: loginInfo.icon)
                            .font(.system(size: 9.5))
                            .foregroundStyle(loginInfo.tint.opacity(0.85))
                        Text(verbatim: loginInfo.text)
                            .font(.system(size: 11, weight: loginInfo.emphasize ? .medium : .regular))
                            .foregroundStyle(loginInfo.tint)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            }

            Spacer(minLength: 4)

            compactActionControl(for: item, effectiveState: effectiveState, remCooldown: remCooldown, isBusy: isBusy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.32) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            detailAccount = item
        }
    }

    @ViewBuilder
    private func briefStatusPill(for item: LCControlAccountCatalogItem, effectiveState: String, remCooldown: Int) -> some View {
        let (text, color): (String, Color) = {
            if item.isProtoCrawling || effectiveState == LCControlSceneState.serverActive.rawValue {
                return ("lc.accounts.pill.protoBusy".loc, .purple)
            }
            if item.isActiveOnThisDevice {
                return ("lc.accounts.pill.thisPhone".loc, .blue)
            }
            if item.isActiveOnOtherDevice {
                let dev = item.activeDeviceName ?? item.activeDeviceId ?? ""
                if effectiveState == LCControlSceneState.phoneOrphaned.rawValue {
                    return ("lc.accounts.pill.orphaned".loc, .orange)
                }
                return (dev.isEmpty ? "lc.accounts.pill.otherPhone".loc : dev, .orange)
            }
            if effectiveState == LCControlSceneState.cooldown.rawValue && remCooldown > 0 {
                return ("\("lc.accounts.pill.cooldown".loc) \(remCooldown)s", .orange)
            }
            if effectiveState == LCControlSceneState.blocked.rawValue {
                return ("lc.accounts.badge.blocked".loc, .red)
            }
            if effectiveState == LCControlSceneState.noMaterial.rawValue || item.currentBackupId == nil {
                return ("lc.accounts.pill.noBackup".loc, .gray)
            }
            return ("lc.accounts.mini.idle".loc, .green)
        }()

        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(color.opacity(0.13))
        .foregroundStyle(color)
        .clipShape(Capsule())
    }

    @ViewBuilder
    private func compactActionControl(for item: LCControlAccountCatalogItem, effectiveState: String, remCooldown: Int, isBusy: Bool) -> some View {
        if isBusy {
            ProgressView()
                .scaleEffect(0.85)
                .frame(width: 54, height: 28)
        } else if item.isProtoCrawling || effectiveState == LCControlSceneState.serverActive.rawValue {
            lockedPill(icon: "lock.fill", text: "lc.accounts.btn.crawling".loc, tint: .purple)
        } else if effectiveState == LCControlSceneState.blocked.rawValue {
            lockedPill(icon: "nosign", text: "lc.accounts.badge.blocked".loc, tint: .red)
        } else if item.isActiveOnThisDevice {
            Button {
                Task { await performStopLocal(item) }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9))
                    Text("lc.accounts.btn.stop".loc)
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.14))
                .foregroundStyle(.red)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(busyAccountId != nil)
        } else if item.isActiveOnOtherDevice {
            if item.activeDeviceOnline && effectiveState == LCControlSceneState.phoneActive.rawValue {
                Button {
                    reclaimCandidate = item
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("lc.accounts.btn.takeover".loc)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.15))
                    .foregroundStyle(.orange)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busyAccountId != nil)
            } else {
                lockedPill(icon: "wifi.exclamationmark", text: "lc.accounts.btn.orphaned".loc, tint: .orange)
            }
        } else if effectiveState == LCControlSceneState.cooldown.rawValue && remCooldown > 0 {
            lockedPill(icon: "clock.fill", text: "\(remCooldown)s", tint: .orange)
        } else if item.currentBackupId != nil && item.teamCompatible {
            let needsSwitch = !item.hasLocalContainer || item.needsSyncOnThisDevice
            Button {
                Task { await performSwitchAndLaunch(item) }
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: needsSwitch ? "bolt.fill" : "play.fill")
                        .font(.system(size: 9.5))
                    Text(needsSwitch ? "lc.accounts.btn.switchPlay".loc : "lc.accounts.btn.play".loc)
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(needsSwitch ? Color.indigo : Color.accentColor)
                .foregroundStyle(.white)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(busyAccountId != nil)
        }
    }

    private func lockedPill(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9))
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(tint.opacity(0.12))
        .foregroundStyle(tint)
        .clipShape(Capsule())
    }

    private func unassignedAccountsSection(_ items: [LCControlAccountCatalogItem]) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("lc.accounts.kingdomUnassigned".loc)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("lc.accounts.longPressHint".loc)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(UIColor.tertiarySystemGroupedBackground).opacity(0.5))

            Divider()

            ForEach(Array(items.enumerated()), id: \.element.id) { idx, acc in
                briefAccountDrawerRow(for: acc)
                if idx < items.count - 1 {
                    Divider()
                        .padding(.leading, 14)
                }
            }
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
    }

    private var emptyFilterStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.grid.3x3")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("lc.accounts.emptyFilter".loc)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            if onlyOwnedKingdoms || onlyRegisteredChiefKingdoms || selectedFilter != .all || !searchText.isEmpty {
                Button("lc.accounts.resetFilters".loc) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        onlyOwnedKingdoms = false
                        onlyRegisteredChiefKingdoms = false
                        selectedFilter = .all
                        selectedRangeId = "all"
                        searchText = ""
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(UIColor.systemGroupedBackground))
    }

    // MARK: - Grid Range & Grouping Computation

    private var effectiveMaxKingdomId: Int {
        let maxFromCatalog = gameScopedCatalog.compactMap { effectiveKingdomId(for: $0) }.max() ?? 0
        let maxFromKingdoms = selectedOrderedKingdomIds.last ?? 0
        return max(agent.maxKingdomId(for: selectedGame), maxFromCatalog, maxFromKingdoms, selectedGameProfile.defaultMaxKingdomId)
    }

    private var kingdomRangeBuckets: [LCKingdomRangeBucket] {
        let maxK = effectiveMaxKingdomId
        var list: [LCKingdomRangeBucket] = [
            LCKingdomRangeBucket(id: "all", title: "lc.accounts.range.all".loc, lower: 1, upper: maxK)
        ]
        if maxK > 4000 {
            list.append(LCKingdomRangeBucket(id: "4001+", title: "4001–\(maxK)", lower: 4001, upper: maxK))
        }
        let standardBands: [(Int, Int)] = [(3001, 4000), (2001, 3000), (1001, 2000), (1, 1000)]
        for (lo, hi) in standardBands where lo <= maxK {
            let clampedHi = min(hi, maxK)
            list.append(LCKingdomRangeBucket(id: "\(lo)-\(clampedHi)", title: "\(lo)–\(clampedHi)", lower: lo, upper: clampedHi))
        }
        return list
    }

    private func bucketContainsOwnedKingdom(_ bucket: LCKingdomRangeBucket) -> Bool {
        for acc in gameScopedCatalog {
            if let k = effectiveKingdomId(for: acc), k >= bucket.lower && k <= bucket.upper {
                return true
            }
        }
        return false
    }

    private var accountsByKingdomMap: [Int: [LCControlAccountCatalogItem]] {
        var map: [Int: [LCControlAccountCatalogItem]] = [:]
        for item in filteredAccounts {
            if let kid = effectiveKingdomId(for: item), kid > 0 {
                map[kid, default: []].append(item)
            }
        }
        for (kid, list) in map {
            map[kid] = list.sorted { lhs, rhs in
                let fl = effectiveFurnaceLv(for: lhs) ?? 0
                let fr = effectiveFurnaceLv(for: rhs) ?? 0
                if fl != fr { return fl > fr }
                return lhs.accountId < rhs.accountId
            }
        }
        return map
    }

    private var unassignedKingdomAccounts: [LCControlAccountCatalogItem] {
        filteredAccounts.filter { (effectiveKingdomId(for: $0) ?? 0) <= 0 }
    }

    private var registeredChiefKingdomCount: Int {
        selectedKingdomsById.values.reduce(0) { acc, item in
            acc + (item.positiveRegisteredChiefCount > 0 ? 1 : 0)
        }
    }

    private func buildGridRows(grouped: [Int: [LCControlAccountCatalogItem]]) -> [LCKingdomGridRow] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let maxK = effectiveMaxKingdomId
        let kMap = selectedKingdomsById
        let orderedIds = selectedOrderedKingdomIds
        var ids: [Int] = []

        if !q.isEmpty {
            var matched = Set(grouped.keys)
            if !onlyOwnedKingdoms {
                let numericClean = q.replacingOccurrences(of: "#", with: "").replacingOccurrences(of: "k", with: "")
                if let exactKid = Int(numericClean), exactKid >= 1 && exactKid <= maxK {
                    matched.insert(exactKid)
                }
                let langSearchMap = LCControlKingdomItem.localizedSearchMap()
                for item in kMap.values {
                    let nameHit = (item.name ?? "").lowercased().contains(q)
                    let resolvedKey = item.resolvedLanguageKey
                    let keyHit = !resolvedKey.isEmpty && resolvedKey.lowercased().contains(q)
                    let lookupKey = !resolvedKey.isEmpty ? resolvedKey : (item.languageId == 1 ? "all" : "")
                    let localizedPair = langSearchMap[lookupKey]
                    let badgeHit = localizedPair?.badge.contains(q) ?? false
                    let langHit = localizedPair?.display.contains(q) ?? false
                    if nameHit || keyHit || badgeHit || langHit {
                        matched.insert(item.kingdomId)
                    }
                }
            }
            ids = matched.sorted { sortDescending ? ($0 > $1) : ($0 < $1) }
        } else if onlyOwnedKingdoms {
            ids = grouped.keys.sorted { sortDescending ? ($0 > $1) : ($0 < $1) }
        } else if onlyRegisteredChiefKingdoms {
            ids = kMap.values
                .filter { $0.positiveRegisteredChiefCount > 0 }
                .map(\.kingdomId)
        } else {
            let bucket = kingdomRangeBuckets.first(where: { $0.id == selectedRangeId }) ?? kingdomRangeBuckets[0]
            let lo = max(1, bucket.lower)
            let hi = min(maxK, bucket.upper)
            if lo <= hi {
                if !orderedIds.isEmpty {
                    var unionSet = Set(orderedIds)
                    unionSet.formUnion(grouped.keys)
                    let filtered = unionSet.filter { $0 >= lo && $0 <= hi }
                    ids = filtered.sorted { sortDescending ? ($0 > $1) : ($0 < $1) }
                } else if sortDescending {
                    ids = Array(stride(from: hi, through: lo, by: -1))
                } else {
                    ids = Array(lo...hi)
                }
            }
        }

        if onlyRegisteredChiefKingdoms {
            ids = ids
                .filter { (kMap[$0]?.positiveRegisteredChiefCount ?? 0) > 0 }
                .sorted { lhs, rhs in
                    let lc = kMap[lhs]?.positiveRegisteredChiefCount ?? 0
                    let rc = kMap[rhs]?.positiveRegisteredChiefCount ?? 0
                    if lc != rc { return lc > rc }
                    return sortDescending ? (lhs > rhs) : (lhs < rhs)
                }
        }

        let cols = max(1, gridColumns)
        var rows: [LCKingdomGridRow] = []
        rows.reserveCapacity((ids.count + cols - 1) / cols)
        var idx = 0
        while idx < ids.count {
            let end = min(idx + cols, ids.count)
            let slice = Array(ids[idx..<end])
            rows.append(LCKingdomGridRow(id: slice[0], kingdoms: slice))
            idx = end
        }
        return rows
    }

    // MARK: - Local Profile Merging & Formatters

    private func toggleSearchBar() {
        withAnimation(.easeInOut(duration: 0.16)) {
            if isSearchVisible {
                searchText = ""
                isSearchVisible = false
                isSearchFieldFocused = false
            } else {
                isSearchVisible = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    isSearchFieldFocused = true
                }
            }
        }
    }

    private func refreshLocalProfilesSnapshot() {
        localSnapshotTask?.cancel()
        var knownFPIDsByGame: [LCManagedGameCode: Set<String>] = [:]
        var knownUIDsByGame: [LCManagedGameCode: Set<Int64>] = [:]
        for item in agent.accountCatalog {
            let g = item.resolvedGameCode
            if let fpid = item.fpid, !fpid.isEmpty {
                knownFPIDsByGame[g, default: []].insert(fpid)
            }
            if let uid = item.uid, uid > 0 {
                knownUIDsByGame[g, default: []].insert(uid)
            }
        }
        let visibleApps = sharedModel.isHiddenAppUnlocked
            ? (sharedModel.apps + sharedModel.hiddenApps)
            : sharedModel.apps

        var containers: [(folderName: String, url: URL, bundleId: String, gameCode: LCManagedGameCode?, isBound: Bool)] = []
        for app in visibleApps {
            let bid = app.bundleIdentifier
            let gCode = LCGameRegistry.profile(forBundleIdentifier: bid)?.code
            for c in app.uiContainers {
                containers.append((
                    folderName: c.folderName,
                    url: c.containerURL,
                    bundleId: bid,
                    gameCode: gCode,
                    isBound: bindingStore.binding(for: c.folderName) != nil
                ))
            }
        }

        localSnapshotTask = Task.detached(priority: .utility) {
            var nextProfiles: [String: LCLocalGamePrefsProfile] = [:]
            var unmanagedByGame: [LCManagedGameCode: Int] = [:]
            for item in containers {
                if Task.isCancelled { return }
                if let prof = LCLocalGamePrefsProfile.read(from: item.url, bundleIdentifier: item.bundleId) {
                    nextProfiles[item.folderName] = prof
                    if let gCode = item.gameCode {
                        let matchedInPool = (prof.fpid != nil && knownFPIDsByGame[gCode]?.contains(prof.fpid!) == true) ||
                            (prof.uid != nil && knownUIDsByGame[gCode]?.contains(prof.uid!) == true)
                        if !item.isBound && !matchedInPool && prof.hasValidGameAccount {
                            unmanagedByGame[gCode, default: 0] += 1
                        }
                    }
                }
            }
            if Task.isCancelled { return }
            let finalProfiles = nextProfiles
            let finalUnmanagedByGame = unmanagedByGame
            await MainActor.run {
                localProfilesByContainer = finalProfiles
                unmanagedCountByGame = finalUnmanagedByGame
            }
        }
    }

    private func localFallbackProfile(for item: LCControlAccountCatalogItem) -> LCLocalGamePrefsProfile? {
        guard let uuid = item.thisDeviceContainerUuid else { return nil }
        return localProfilesByContainer[uuid]
    }

    private func effectiveKingdomId(for item: LCControlAccountCatalogItem) -> Int? {
        if let k = item.homeKid, k > 0 { return k }
        if let lk = localFallbackProfile(for: item)?.kingdomId, lk > 0 { return lk }
        return nil
    }

    private func effectiveUID(for item: LCControlAccountCatalogItem) -> Int64? {
        if let u = item.uid, u > 0 { return u }
        if let lu = localFallbackProfile(for: item)?.uid, lu > 0 { return lu }
        return nil
    }

    private func effectiveFurnaceLv(for item: LCControlAccountCatalogItem) -> Int? {
        if let lv = item.furnaceLv, lv > 0 { return lv }
        if let llv = localFallbackProfile(for: item)?.furnaceLv, llv > 0 { return llv }
        return nil
    }

    private func effectiveLanguage(for item: LCControlAccountCatalogItem) -> String? {
        if let l = item.gameLanguage, !l.isEmpty { return l }
        return localFallbackProfile(for: item)?.gameLanguage
    }

    private func effectiveLastLoginDate(for item: LCControlAccountCatalogItem) -> Date? {
        let serverDate = item.lastLoginDate
        let localDate = localFallbackProfile(for: item)?.lastLoginAt
        switch (serverDate, localDate) {
        case (let s?, let l?): return max(s, l)
        case (let s?, nil): return s
        case (nil, let l?): return l
        case (nil, nil): return nil
        }
    }

    private func displayTitle(for item: LCControlAccountCatalogItem) -> String {
        let trimmed = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let isGenericAutoLabel = trimmed.isEmpty ||
            trimmed == item.accountId ||
            trimmed.lowercased() == "default" ||
            trimmed.hasPrefix("ios-") ||
            trimmed.hasPrefix("CC-g")
        if !isGenericAutoLabel {
            return trimmed
        }
        if let uid = effectiveUID(for: item), uid > 0 {
            return "UID \(uid)"
        }
        if let fpid = item.fpid, !fpid.isEmpty {
            return "FPID \(fpid)"
        }
        return trimmed.isEmpty ? item.accountId : trimmed
    }

    private func formattedShortLanguage(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("zh-cn") || lower.hasPrefix("zh_cn") || lower.contains("hans") {
            return "lc.accounts.lang.zhHans".loc
        }
        if lower.hasPrefix("zh-tw") || lower.hasPrefix("zh_tw") || lower.hasPrefix("zh-hk") || lower.contains("hant") {
            return "lc.accounts.lang.zhHant".loc
        }
        if lower.hasPrefix("en") { return "EN" }
        if lower.hasPrefix("ja") { return "lc.accounts.lang.ja".loc }
        if lower.hasPrefix("ko") { return "lc.accounts.lang.ko".loc }
        if lower.hasPrefix("ru") { return "RU" }
        if lower.hasPrefix("de") { return "DE" }
        if lower.hasPrefix("fr") { return "FR" }
        if lower.hasPrefix("es") { return "ES" }
        if lower.hasPrefix("pt") { return "PT" }
        if lower.hasPrefix("ar") { return "AR" }
        return raw.uppercased()
    }

    private func formattedCreatedDateText(for item: LCControlAccountCatalogItem) -> String {
        let created = item.roleCreatedDate ?? localFallbackProfile(for: item)?.roleCreatedAt ?? item.createdDate ?? item.latestBackupDate
        guard let created else { return "" }
        let shortStr = LCAccountTimeFormatter.compactCreatedDate(created, now: nowDate)
        return "lc.accounts.createdAtShort %@".localizeWithFormat(shortStr)
    }

    private func resolvedLoginMethodText(for item: LCControlAccountCatalogItem, effectiveState: String) -> (label: String, isProtocol: Bool, isThisDevice: Bool)? {
        if item.isProtoCrawling || effectiveState == LCControlSceneState.serverActive.rawValue || item.lastLoginMethod == "protocol" {
            return ("lc.accounts.loginMethod.protocol".loc, true, false)
        }
        if item.isActiveOnThisDevice || item.lastLoginOnThisDevice == true {
            return ("lc.accounts.loginMethod.thisDevice".loc, false, true)
        }
        if item.isActiveOnOtherDevice {
            let dev = (item.activeDeviceName?.isEmpty == false ? item.activeDeviceName : item.activeDeviceId) ?? ""
            let text = dev.isEmpty ? "lc.accounts.loginMethod.otherDeviceGeneric".loc : dev
            return (text, false, false)
        }
        if item.lastLoginMethod == "device" {
            if let dev = item.lastLoginDeviceName, !dev.isEmpty {
                return (dev, false, false)
            }
            if let devId = item.lastLoginDeviceId, !devId.isEmpty {
                return (devId, false, false)
            }
            return ("lc.accounts.loginMethod.thisDevice".loc, false, true)
        }
        // Fallback when backend has not yet upgraded: infer from local plist login time or latest source device
        if let localLogin = localFallbackProfile(for: item)?.lastLoginAt,
           (item.lastLoginDate == nil || localLogin >= item.lastLoginDate!) {
            return ("lc.accounts.loginMethod.thisDevice".loc, false, true)
        }
        if item.lastLoginDate != nil {
            if let srcId = item.latestSourceDeviceId, !srcId.isEmpty {
                if srcId == agent.currentDeviceId {
                    return ("lc.accounts.loginMethod.thisDevice".loc, false, true)
                }
                let name = (item.latestSourceDeviceName?.isEmpty == false) ? item.latestSourceDeviceName! : srcId
                return (name, false, false)
            }
        }
        return nil
    }

    private func formattedLoginSummary(for item: LCControlAccountCatalogItem, effectiveState: String) -> (icon: String, text: String, tint: Color, emphasize: Bool) {
        let method = resolvedLoginMethodText(for: item, effectiveState: effectiveState)
        if effectiveState == LCControlSceneState.phoneActive.rawValue {
            let suffix = method.map { " · \($0.label)" } ?? ""
            let color: Color = item.isActiveOnThisDevice ? .blue : .orange
            return ("bolt.horizontal.fill", "\("lc.accounts.time.online".loc)\(suffix)", color, true)
        }
        if item.isProtoCrawling || effectiveState == LCControlSceneState.serverActive.rawValue {
            let timeStr = effectiveLastLoginDate(for: item).map { LCAccountTimeFormatter.compactRelative(from: $0, now: nowDate) } ?? "lc.accounts.time.online".loc
            return ("antenna.radiowaves.left.and.right", "\("lc.accounts.loginPrefix %@".localizeWithFormat(timeStr)) · \("lc.accounts.loginMethod.protocol".loc)", .purple, true)
        }
        guard let date = effectiveLastLoginDate(for: item) else {
            return ("clock", "lc.accounts.loginPrefix %@".localizeWithFormat("—"), .secondary, false)
        }
        let rel = LCAccountTimeFormatter.compactRelative(from: date, now: nowDate)
        let prefix = "lc.accounts.loginPrefix %@".localizeWithFormat(rel)
        if let method {
            let color: Color = method.isProtocol ? .purple : .secondary
            return (method.isProtocol ? "antenna.radiowaves.left.and.right" : "clock", "\(prefix) · \(method.label)", color, method.isProtocol)
        }
        return ("clock", prefix, .secondary, false)
    }

    // MARK: - Status & Filter Helpers

    private var connectionDotColor: Color {
        switch agent.connectionState {
        case .connected: return .green
        case .connecting: return .blue
        case .failed: return .red
        case .disconnected, .unconfigured: return .secondary
        }
    }

    private func filterAccentColor(_ tab: LCAccountFilterTab) -> Color {
        switch tab {
        case .all: return .accentColor
        case .idle: return .green
        case .phoneBusy: return .blue
        case .protoBusy: return .purple
        }
    }

    private func statusColor(for item: LCControlAccountCatalogItem, effectiveState: String) -> Color {
        if item.isProtoCrawling || effectiveState == LCControlSceneState.serverActive.rawValue {
            return .purple
        }
        if item.isActiveOnThisDevice {
            return .blue
        }
        if item.isActiveOnOtherDevice {
            return .orange
        }
        if effectiveState == LCControlSceneState.cooldown.rawValue {
            return .orange
        }
        if effectiveState == LCControlSceneState.blocked.rawValue {
            return .red
        }
        if effectiveState == LCControlSceneState.noMaterial.rawValue || item.currentBackupId == nil {
            return .gray
        }
        return .green
    }

    private func effectiveSceneState(for item: LCControlAccountCatalogItem, remCooldown: Int) -> String {
        if item.sceneState == LCControlSceneState.cooldown.rawValue && remCooldown <= 0 {
            return (item.currentBackupId != nil) ? LCControlSceneState.idleReady.rawValue : LCControlSceneState.noMaterial.rawValue
        }
        return item.sceneState
    }

    private func isEffectivelyIdle(_ item: LCControlAccountCatalogItem) -> Bool {
        let rem = remainingCooldownSeconds(for: item)
        return (item.sceneState == LCControlSceneState.idleReady.rawValue) ||
            (item.sceneState == LCControlSceneState.cooldown.rawValue && rem <= 0 && item.currentBackupId != nil)
    }

    private func remainingCooldownSeconds(for item: LCControlAccountCatalogItem) -> Int {
        guard let until = item.cooldownDate else { return 0 }
        return max(0, Int(ceil(until.timeIntervalSince(nowDate))))
    }

    private func checkCooldownExpiration(at tick: Date) {
        let activeNow = agent.accountCatalog.contains { item in
            guard item.sceneState == LCControlSceneState.cooldown.rawValue, let until = item.cooldownDate else {
                return false
            }
            return until > tick
        }
        if hadActiveCooldown && !activeNow {
            Task { await reloadCatalog(silent: true) }
        }
        hadActiveCooldown = activeNow
    }

    private func matchesFilter(_ item: LCControlAccountCatalogItem, tab: LCAccountFilterTab) -> Bool {
        switch tab {
        case .all:
            return true
        case .idle:
            return isEffectivelyIdle(item)
        case .phoneBusy:
            return item.isActiveOnThisDevice || item.isActiveOnOtherDevice
        case .protoBusy:
            return item.isProtoCrawling || item.sceneState == LCControlSceneState.serverActive.rawValue
        }
    }

    private func countForFilter(_ tab: LCAccountFilterTab) -> Int {
        gameScopedCatalog.filter { matchesFilter($0, tab: tab) }.count
    }

    private var filteredAccounts: [LCControlAccountCatalogItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let langSearchMap = q.isEmpty ? [:] : LCControlKingdomItem.localizedSearchMap()
        let kMap = selectedKingdomsById
        return gameScopedCatalog.filter { item in
            guard matchesFilter(item, tab: selectedFilter) else { return false }
            guard !q.isEmpty else { return true }
            if item.accountId.lowercased().contains(q) { return true }
            if item.label.lowercased().contains(q) { return true }
            if let fpid = item.fpid?.lowercased(), fpid.contains(q) { return true }
            if let kid = effectiveKingdomId(for: item) {
                if "k\(kid)".contains(q) || "#\(kid)".contains(q) || "\(kid)".contains(q) { return true }
                if let kMeta = kMap[kid] {
                    if (kMeta.name ?? "").lowercased().contains(q) { return true }
                    let resolvedKey = kMeta.resolvedLanguageKey
                    if !resolvedKey.isEmpty && resolvedKey.lowercased().contains(q) { return true }
                    let lookupKey = !resolvedKey.isEmpty ? resolvedKey : (kMeta.languageId == 1 ? "all" : "")
                    if let pair = langSearchMap[lookupKey], pair.badge.contains(q) || pair.display.contains(q) {
                        return true
                    }
                }
            }
            if let uid = effectiveUID(for: item), "\(uid)".contains(q) { return true }
            if let lang = effectiveLanguage(for: item)?.lowercased(), lang.contains(q) { return true }
            if let dev = item.activeDeviceName?.lowercased(), dev.contains(q) { return true }
            if let src = item.latestSourceDeviceName?.lowercased(), src.contains(q) { return true }
            return false
        }
    }

    // MARK: - Network Actions

    private func reloadCatalog(silent: Bool, forceKingdoms: Bool = false) async {
        do {
            try await agent.refreshAccountCatalog()
            if forceKingdoms {
                await agent.refreshKingdomCatalogIfNeeded(game: selectedGame, remoteVersion: nil, force: true)
            }
        } catch {
            if !silent {
                alertTitle = "lc.common.error".loc
                alertMessage = error.localizedDescription
                showAlert = true
            }
        }
    }

    private func ensureTargetAppUnlocked(for item: LCControlAccountCatalogItem) async -> Bool {
        if sharedModel.isHiddenAppUnlocked {
            return true
        }
        let targetApp: LCAppModel? = {
            if let uuid = item.thisDeviceContainerUuid, !uuid.isEmpty,
               let (appModel, _) = LCMaterialService.shared.findContainerAndApp(containerUUID: uuid) {
                return appModel
            }
            return LCMaterialService.shared.findAppModel(bundleIdentifier: item.resolvedBundleIdentifier)
        }()
        guard let targetApp, (targetApp.appInfo.isLocked || targetApp.appInfo.isHidden) else {
            return true
        }
        do {
            return try await LCUtils.authenticateUser()
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
            return false
        }
    }

    private func performSyncOnly(_ item: LCControlAccountCatalogItem) async {
        guard await ensureTargetAppUnlocked(for: item) else { return }
        busyAccountId = item.accountId
        defer { busyAccountId = nil }
        do {
            let out = try await agent.syncAccountToThisDevice(accountId: item.accountId)
            alertTitle = "lc.common.success".loc
            alertMessage = "lc.accounts.syncSuccessMsg %@ %lld".localizeWithFormat(out.containerName, Int64(out.keychainGroupId))
            showAlert = true
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    private func performSwitchAndLaunch(_ item: LCControlAccountCatalogItem) async {
        guard await ensureTargetAppUnlocked(for: item) else { return }
        busyAccountId = item.accountId
        defer { busyAccountId = nil }
        do {
            try await agent.switchAndLaunchAccount(item: item)
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    private func performStopLocal(_ item: LCControlAccountCatalogItem) async {
        guard await ensureTargetAppUnlocked(for: item) else { return }
        busyAccountId = item.accountId
        defer { busyAccountId = nil }
        do {
            try await agent.stopLocalRunningAccount(item: item)
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    private func performReclaim(_ item: LCControlAccountCatalogItem) async {
        busyAccountId = item.accountId
        defer { busyAccountId = nil }
        do {
            try await agent.reclaimAccountFromOtherDevice(accountId: item.accountId)
            alertTitle = "lc.common.success".loc
            alertMessage = "lc.accounts.reclaimSuccessMsg %@".localizeWithFormat(displayTitle(for: item))
            showAlert = true
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }
}

// MARK: - Relative & Exact Time Formatter

private enum LCAccountTimeFormatter {
    static func compactRelative(from date: Date, now: Date) -> String {
        let delta = max(0, Int(now.timeIntervalSince(date)))
        if delta < 60 {
            return "lc.accounts.time.justNow".loc
        }
        if delta < 3600 {
            return "lc.accounts.time.minsAgo %lld".localizeWithFormat(Int64(delta / 60))
        }
        if delta < 86400 {
            return "lc.accounts.time.hoursAgo %lld".localizeWithFormat(Int64(delta / 3600))
        }
        return "lc.accounts.time.daysAgo %lld".localizeWithFormat(Int64(delta / 86400))
    }

    static func compactCreatedDate(_ date: Date, now: Date) -> String {
        let cal = Calendar.current
        let df = DateFormatter()
        if cal.component(.year, from: date) == cal.component(.year, from: now) {
            df.dateFormat = "MM-dd"
        } else {
            df.dateFormat = "yy-MM-dd"
        }
        return df.string(from: date)
    }

    static func exactDateTime(_ date: Date?) -> String {
        guard let date else { return "—" }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df.string(from: date)
    }
}

// MARK: - Long-Press Full Account Detail Sheet (Apple Inset Grouped Style)

private struct LCAccountDetailSheet: View {
    let item: LCControlAccountCatalogItem
    let localProfile: LCLocalGamePrefsProfile?
    let nowDate: Date
    let isBusy: Bool
    let onLaunchOrSwitch: () -> Void
    let onSyncOnly: () -> Void
    let onStopLocal: () -> Void
    let onReclaimOther: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copiedField: String? = nil

    private var kingdomId: Int? { item.homeKid ?? localProfile?.kingdomId }
    private var uidVal: Int64? { item.uid ?? localProfile?.uid }
    private var furnaceVal: Int? { (item.furnaceLv ?? 0) > 0 ? item.furnaceLv : localProfile?.furnaceLv }
    private var langVal: String? { (item.gameLanguage?.isEmpty == false) ? item.gameLanguage : localProfile?.gameLanguage }
    private var countryVal: String? { (item.countryCode?.isEmpty == false) ? item.countryCode : localProfile?.countryCode }
    private var loginStatusVal: String? { (item.loginStatus?.isEmpty == false) ? item.loginStatus : localProfile?.loginStatus }
    private var lastLoginVal: Date? {
        switch (item.lastLoginDate, localProfile?.lastLoginAt) {
        case (let s?, let l?): return max(s, l)
        case (let s?, nil): return s
        case (nil, let l?): return l
        case (nil, nil): return nil
        }
    }
    private var roleCreatedVal: Date? { item.roleCreatedDate ?? localProfile?.roleCreatedAt ?? item.createdDate }

    private var heroTitle: String {
        if let uid = uidVal, uid > 0 {
            return "UID \(uid)"
        }
        if let kid = kingdomId, kid > 0 {
            return "lc.accounts.kingdomTitle %@".localizeWithFormat(String(kid))
        }
        return item.accountId
    }

    private var loginMethodDetailText: String {
        if item.isProtoCrawling || item.sceneState == LCControlSceneState.serverActive.rawValue || item.lastLoginMethod == "protocol" {
            return "lc.accounts.loginMethod.protocol".loc
        }
        if item.isActiveOnThisDevice || item.lastLoginOnThisDevice == true {
            return "lc.accounts.loginMethod.thisDevice".loc
        }
        if item.isActiveOnOtherDevice {
            let dev = (item.activeDeviceName?.isEmpty == false ? item.activeDeviceName : item.activeDeviceId) ?? ""
            return dev.isEmpty
                ? "lc.accounts.loginMethod.otherDeviceGeneric".loc
                : "lc.accounts.loginMethod.otherDeviceNamed %@".localizeWithFormat(dev)
        }
        if item.lastLoginMethod == "device" {
            let dev = (item.lastLoginDeviceName?.isEmpty == false ? item.lastLoginDeviceName : item.lastLoginDeviceId) ?? ""
            return dev.isEmpty
                ? "lc.accounts.loginMethod.thisDevice".loc
                : "lc.accounts.loginMethod.otherDeviceNamed %@".localizeWithFormat(dev)
        }
        if localProfile?.lastLoginAt != nil {
            return "lc.accounts.loginMethod.thisDevice".loc
        }
        return "—"
    }

    private var remCooldown: Int {
        guard let until = item.cooldownDate else { return 0 }
        return max(0, Int(ceil(until.timeIntervalSince(nowDate))))
    }

    var body: some View {
        NavigationView {
            List {
                // Hero Summary Section
                Section {
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.14))
                                    .frame(width: 52, height: 52)
                                VStack(spacing: 1) {
                                    Text("K")
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .foregroundStyle(Color.accentColor.opacity(0.8))
                                    Text(verbatim: kingdomId.map { String($0) } ?? "—")
                                        .font(.system(size: 15, weight: .bold, design: .rounded))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: heroTitle)
                                    .font(.headline)
                                Text(item.statusText)
                                    .font(.subheadline)
                                    .foregroundStyle(statusHighlightColor)
                            }
                            Spacer()
                        }

                        Divider()

                        HStack(spacing: 0) {
                            metricBox(
                                title: "lc.accounts.detail.furnace".loc,
                                value: (furnaceVal ?? 0) > 0 ? "Lv.\(furnaceVal!)" : "—",
                                tint: .orange
                            )
                            Divider().frame(height: 28)
                            metricBox(
                                title: "lc.accounts.detail.language".loc,
                                value: langVal ?? "—",
                                tint: .primary
                            )
                            Divider().frame(height: 28)
                            metricBox(
                                title: "lc.accounts.detail.lastLogin".loc,
                                value: item.sceneState == LCControlSceneState.phoneActive.rawValue
                                    ? "lc.accounts.time.online".loc
                                    : (lastLoginVal.map { LCAccountTimeFormatter.compactRelative(from: $0, now: nowDate) } ?? "—"),
                                tint: .blue
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Section 1: Game Character Profile
                Section("lc.accounts.detail.sectionProfile".loc) {
                    copyableInfoRow(label: "lc.accounts.detail.kingdom".loc, value: kingdomId.map { "#\(String($0))" } ?? "—", copyValue: kingdomId.map { String($0) })
                    copyableInfoRow(label: "lc.accounts.detail.uid".loc, value: uidVal.map { String($0) } ?? "—", copyValue: uidVal.map { String($0) }, monospaced: true)
                    copyableInfoRow(label: "lc.accounts.detail.fpid".loc, value: item.fpid ?? localProfile?.fpid ?? "—", copyValue: item.fpid ?? localProfile?.fpid, monospaced: true)
                    infoRow(label: "lc.accounts.detail.furnace".loc, value: (furnaceVal ?? 0) > 0 ? "Lv.\(String(furnaceVal!))" : "—")
                    infoRow(label: "lc.accounts.detail.language".loc, value: langVal ?? "—")
                    infoRow(label: "lc.accounts.detail.country".loc, value: countryVal ?? "—")
                    infoRow(label: "lc.accounts.detail.loginType".loc, value: loginStatusVal ?? "—")
                    infoRow(label: "lc.accounts.detail.lastLoginExact".loc, value: LCAccountTimeFormatter.exactDateTime(lastLoginVal))
                    infoRow(label: "lc.accounts.detail.lastLoginMethod".loc, value: loginMethodDetailText)
                    if let roleCreatedVal {
                        infoRow(label: "lc.accounts.detail.roleCreated".loc, value: LCAccountTimeFormatter.exactDateTime(roleCreatedVal))
                    }
                    if let route = item.loginServerRoute, !route.isEmpty {
                        infoRow(label: "lc.accounts.detail.loginRoute".loc, value: route, monospaced: true)
                    }
                }

                // Section 2: Real-Time Occupancy & Protocol Status
                Section("lc.accounts.detail.sectionOccupancy".loc) {
                    infoRow(label: "lc.accounts.detail.sceneState".loc, value: item.statusText)
                    if let dev = item.activeDeviceName ?? item.activeDeviceId, !dev.isEmpty {
                        infoRow(label: "lc.accounts.detail.activeDevice".loc, value: dev)
                    }
                    if let pStatus = item.protoStatus, !pStatus.isEmpty {
                        infoRow(label: "lc.accounts.detail.protoStatus".loc, value: pStatus, monospaced: true)
                    }
                    if let stage = item.protoLiveStage, !stage.isEmpty {
                        infoRow(label: "lc.accounts.detail.protoStage".loc, value: stage)
                    }
                    if remCooldown > 0 {
                        infoRow(label: "lc.accounts.detail.cooldown".loc, value: "\(remCooldown)s")
                    }
                }

                // Section 3: Multi-Device Sync & Local Container
                Section("lc.accounts.detail.sectionSync".loc) {
                    copyableInfoRow(label: "lc.accounts.detail.accountId".loc, value: item.accountId, copyValue: item.accountId, monospaced: true)
                    infoRow(label: "lc.accounts.detail.latestBackup".loc, value: item.currentBackupId.map { "#\($0)" } ?? "—", monospaced: true)
                    if let backupAt = item.latestBackupDate {
                        infoRow(label: "lc.accounts.detail.backupTime".loc, value: LCAccountTimeFormatter.exactDateTime(backupAt))
                    }
                    if let src = item.latestSourceDeviceName ?? item.latestSourceDeviceId, !src.isEmpty {
                        infoRow(label: "lc.accounts.detail.sourceDevice".loc, value: src)
                    }
                    if let team = item.backupTeamIdentifier, !team.isEmpty {
                        infoRow(label: "TeamID", value: item.teamCompatible ? team : "\(team) (\("lc.accounts.detail.teamIncompatible".loc))", monospaced: true)
                    }
                    if let cuuid = item.thisDeviceContainerUuid, !cuuid.isEmpty {
                        copyableInfoRow(label: "lc.accounts.detail.localContainer".loc, value: cuuid, copyValue: cuuid, monospaced: true)
                        infoRow(label: "lc.accounts.detail.keychainGroup".loc, value: "shared.\(item.thisDeviceGroupId)", monospaced: true)
                    } else {
                        infoRow(label: "lc.accounts.detail.localContainer".loc, value: "lc.accounts.detail.notSyncedYet".loc)
                    }
                }

                // Section 4: Actions
                Section {
                    if item.isActiveOnThisDevice {
                        Button(role: .destructive) {
                            onStopLocal()
                        } label: {
                            Label("lc.accounts.stopAndSync".loc, systemImage: "stop.circle.fill")
                        }
                        .disabled(isBusy)
                    } else if item.isActiveOnOtherDevice && item.activeDeviceOnline && item.sceneState == LCControlSceneState.phoneActive.rawValue {
                        Button {
                            onReclaimOther()
                        } label: {
                            Label("lc.accounts.reclaimFromOther".loc, systemImage: "arrow.uturn.backward.circle")
                                .foregroundStyle(.orange)
                        }
                        .disabled(isBusy)
                    } else if item.currentBackupId != nil && item.teamCompatible && !item.isProtoCrawling && item.sceneState != LCControlSceneState.blocked.rawValue {
                        if remCooldown <= 0 {
                            Button {
                                onLaunchOrSwitch()
                            } label: {
                                Label(
                                    (!item.hasLocalContainer || item.needsSyncOnThisDevice) ? "lc.accounts.switchAndLaunch".loc : "lc.accounts.launchGame".loc,
                                    systemImage: "play.fill"
                                )
                            }
                            .disabled(isBusy)
                        }
                        if !item.hasLocalContainer || item.needsSyncOnThisDevice {
                            Button {
                                onSyncOnly()
                            } label: {
                                Label("lc.accounts.syncOnly".loc, systemImage: "icloud.and.arrow.down")
                            }
                            .disabled(isBusy)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("lc.accounts.detail.title".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.done".loc) {
                        dismiss()
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let copiedField {
                    Text("\("lc.accounts.detail.copied".loc): \(copiedField)")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.85))
                        .foregroundStyle(Color(UIColor.systemBackground))
                        .clipShape(Capsule())
                        .padding(.bottom, 16)
                        .transition(.opacity)
                }
            }
        }
    }

    private var statusHighlightColor: Color {
        if item.isProtoCrawling || item.sceneState == LCControlSceneState.serverActive.rawValue { return .purple }
        if item.isActiveOnThisDevice { return .blue }
        if item.isActiveOnOtherDevice || item.sceneState == LCControlSceneState.cooldown.rawValue { return .orange }
        if item.sceneState == LCControlSceneState.blocked.rawValue { return .red }
        return .green
    }

    private func metricBox(title: String, value: String, tint: Color) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    private func infoRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(verbatim: value)
                .font(monospaced ? .system(.subheadline, design: .monospaced) : .subheadline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
    }

    private func copyableInfoRow(label: String, value: String, copyValue: String?, monospaced: Bool = false) -> some View {
        Button {
            guard let copyValue, !copyValue.isEmpty else { return }
            UIPasteboard.general.string = copyValue
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation { copiedField = label }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                withAnimation {
                    if copiedField == label { copiedField = nil }
                }
            }
        } label: {
            HStack {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Text(verbatim: value)
                    .font(monospaced ? .system(.subheadline, design: .monospaced) : .subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                if let copyValue, !copyValue.isEmpty {
                    Image(systemName: "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                }
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Sheet for Importing Local Unmanaged Containers

private struct LCRegisterLocalContainerSheet: View {
    let initialGame: LCManagedGameCode
    @Binding var isPresented: Bool
    let onSuccess: (String) -> Void

    @ObservedObject private var bindingStore = LCControlBindingStore.shared
    @ObservedObject private var agent = LCControlAgent.shared
    @EnvironmentObject private var sharedModel: SharedModel

    @State private var filterAllGames: Bool = false
    @State private var customLabels: [String: String] = [:]
    @State private var uploadingUUID: String?
    @State private var errorText: String?
    @State private var entries: [LocalContainerEntry] = []
    @State private var isLoadingEntries: Bool = true

    private var visibleEntries: [LocalContainerEntry] {
        if filterAllGames {
            return entries
        }
        return entries.filter { LCGameRegistry.profile(forBundleIdentifier: $0.bundleId)?.code == initialGame }
    }

    private struct LocalContainerEntry: Identifiable {
        var id: String { containerFolderName }
        let appName: String
        let bundleId: String
        let containerFolderName: String
        let containerName: String
        let keychainGroupId: Int
        let isLockedApp: Bool
        let boundAccount: LCControlBindingRecord?
        let profile: LCLocalGamePrefsProfile?
        let isRunning: Bool

        var suggestedLabel: String {
            if let existing = boundAccount?.label, !existing.isEmpty {
                return existing
            }
            let rawName = containerName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawName.isEmpty && rawName.lowercased() != "default" && !rawName.hasPrefix("CC-g") && rawName != containerFolderName {
                return rawName
            }
            if let uid = profile?.uid, uid > 0 {
                return "UID \(uid)"
            }
            return rawName.isEmpty ? "UID" : rawName
        }
    }

    private func loadEntries() async {
        isLoadingEntries = true
        let visibleApps = sharedModel.isHiddenAppUnlocked
            ? (sharedModel.apps + sharedModel.hiddenApps)
            : sharedModel.apps

        var snapshots: [(appName: String, bundleId: String, isLocked: Bool, container: LCContainer, bound: LCControlBindingRecord?, isRunning: Bool)] = []
        for app in visibleApps {
            let appName = app.appInfo.displayName() ?? app.bundleIdentifier
            let bid = app.bundleIdentifier
            let isLocked = app.appInfo.isLocked || app.appInfo.isHidden
            for c in app.uiContainers {
                snapshots.append((
                    appName: appName,
                    bundleId: bid,
                    isLocked: isLocked,
                    container: c,
                    bound: bindingStore.binding(for: c.folderName),
                    isRunning: MultitaskManager.isUsing(container: c.folderName) ||
                        LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName) != nil
                ))
            }
        }

        let built = await Task.detached(priority: .userInitiated) {
            var list: [LocalContainerEntry] = []
            for snap in snapshots {
                snap.container.reloadInfoPlist()
                let prof = LCLocalGamePrefsProfile.read(from: snap.container.containerURL, bundleIdentifier: snap.bundleId)
                list.append(LocalContainerEntry(
                    appName: snap.appName,
                    bundleId: snap.bundleId,
                    containerFolderName: snap.container.folderName,
                    containerName: snap.container.name,
                    keychainGroupId: snap.container.keychainGroupId,
                    isLockedApp: snap.isLocked,
                    boundAccount: snap.bound,
                    profile: prof,
                    isRunning: snap.isRunning
                ))
            }
            return list.sorted { a, b in
                let aUnbound = (a.boundAccount == nil)
                let bUnbound = (b.boundAccount == nil)
                if aUnbound != bUnbound { return aUnbound }
                return (a.profile?.kingdomId ?? 999999) < (b.profile?.kingdomId ?? 999999)
            }
        }.value

        entries = built
        isLoadingEntries = false
    }

    var body: some View {
        NavigationView {
            List {
                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Picker("", selection: $filterAllGames) {
                        Text(LCGameRegistry.profile(forGameCode: initialGame).localizationKey.loc).tag(false)
                        Text("lc.accounts.import.filterAllGames".loc).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.vertical, 2)

                    if isLoadingEntries {
                        ProgressView()
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else if visibleEntries.isEmpty {
                        Text("lc.accounts.noLocalContainers".loc)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(visibleEntries) { entry in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(spacing: 6) {
                                    if let gp = LCGameRegistry.profile(forBundleIdentifier: entry.bundleId) {
                                        Text(verbatim: gp.badgeCode)
                                            .font(.system(size: 10, weight: .bold, design: .rounded))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(gp.code == .kingshot ? Color.orange.opacity(0.16) : Color.blue.opacity(0.14))
                                            .foregroundStyle(gp.code == .kingshot ? Color.orange : Color.blue)
                                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                    }
                                    if let kid = entry.profile?.kingdomId, kid > 0 {
                                        Text(verbatim: "#\(kid)")
                                            .font(.system(size: 12, weight: .bold, design: .rounded))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor.opacity(0.15))
                                            .foregroundStyle(Color.accentColor)
                                            .clipShape(Capsule())
                                    }
                                    Text(entry.containerName)
                                        .font(.subheadline.weight(.semibold))
                                    Text("g\(entry.keychainGroupId)")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let bound = entry.boundAccount {
                                        Text(bound.accountId)
                                            .font(.caption2)
                                            .foregroundStyle(.green)
                                    }
                                }

                                if let prof = entry.profile, prof.hasValidGameAccount {
                                    HStack(spacing: 8) {
                                        if let uid = prof.uid, uid > 0 {
                                            Text(verbatim: "UID: \(uid)")
                                                .font(.system(.caption, design: .monospaced))
                                        }
                                        if let lv = prof.furnaceLv, lv > 0 {
                                            let badgeKey = LCGameRegistry.profile(forBundleIdentifier: entry.bundleId)?.cityLevelBadgeLocKey ?? "lc.accounts.furnaceBadge %lld"
                                            Text(badgeKey.localizeWithFormat(Int64(lv)))
                                                .font(.caption)
                                                .foregroundStyle(.orange)
                                        }
                                        if let lang = prof.gameLanguage, !lang.isEmpty {
                                            Text(lang)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .foregroundStyle(.secondary)
                                } else {
                                    Text("\(entry.appName) (\(entry.bundleId))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                HStack(spacing: 8) {
                                    TextField(
                                        "lc.accounts.customLabelPlaceholder".loc,
                                        text: Binding<String>(
                                            get: { customLabels[entry.id] ?? entry.suggestedLabel },
                                            set: { customLabels[entry.id] = $0 }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)

                                    Button {
                                        Task { await upload(entry) }
                                    } label: {
                                        if uploadingUUID == entry.id {
                                            ProgressView()
                                        } else {
                                            Text(entry.boundAccount == nil ? "lc.accounts.btn.importShort".loc : "lc.accounts.btn.reuploadShort".loc)
                                                .font(.caption.weight(.semibold))
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(uploadingUUID != nil || entry.isRunning)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                } header: {
                    Text("lc.accounts.localContainersHeader".loc)
                } footer: {
                    Text("lc.accounts.localContainersFooter".loc)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("lc.accounts.menu.importLocal".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.done".loc) {
                        isPresented = false
                    }
                }
            }
            .task {
                await loadEntries()
            }
            .onChange(of: sharedModel.isHiddenAppUnlocked) { _ in
                Task { await loadEntries() }
            }
        }
    }

    private func upload(_ entry: LocalContainerEntry) async {
        errorText = nil
        if entry.isLockedApp && !sharedModel.isHiddenAppUnlocked {
            do {
                let authed = try await LCUtils.authenticateUser()
                guard authed else { return }
            } catch {
                errorText = error.localizedDescription
                return
            }
        }
        uploadingUUID = entry.id
        defer { uploadingUUID = nil }
        do {
            let label = customLabels[entry.id] ?? entry.suggestedLabel
            let backupId = try await agent.registerLocalContainerToPool(containerUUID: entry.id, customLabel: label)
            isPresented = false
            onSuccess("\("lc.control.uploadSuccess".loc) (#\(backupId))")
        } catch {
            errorText = error.localizedDescription
        }
    }
}
