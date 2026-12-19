//
//  LCKeychainBackupViewer.swift
//  LiveContainerSwiftUI
//
//  Read-only viewer for a .lckc keychain backup file.
//

import SwiftUI
import Security

struct LCKeychainBackupViewer: View {
    let archive: LCKeychainArchive
    @Environment(\.dismiss) private var dismiss

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("lc.keychain.exportedAt".loc)
                    Spacer()
                    Text(Self.dateFormatter.string(from: archive.exportedAt))
                        .foregroundStyle(.gray)
                }
                HStack {
                    Text("lc.keychain.sourceGroup".loc)
                    Spacer()
                    Text(archive.sourceGroupDisplay)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.gray)
                }
                HStack {
                    Text("lc.keychain.teamId".loc)
                    Spacer()
                    Text(archive.teamIdentifier)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.gray)
                }
                if let app = archive.appIdentifier, !app.isEmpty {
                    HStack {
                        Text("lc.keychain.appId".loc)
                        Spacer()
                        Text(app).foregroundStyle(.gray)
                    }
                }
                HStack {
                    Text("lc.keychain.containerName".loc)
                    Spacer()
                    Text(archive.containerName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.gray)
                }
                HStack {
                    Text("lc.keychain.itemCount".loc)
                    Spacer()
                    Text("\(archive.items.count)").foregroundStyle(.gray)
                }
            } header: {
                Text("lc.keychain.backupMeta".loc)
            }

            if (archive.nonMigratableCount ?? 0) > 0 || archive.hasNonMigratableItems == true {
                Section {
                    Text("lc.keychain.unmigratable".loc)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if let stripped = archive.strippedAccessControlCount, stripped > 0 {
                Section {
                    Text("lc.keychain.aclStripped".localizeWithFormat(stripped))
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            Section {
                if archive.items.isEmpty {
                    Text("lc.keychain.noItems".loc).foregroundStyle(.gray)
                } else {
                    ForEach(Array(archive.items.enumerated()), id: \.offset) { _, item in
                        itemRow(item)
                    }
                }
            } header: {
                Text("lc.keychain.backupItems".loc)
            }
        }
        .navigationTitle("lc.keychain.viewBackup".loc)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("lc.common.ok".loc) {
                    dismiss()
                }
            }
        }
    }

    private func itemRow(_ item: LCKeychainItem) -> some View {
        var attrs = LCKeychainStore.decodeAttributes(of: item)
        if let data = item.data {
            attrs[LCKeychainStore.valueDataKey] = data
        }
        let fields = LCKeychainStore.displayFields(from: attrs)
        let service = attrs[kSecAttrService as String] as? String

        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(service?.isEmpty == false ? service! : "-")
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(item.secClass)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(fields) { field in
                LCKeychainFieldRow(field: field)
            }
            if let aclData = item.accessControlData {
                LCKeychainFieldRow(field: LCKeychainField(name: "accc", value: "(preserved, \(aclData.count) bytes)"))
            } else if item.strippedAccessControl == true {
                LCKeychainFieldRow(field: LCKeychainField(name: "accc", value: "(stripped on export, restored as pdmn)"))
            }
        }
        .padding(.vertical, 2)
    }
}

/// One `key  value` row in the debug-style keychain views.
/// Shows raw Security attribute names (svce / acct / pdmn / alis / v_Data ...).
struct LCKeychainFieldRow: View {
    let field: LCKeychainField

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(field.name)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            Text(field.value)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
