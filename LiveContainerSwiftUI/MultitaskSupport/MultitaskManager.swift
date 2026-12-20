//
//  MultitaskManager.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

import Foundation

enum MultitaskMode : Int {
    case virtualWindow = 0
    case nativeWindow = 1
}

extension Notification.Name {
    static let lcMultitaskContainerDidStart = Notification.Name("LCMultitaskContainerDidStartNotification")
    static let lcMultitaskContainerDidExit = Notification.Name("LCMultitaskContainerDidExitNotification")
}

private final class WeakAppSceneBox {
    weak var controller: AnyObject?
    let bundleId: String
    let pid: Int32

    init(controller: AnyObject, bundleId: String, pid: Int32) {
        self.controller = controller
        self.bundleId = bundleId
        self.pid = pid
    }
}

@objc class MultitaskManager : NSObject {
    static private let lock = NSLock()
    static private var usingMultitaskContainers : [String] = []
    static private var activeSceneControllers : [String: WeakAppSceneBox] = [:]
    static private var lastLaunchErrors : [String: String] = [:]

    @objc class func recordLaunchError(container: String, message: String) {
        lock.lock()
        lastLaunchErrors[container] = message
        lock.unlock()
    }

    @objc class func clearLaunchError(container: String) {
        lock.lock()
        lastLaunchErrors.removeValue(forKey: container)
        lock.unlock()
    }

    static func consumeLaunchError(for container: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return lastLaunchErrors.removeValue(forKey: container)
    }

    @objc class func registerMultitaskContainer(container: String) {
        lock.lock()
        if !usingMultitaskContainers.contains(container) {
            usingMultitaskContainers.append(container)
        }
        lock.unlock()
    }

    @available(iOS 16.0, *)
    @objc class func registerMultitaskController(container: String, controller: AppSceneViewController) {
        let bundleId = controller.bundleId ?? ""
        let pid = controller.pid
        lock.lock()
        if !usingMultitaskContainers.contains(container) {
            usingMultitaskContainers.append(container)
        }
        activeSceneControllers[container] = WeakAppSceneBox(controller: controller, bundleId: bundleId, pid: pid)
        lock.unlock()

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .lcMultitaskContainerDidStart,
                object: nil,
                userInfo: [
                    "containerUUID": container,
                    "bundleId": bundleId,
                    "pid": Int(pid),
                ]
            )
        }
    }

    @objc class func unregisterMultitaskContainer(container: String) {
        lock.lock()
        let wasRegistered = usingMultitaskContainers.contains(container)
        usingMultitaskContainers.removeAll(where: { $0 == container })
        let removedBox = activeSceneControllers.removeValue(forKey: container)
        lock.unlock()

        guard wasRegistered || removedBox != nil else { return }
        let userInfo: [String: Any] = [
            "containerUUID": container,
            "bundleId": removedBox?.bundleId ?? "",
            "pid": Int(removedBox?.pid ?? 0),
        ]
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .lcMultitaskContainerDidExit, object: nil, userInfo: userInfo)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .lcMultitaskContainerDidExit, object: nil, userInfo: userInfo)
            }
        }
    }

    @objc class func isUsing(container: String) -> Bool {
        lock.lock()
        let activeLocal = usingMultitaskContainers.contains(container)
        lock.unlock()
        return activeLocal || LCWorkerRuntime.shared.isUsing(container: container)
    }

    @objc class func isMultitasking() -> Bool {
        lock.lock()
        let hasLocal = !usingMultitaskContainers.isEmpty
        lock.unlock()
        return hasLocal || LCWorkerRuntime.shared.hasActiveWorkerSessions
    }

    static func runningPID(for container: String) -> Int32 {
        lock.lock()
        if let box = activeSceneControllers[container] {
            lock.unlock()
            if #available(iOS 16.0, *), let vc = box.controller as? AppSceneViewController, vc.isAppRunning {
                return vc.pid
            }
            return box.pid
        }
        lock.unlock()
        return LCWorkerRuntime.shared.runningPID(for: container)
    }

    @MainActor
    static func terminateContainer(_ container: String, graceSeconds: TimeInterval = 0.5) async -> Bool {
        if LCWorkerRuntime.shared.isUsing(container: container) {
            return await LCWorkerRuntime.shared.terminate(containerUUID: container, graceSeconds: graceSeconds)
        }
        guard #available(iOS 16.0, *) else {
            return await LCWorkerRuntime.shared.terminate(containerUUID: container, graceSeconds: graceSeconds)
        }
        let controller: AppSceneViewController? = {
            lock.lock()
            defer { lock.unlock() }
            return activeSceneControllers[container]?.controller as? AppSceneViewController
        }()

        guard let controller else {
            let pid = runningPID(for: container)
            if pid > 0 && getpgid(pid) > 0 {
                return false
            }
            closeOrphanedDecoratedWindows(for: container)
            unregisterMultitaskContainer(container: container)
            return !isUsing(container: container)
        }

        if let decorated = controller.parent as? DecoratedAppSceneViewController {
            decorated.closeWindow(withGraceInterval: graceSeconds)
        } else {
            controller.terminate(withGraceInterval: graceSeconds)
        }
        let deadline = Date().addingTimeInterval(max(2.5, graceSeconds + 1.5))
        while Date() < deadline {
            if !controller.isAppRunning && !isUsing(container: container) {
                return true
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        if controller.isAppRunning {
            controller.forceTerminateImmediately()
            let killDeadline = Date().addingTimeInterval(1.2)
            while Date() < killDeadline {
                if !controller.isAppRunning {
                    break
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        // Never wipe running registration or report stopped if the child process is still alive in the kernel.
        if controller.isAppRunning {
            return false
        }
        controller.appTerminationCleanUp()
        if let decorated = controller.parent as? DecoratedAppSceneViewController {
            decorated.closeWindow(withGraceInterval: 0.1)
        }
        return !controller.isAppRunning && !isUsing(container: container)
    }

    @available(iOS 16.0, *)
    @MainActor
    private static func closeOrphanedDecoratedWindows(for container: String) {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? windowScene.windows.first?.rootViewController else {
            return
        }
        for child in rootVC.children {
            if let decorated = child as? DecoratedAppSceneViewController,
               decorated.appSceneVC?.dataUUID == container {
                decorated.closeWindow()
            }
        }
    }
}
