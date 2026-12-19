//
//  LCWOSGiftRedeemOverlayView.swift
//  LiveContainerSwiftUI
//
//  Sheet view presented over the host LiveContainer window from the Multitask Dock
//  to display auto-detected WOS role info and live client-side gift code redemption progress.
//

import SwiftUI
import UIKit

@available(iOS 16.0, *)
struct LCWOSGiftRedeemOverlayView: View {
    @ObservedObject var controller = LCWOSGiftRedeemController.shared
    let onClose: () -> Void

    @FocusState private var focusedField: Field?

    private enum Field {
        case fid
        case kid
    }

    var body: some View {
        VStack(spacing: 12) {
            headerBar

            Divider()

            roleInfoSection

            if let errorBanner = controller.errorBanner, !errorBanner.isEmpty {
                bannerView(text: errorBanner, tint: .red, icon: "exclamationmark.triangle.fill")
            } else if let statusBanner = controller.statusBanner, !statusBanner.isEmpty {
                bannerView(text: statusBanner, tint: .blue, icon: "info.circle.fill")
            }

            if controller.isBusy || !controller.items.isEmpty {
                progressAndSummarySection
            }

            actionButtonRow

            if !controller.items.isEmpty {
                Divider()
                resultsList
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image("GiftCodeIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("lc.wos.gift.title".loc)
                    .font(.headline)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if !controller.targetContainerName.isEmpty {
                        Text(verbatim: controller.targetContainerName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let lv = controller.furnaceLv, lv > 0 {
                        Text(verbatim: "lc.accounts.furnaceBadge %lld".localizeWithFormat(Int64(lv)))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.16))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                    }
                }
            }

            Spacer()

            Button {
                focusedField = nil
                onClose()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("lc.common.close".loc))
        }
    }

    private var roleInfoSection: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("lc.wos.gift.fidLabel".loc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("lc.wos.gift.fidPlaceholder".loc, text: $controller.fidInput)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.subheadline, design: .monospaced))
                    .disabled(controller.isBusy)
                    .focused($focusedField, equals: .fid)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("lc.wos.gift.kidLabel".loc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("lc.wos.gift.kidPlaceholder".loc, text: $controller.kidInput)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.subheadline, design: .monospaced))
                    .frame(width: 84)
                    .disabled(controller.isBusy)
                    .focused($focusedField, equals: .kid)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(" ")
                    .font(.caption2)
                Button {
                    focusedField = nil
                    controller.refreshRoleInfo()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 34, height: 32)
                }
                .buttonStyle(.bordered)
                .disabled(controller.isBusy)
                .accessibilityLabel(Text("lc.wos.gift.refreshRole".loc))
            }
        }
    }

    private func bannerView(text: String, tint: Color, icon: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .padding(.top, 2)
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(tint.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var progressAndSummarySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if controller.totalCount > 0 {
                ProgressView(
                    value: Double(controller.completedCount),
                    total: Double(controller.totalCount)
                )
                .tint(.accentColor)

                HStack(spacing: 6) {
                    Text(verbatim: "\(controller.completedCount)/\(controller.totalCount)")
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    summaryChip(
                        title: "lc.wos.gift.stat.succeeded %lld".localizeWithFormat(Int64(controller.succeededCount)),
                        tint: .green
                    )
                    summaryChip(
                        title: "lc.wos.gift.stat.claimed %lld".localizeWithFormat(Int64(controller.claimedCount)),
                        tint: .blue
                    )
                    if controller.ineligibleCount > 0 {
                        summaryChip(
                            title: "lc.wos.gift.stat.ineligible %lld".localizeWithFormat(Int64(controller.ineligibleCount)),
                            tint: .orange
                        )
                    }
                    if controller.unavailableCount > 0 {
                        summaryChip(
                            title: "lc.wos.gift.stat.unavailable %lld".localizeWithFormat(Int64(controller.unavailableCount)),
                            tint: .secondary
                        )
                    }
                }
            } else if controller.isFetchingCodes {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.85)
                    Text("lc.wos.gift.fetchingCodes".loc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var actionButtonRow: some View {
        HStack(spacing: 8) {
            if controller.isBusy {
                Button(role: .destructive) {
                    focusedField = nil
                    controller.cancelRedeem()
                } label: {
                    Label("lc.wos.gift.stop".loc, systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    focusedField = nil
                    controller.startRedeemAll()
                } label: {
                    Label(
                        controller.items.isEmpty ? "lc.wos.gift.redeemAll".loc : "lc.wos.gift.redeemAgain".loc,
                        systemImage: "gift.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.isRoleInputValid)
            }
        }
    }

    private var resultsList: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(controller.items) { item in
                    resultRow(item: item)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxHeight: .infinity)
    }

    private func resultRow(item: LCWOSGiftRedeemItem) -> some View {
        let style = outcomeStyle(for: item.outcome)
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.code)
                    .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                if let rewards = item.rewards, !rewards.isEmpty {
                    Text(verbatim: rewards)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(verbatim: item.detail)
                    .font(.caption2)
                    .foregroundStyle(style.tint)
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            if item.outcome == .running {
                ProgressView()
                    .scaleEffect(0.75)
            } else {
                Text(verbatim: style.badge)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(style.tint.opacity(0.14))
                    .foregroundStyle(style.tint)
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func summaryChip(title: String, tint: Color) -> some View {
        Text(verbatim: title)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }

    private func outcomeStyle(for outcome: LCWOSGiftRedeemOutcome) -> (badge: String, tint: Color) {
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
