//
//  LCControlCenterSettingsView.swift
//  LiveContainerSwiftUI
//
//  Configuration and live diagnostics page for Control Center linkage, managed container leases,
//  manual material upload, and double-confirmed emergency offline unbinding.
//

import SwiftUI

struct LCControlCenterSettingsView: View {
    @ObservedObject private var bindingStore = LCControlBindingStore.shared
    @ObservedObject private var agent = LCControlAgent.shared

    @State private var serverURLInput: String = ""
    @State private var deviceTokenInput: String = ""
    @State private var showTokenPlaintext: Bool = false
    @State private var enabledToggle: Bool = false
    @State private var hotSlotLimitSelection: Int = LCControlBindingStore.defaultHotSlotLimit

    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var showAlert: Bool = false

    @State private var unbindTargetUUID: String?
    @State private var showUnbindConfirm: Bool = false
    @State private var uploadingUUID: String?

    var body: some View {
        Form {
            Section {
                Toggle("lc.control.enable".loc, isOn: $enabledToggle)
                    .onChange(of: enabledToggle) { newVal in
                        bindingStore.isEnabled = newVal
                        agent.reloadConfigurationAndReconnect()
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text("lc.control.serverURL".loc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("wss://lc-control.example.com", text: $serverURLInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("lc.control.deviceToken".loc)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(showTokenPlaintext ? "lc.control.hide".loc : "lc.control.show".loc) {
                            showTokenPlaintext.toggle()
                        }
                        .font(.caption)
                    }
                    if showTokenPlaintext {
                        TextField("wld_...", text: $deviceTokenInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                    } else {
                        SecureField("wld_...", text: $deviceTokenInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Button {
                    saveAndConnect()
                } label: {
                    HStack {
                        Image(systemName: "bolt.horizontal.circle.fill")
                        Text("lc.control.saveAndConnect".loc)
                    }
                }
            } header: {
                Text("lc.control.section.connection".loc)
            } footer: {
                Text("lc.control.section.connectionDesc".loc)
            }

            Section {
                HStack {
                    Text("lc.control.statusLabel".loc)
                    Spacer()
                    Text(agent.connectionState.statusText)
                        .fontWeight(.medium)
                        .foregroundStyle(statusColor)
                }
                HStack {
                    Text("lc.control.deviceId".loc)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = bindingStore.localDeviceID
                        alertTitle = "lc.common.success".loc
                        alertMessage = "lc.control.deviceIdCopied %@".localizeWithFormat(bindingStore.localDeviceID)
                        showAlert = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(bindingStore.localDeviceID)
                                .font(.system(.subheadline, design: .monospaced))
                            Image(systemName: "doc.on.doc")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                HStack {
                    Text("lc.control.deviceModel".loc)
                    Spacer()
                    Text("\(bindingStore.friendlyModelName) (\(bindingStore.hardwareModelIdentifier))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("lc.control.osVersion".loc)
                    Spacer()
                    Text(bindingStore.osVersionDisplay)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("TeamID")
                    Spacer()
                    Text(LCSharedUtils.teamIdentifier() ?? "—")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("LiveProcess")
                    Spacer()
                    Text(LCUtils.liveProcessBundleIdentifier() != nil ? "lc.control.ready".loc : "lc.control.unavailable".loc)
                        .foregroundStyle(LCUtils.liveProcessBundleIdentifier() != nil ? .green : .orange)
                }
                Picker("lc.control.hotSlotLimit".loc, selection: $hotSlotLimitSelection) {
                    ForEach(LCControlBindingStore.hotSlotLimitOptions, id: \.self) { count in
                        Text("lc.control.hotSlotCount %lld".localizeWithFormat(Int64(count))).tag(count)
                    }
                }
                .onChange(of: hotSlotLimitSelection) { newVal in
                    bindingStore.hotSlotLimit = newVal
                }
                if let warn = agent.lastSyncWarning, !warn.isEmpty {
                    Text(warn)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                let activeKey = bindingStore.currentServerEndpointKey
                let currentQueued = bindingStore.snapshotPendingReleases(forServerKey: activeKey).count
                let otherQueued = bindingStore.pendingReleases.count - currentQueued
                if currentQueued > 0 {
                    HStack {
                        Text("lc.control.pendingQueueCurrent".loc)
                        Spacer()
                        Text("\(currentQueued)")
                            .foregroundStyle(.orange)
                    }
                }
                if otherQueued > 0 {
                    HStack {
                        Text("lc.control.pendingQueueOther".loc)
                        Spacer()
                        Button("lc.control.clearOtherQueue %lld".localizeWithFormat(Int64(otherQueued)), role: .destructive) {
                            let allOtherKeys = Set(bindingStore.pendingReleases.compactMap(\.serverEndpointKey)).subtracting([activeKey])
                            for key in allOtherKeys {
                                bindingStore.clearPendingReleases(forServerKey: key)
                            }
                            if bindingStore.pendingReleases.contains(where: { ($0.serverEndpointKey ?? "").isEmpty }) && !activeKey.isEmpty {
                                bindingStore.clearPendingReleases(forServerKey: "")
                            }
                        }
                        .font(.caption)
                    }
                }
                if !agent.lastEventLog.isEmpty {
                    Text(agent.lastEventLog)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Button("lc.control.syncNow".loc) {
                    Task {
                        agent.ensureConnected()
                        await agent.sendDeviceHelloNow()
                    }
                }
            } header: {
                Text("lc.control.section.diagnostics".loc)
            }

            Section {
                let items = Array(bindingStore.bindingsByContainer.values).sorted { $0.accountId < $1.accountId }
                if items.isEmpty {
                    Text("lc.control.noBoundContainers".loc)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(items, id: \.containerUuid) { rec in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(rec.accountId)
                                    .fontWeight(.semibold)
                                if !rec.label.isEmpty && rec.label != rec.accountId {
                                    Text("(\(rec.label))")
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(rec.statusBadgeText)
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(rec.blockLaunch ? Color.orange.opacity(0.18) : Color.green.opacity(0.18))
                                    .foregroundStyle(rec.blockLaunch ? .orange : .green)
                                    .clipShape(Capsule())
                            }
                            Text(rec.containerUuid)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)

                            HStack(spacing: 12) {
                                Button {
                                    Task { await uploadBackup(for: rec.containerUuid) }
                                } label: {
                                    if uploadingUUID == rec.containerUuid {
                                        ProgressView()
                                    } else {
                                        Label("lc.control.uploadBackup".loc, systemImage: "icloud.and.arrow.up")
                                            .font(.caption)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(uploadingUUID != nil || MultitaskManager.isUsing(container: rec.containerUuid))

                                Spacer()

                                Button(role: .destructive) {
                                    unbindTargetUUID = rec.containerUuid
                                    showUnbindConfirm = true
                                } label: {
                                    Label("lc.control.emergencyUnbind".loc, systemImage: "lock.open")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                Text("lc.control.section.managedContainers".loc)
            } footer: {
                Text("lc.control.section.managedDesc".loc)
            }
        }
        .navigationTitle("lc.control.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            serverURLInput = bindingStore.serverURLString
            deviceTokenInput = bindingStore.deviceToken
            enabledToggle = bindingStore.isEnabled
            hotSlotLimitSelection = bindingStore.hotSlotLimit
        }
        .alert(alertTitle, isPresented: $showAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .alert("lc.control.emergencyUnbindTitle".loc, isPresented: $showUnbindConfirm) {
            Button("lc.control.emergencyUnbindConfirm".loc, role: .destructive) {
                if let uuid = unbindTargetUUID {
                    bindingStore.emergencyUnbind(containerUUID: uuid)
                }
                unbindTargetUUID = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                unbindTargetUUID = nil
            }
        } message: {
            Text("lc.control.emergencyUnbindWarn".loc)
        }
    }

    private var statusColor: Color {
        switch agent.connectionState {
        case .connected: return .green
        case .connecting: return .blue
        case .failed: return .red
        case .disconnected, .unconfigured: return .secondary
        }
    }

    private func saveAndConnect() {
        bindingStore.serverURLString = serverURLInput
        bindingStore.deviceToken = deviceTokenInput
        if !serverURLInput.isEmpty && !deviceTokenInput.isEmpty {
            enabledToggle = true
            bindingStore.isEnabled = true
        }
        agent.reloadConfigurationAndReconnect()
        alertTitle = "lc.common.success".loc
        alertMessage = "lc.control.savedMsg".loc
        showAlert = true
    }

    private func uploadBackup(for containerUUID: String) async {
        uploadingUUID = containerUUID
        defer { uploadingUUID = nil }
        do {
            let backupId = try await agent.manualUploadContainerBackup(containerUUID: containerUUID)
            alertTitle = "lc.common.success".loc
            alertMessage = "\("lc.control.uploadSuccess".loc) (#\(backupId))"
            showAlert = true
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }
}
