//
//  LCContainerKeychainView.swift
//  LiveContainerSwiftUI
//
//  Per-container keychain page: inspect, export backup, view backup, restore backup.
//

import SwiftUI
import UniformTypeIdentifiers

private struct LCKeychainShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct LCContainerKeychainView: View {
    @ObservedObject var container: LCContainer
    let appIdentifier: String?

    @State private var summaries: [LCKeychainItemSummary] = []
    @State private var loading = true
    @State private var groupAccessible = true
    @State private var loadError: String?

    @State private var errorShow = false
    @State private var errorInfo = ""
    @State private var successShow = false
    @State private var successInfo = ""

    @State private var showViewImporter = false
    @State private var showRestoreImporter = false
    @State private var viewingArchive: LCKeychainArchive?
    @State private var pendingRestore: LCKeychainArchive?
    @State private var restoreConfirmMessage = ""
    @State private var confirmRestore = false
    @State private var shareItem: LCKeychainShareItem?
    @State private var working = false

    private var groupId: Int { container.keychainGroupId }
    private var groupDisplay: String { LCKeychainStore.shared.displayGroupSuffix(for: groupId) }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("lc.keychain.accessGroup".loc)
                    Spacer()
                    Text(groupDisplay)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.gray)
                }
                HStack {
                    Text("lc.keychain.itemCount".loc)
                    Spacer()
                    if loading {
                        ProgressView()
                    } else {
                        Text("\(summaries.count)").foregroundStyle(.gray)
                    }
                }
                if let loadError {
                    Text(loadError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    Task { await exportBackup() }
                } label: {
                    Label("lc.keychain.export".loc, systemImage: "square.and.arrow.up")
                }
                .disabled(working || !groupAccessible || groupId < 0)

                Button {
                    showViewImporter = true
                } label: {
                    Label("lc.keychain.viewBackup".loc, systemImage: "doc.text.magnifyingglass")
                }

                Button {
                    showRestoreImporter = true
                } label: {
                    Label("lc.keychain.restore".loc, systemImage: "arrow.down.doc")
                }
                .disabled(working || !groupAccessible || groupId < 0)
            } header: {
                Text("lc.keychain.actions".loc)
            } footer: {
                Text("lc.keychain.exportWarning".loc)
            }

            Section {
                if summaries.isEmpty && !loading {
                    Text("lc.keychain.noItems".loc).foregroundStyle(.gray)
                } else {
                    ForEach(summaries) { item in
                        summaryRow(item)
                    }
                }
            } header: {
                Text("lc.keychain.itemsSection".loc)
            }
        }
        .navigationTitle("lc.keychain.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { Task { await reload() } }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow) {
        } message: {
            Text(successInfo)
        }
        .alert("lc.keychain.restoreTitle".loc, isPresented: $confirmRestore) {
            Button(role: .destructive) {
                Task { await performRestore() }
            } label: {
                Text("lc.keychain.restoreAction".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                pendingRestore = nil
            }
        } message: {
            Text(restoreConfirmMessage)
        }
        .betterFileImporter(isPresented: $showViewImporter, types: [.item], multiple: false, callback: { urls in
            guard let url = urls.first else { return }
            Task { await openBackup(url: url) }
        }, onDismiss: {})
        .betterFileImporter(isPresented: $showRestoreImporter, types: [.item], multiple: false, callback: { urls in
            guard let url = urls.first else { return }
            Task { await prepareRestore(url: url) }
        }, onDismiss: {})
        .sheet(item: $viewingArchive) { archive in
            NavigationView {
                LCKeychainBackupViewer(archive: archive)
            }
        }
        .sheet(item: $shareItem) { item in
            ActivityViewController(activityItems: [item.url])
        }
    }

    private func summaryRow(_ item: LCKeychainItemSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(item.service?.isEmpty == false ? item.service! : "-")
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(item.secClass)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(item.fields) { field in
                LCKeychainFieldRow(field: field)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Actions

    private func isContainerRunning() -> Bool {
        MultitaskManager.isUsing(container: container.folderName) ||
            LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
    }

    private func reload() async {
        container.reloadInfoPlist()
        loading = true
        defer { loading = false }
        loadError = nil

        let gid = groupId
        guard let agrp = LCKeychainStore.shared.accessGroup(for: gid) else {
            summaries = []
            groupAccessible = false
            if gid < 0 || gid >= SharedModel.keychainAccessGroupCount {
                loadError = "lc.keychain.invalidGroup".loc
            } else {
                loadError = LCKeychainError.teamIdentifierUnavailable.localizedDescription
            }
            return
        }

        let result: (accessible: Bool, items: [LCKeychainItemSummary], err: String?) = await Task.detached(priority: .userInitiated) {
            let accessible = LCKeychainStore.shared.isAccessGroupAvailable(agrp)
            guard accessible else {
                return (false, [], "lc.keychain.unavailable".loc)
            }
            do {
                let list = try LCKeychainStore.shared.summaries(groupId: gid)
                return (true, list, nil)
            } catch {
                return (true, [], error.localizedDescription)
            }
        }.value

        groupAccessible = result.accessible
        summaries = result.items
        loadError = result.err
    }

    private func exportBackup() async {
        working = true
        defer { working = false }
        let gid = groupId
        let folderName = container.folderName
        let containerName = container.name
        let appId = appIdentifier
        let descriptors = LCMaterialService.shared.collectAllKnownDescriptors()
        let isExclusive = LCKeychainStore.shared.isGroupExclusive(
            gid,
            forContainer: folderName,
            knownDescriptors: descriptors
        )

        do {
            let url = try await Task.detached(priority: .userInitiated) { () throws -> URL in
                let archive = try LCKeychainStore.shared.export(
                    groupId: gid,
                    containerName: folderName,
                    appIdentifier: appId,
                    exclusive: isExclusive
                )
                guard !archive.items.isEmpty else {
                    throw LCKeychainError.nothingExportable("empty")
                }
                let data = try LCKeychainStore.encode(archive)
                let base = containerName
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: ":", with: "_")
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(base)-keychain.lckc")
                try data.write(to: url, options: .atomic)
                return url
            }.value
            shareItem = LCKeychainShareItem(url: url)
        } catch let err as LCKeychainError {
            if case .nothingExportable(let detail) = err {
                errorInfo = detail == "empty" ? "lc.keychain.exportEmpty".loc : "lc.keychain.exportEmptyDetail".localizeWithFormat(detail)
            } else {
                errorInfo = err.errorDescription ?? err.localizedDescription
            }
            errorShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    private func openBackup(url: URL) async {
        do {
            let archive = try await Task.detached(priority: .userInitiated) { () throws -> LCKeychainArchive in
                let data = try Data(contentsOf: url)
                return try LCKeychainStore.decode(data)
            }.value
            viewingArchive = archive
        } catch let err as LCKeychainError {
            errorInfo = err.errorDescription ?? err.localizedDescription
            errorShow = true
        } catch {
            errorInfo = "lc.keychain.invalidBackup".localizeWithFormat(error.localizedDescription)
            errorShow = true
        }
    }

    private func prepareRestore(url: URL) async {
        guard !isContainerRunning() else {
            errorInfo = "lc.keychain.containerRunning".loc
            errorShow = true
            return
        }
        let gid = groupId
        let expectedAppId = appIdentifier
        do {
            let (archive, preflight) = try await Task.detached(priority: .userInitiated) { () throws -> (LCKeychainArchive, LCKeychainPreflight) in
                let data = try Data(contentsOf: url)
                let archive = try LCKeychainStore.decode(data)
                let preflight = LCKeychainStore.shared.preflight(
                    archive: archive,
                    targetGroupId: gid,
                    expectedAppIdentifier: expectedAppId
                )
                return (archive, preflight)
            }.value

            guard preflight.archiveVersionSupported else {
                errorInfo = LCKeychainError.archiveVersionUnsupported(archive.version).localizedDescription
                errorShow = true
                return
            }
            guard preflight.targetGroupAccessible else {
                errorInfo = "lc.keychain.unavailable".loc
                errorShow = true
                return
            }
            guard preflight.appIdentifierMatches else {
                errorInfo = LCKeychainError.appIdentifierMismatch(
                    archived: archive.appIdentifier ?? "unknown",
                    expected: expectedAppId ?? "unknown"
                ).localizedDescription
                errorShow = true
                return
            }
            pendingRestore = archive
            restoreConfirmMessage = "lc.keychain.restoreDesc".localizeWithFormat(archive.items.count, groupDisplay)
            confirmRestore = true
        } catch let err as LCKeychainError {
            errorInfo = err.errorDescription ?? err.localizedDescription
            errorShow = true
        } catch {
            errorInfo = "lc.keychain.invalidBackup".localizeWithFormat(error.localizedDescription)
            errorShow = true
        }
    }

    private func performRestore() async {
        guard let archive = pendingRestore else { return }
        guard !isContainerRunning() else {
            pendingRestore = nil
            errorInfo = "lc.keychain.containerRunning".loc
            errorShow = true
            return
        }
        working = true
        defer {
            working = false
            pendingRestore = nil
        }
        let gid = groupId
        let folderName = container.folderName
        let expectedAppId = appIdentifier
        let descriptors = LCMaterialService.shared.collectAllKnownDescriptors()
        let isExclusive = LCKeychainStore.shared.isGroupExclusive(
            gid,
            forContainer: folderName,
            knownDescriptors: descriptors
        )

        do {
            let report = try await Task.detached(priority: .userInitiated) { () throws -> LCKeychainImportReport in
                let preflight = LCKeychainStore.shared.preflight(
                    archive: archive,
                    targetGroupId: gid,
                    expectedAppIdentifier: expectedAppId
                )
                guard preflight.archiveVersionSupported else {
                    throw LCKeychainError.archiveVersionUnsupported(archive.version)
                }
                guard preflight.targetGroupAccessible else {
                    throw LCKeychainError.accessGroupDenied(LCKeychainStore.displayGroupSuffix(for: gid))
                }
                guard preflight.appIdentifierMatches else {
                    throw LCKeychainError.appIdentifierMismatch(
                        archived: archive.appIdentifier ?? "unknown",
                        expected: expectedAppId ?? "unknown"
                    )
                }

                let previousSnapshot = try LCKeychainStore.shared.exportOptional(
                    groupId: gid,
                    containerName: folderName,
                    appIdentifier: expectedAppId,
                    exclusive: isExclusive
                )
                let report = try LCKeychainStore.shared.importArchive(
                    archive,
                    targetGroupId: gid,
                    containerName: folderName
                )
                if report.failureCount > 0 {
                    _ = try? LCKeychainStore.shared.deleteForContainer(
                        groupId: gid,
                        containerName: folderName,
                        isExclusive: isExclusive
                    )
                    if let previousSnapshot {
                        _ = try? LCKeychainStore.shared.importArchive(
                            previousSnapshot,
                            targetGroupId: gid,
                            containerName: folderName
                        )
                    }
                    throw LCKeychainError.importPartialFailure(report.failureCount)
                }
                return report
            }.value

            successInfo = "lc.keychain.restoreDone".localizeWithFormat(report.added, report.updated, report.skipped, report.failureCount)
            successShow = true
            await reload()
        } catch {
            errorInfo = (error as? LCKeychainError)?.errorDescription ?? error.localizedDescription
            errorShow = true
        }
    }
}
