//
//  SceneDelegate.swift
//  filego
//
//  Created by 赖恩光 on 2026/7/29.
//

import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard
            let windowScene = scene as? UIWindowScene,
            let environment = (UIApplication.shared.delegate as? AppDelegate)?.environment
        else { return }

        let window = UIWindow(windowScene: windowScene)
        window.tintColor = AppColor.accent
        // 设计语言是固定的纸色底，不跟随系统深色——与网页版一致，见 DesignSystem。
        // Info.plist 的 UIUserInterfaceStyle 已经锁了一道，这里是第二道：
        // 它同时覆盖本 App 弹出的系统控件（alert、菜单、分享面板）。
        window.overrideUserInterfaceStyle = .light
        let rootViewController = RootViewController(environment: environment)
        window.rootViewController = rootViewController
        window.makeKeyAndVisible()
        self.window = window

        #if DEBUG
        // 宣传截图用：Duo 的外屏默认按横屏起，截图需要竖屏。
        // 只在显式参数下请求旋转，正常启动不受影响。
        if ProcessInfo.processInfo.arguments.contains("-screenshot-portrait") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                window.windowScene?.requestGeometryUpdate(
                    .iOS(interfaceOrientations: .portrait)
                ) { error in
                    AppLogger.warning("截图竖屏请求失败：\(error.localizedDescription)")
                }
            }
        }
        #endif

        if let url = connectionOptions.urlContexts.first?.url {
            DispatchQueue.main.async {
                rootViewController.handleIncomingFile(url)
            }
        }

        let appDelegate = UIApplication.shared.delegate as? AppDelegate
        if let response = connectionOptions.notificationResponse,
           let textRecordID = TextNotificationPayload.recordID(
               from: response.notification.request.content.userInfo) {
            // 冷启动点在文本通知上：等根控制器把抽屉壳搭好再推查看页。
            DispatchQueue.main.async {
                rootViewController.openTextRecord(id: textRecordID, animated: false)
            }
        } else if let pendingTextRecordID = appDelegate?.pendingTextRecordID {
            appDelegate?.pendingTextRecordID = nil
            DispatchQueue.main.async {
                rootViewController.openTextRecord(id: pendingTextRecordID, animated: false)
            }
        } else if connectionOptions.notificationResponse != nil || appDelegate?.pendingOpenReceivedFromNotification == true {
            appDelegate?.pendingOpenReceivedFromNotification = false
            DispatchQueue.main.async {
                rootViewController.openReceivedFolder(animated: false)
            }
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        rootViewController?.handleIncomingFile(url)
    }

    private var rootViewController: RootViewController? {
        window?.rootViewController as? RootViewController
    }
}
