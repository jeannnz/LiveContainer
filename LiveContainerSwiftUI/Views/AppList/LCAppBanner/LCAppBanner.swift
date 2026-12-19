//
//  LCAppBanner.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UIKit

protocol LCAppBannerDelegate {
    func removeApp(app: LCAppModel)
    func installMdm(data: Data)
    func openNavigationView(view: AnyView)
    func promptForGeneratedIconStyle() async -> GeneratedIconStyle?
}

struct LCAppBanner: UIViewControllerRepresentable {
    var delegate: LCAppBannerDelegate

    @ObservedObject var model: LCAppModel
    @ObservedObject private var controlStore = LCControlBindingStore.shared
    var runButtonTitleOverride: String?
    var isRunButtonHidden: Bool
    var isRunButtonBusy: Bool
    var customRunAction: (() -> Void)?

    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) private var dynamicColors = true
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false
    private let sharedModel = DataManager.shared.model

    init(
        appModel: LCAppModel,
        delegate: LCAppBannerDelegate,
        runButtonTitleOverride: String? = nil,
        isRunButtonHidden: Bool = false,
        isRunButtonBusy: Bool = false,
        customRunAction: (() -> Void)? = nil
    ) {
        _model = ObservedObject(wrappedValue: appModel)
        self.delegate = delegate
        self.runButtonTitleOverride = runButtonTitleOverride
        self.isRunButtonHidden = isRunButtonHidden
        self.isRunButtonBusy = isRunButtonBusy
        self.customRunAction = customRunAction
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let viewController = LCAppBannerViewController(
            delegate: delegate,
            config: LCAppBannerConfiguration(
                model: model,
                dynamicColors: dynamicColors,
                darkModeIcon: darkModeIcon,
                runButtonTitleOverride: runButtonTitleOverride,
                isRunButtonHidden: isRunButtonHidden,
                isRunButtonBusy: isRunButtonBusy,
                customRunAction: customRunAction
            )
        )
        return viewController
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        guard let viewController = uiViewController as? LCAppBannerViewController else {
            return
        }
        viewController.update(
            model: model,
            dynamicColors: dynamicColors,
            darkModeIcon: darkModeIcon,
            runButtonTitleOverride: runButtonTitleOverride,
            isRunButtonHidden: isRunButtonHidden,
            isRunButtonBusy: isRunButtonBusy,
            customRunAction: customRunAction
        )
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIViewController, context: Context) -> CGSize? {
        guard let width = proposal.width else {
            return nil
        }
        return CGSize(width: width, height: LCAppBannerRootView.bannerHeight)
    }
}
