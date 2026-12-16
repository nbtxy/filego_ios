import StolnkCore
import UIKit
import UserNotifications

/// UIKit 根协调器。注册态切换、主导航栈和全局弹窗统一放在这里管理。
///
/// 这里换的不再是登录态而是**注册态**：没有账号，设备有没有在服务端注册过才是
/// 唯一的分叉。切换不由触发方自己跳转——`StolnkController` 广播
/// `.stolnkRegistrationDidChange`，这里换根界面。好处和改造前一样：任意深处收到
/// 一个 `unknown_device`（服务端不再认识这台设备）都能把用户送回首次运行，
/// 不用每个调用点都写一遍。
@MainActor
final class RootViewController: UIViewController {
    private let environment: AppEnvironment
    private var current: UIViewController?
    private var pendingIncomingURL: URL?
    private var pendingOpenReceived = false
    private var pendingTextRecordID: UUID?
    private weak var activeReceivedAlert: UIAlertController?
    private weak var activeTextAlert: UIAlertController?

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    #if DEBUG
    /// 宣传截图用：Duo 内屏在展开姿态下把状态栏画在右侧，截图里很扎眼。
    /// 只在显式参数下隐藏，正常启动不受影响。
    override var prefersStatusBarHidden: Bool {
        ProcessInfo.processInfo.arguments.contains("-screenshot-hide-status-bar")
    }
    #endif

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = AppColor.background
        observeRegistrationChanges()
        observeLandedFiles()
        observeReceivedText()
        showCurrentRegistrationState(animated: false)
        processPendingOpenReceivedIfPossible(animated: false)
        processPendingTextIfPossible(animated: false)
    }

    private func observeRegistrationChanges() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(registrationDidChange),
            name: .stolnkRegistrationDidChange,
            object: nil
        )
    }

    private func observeLandedFiles() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLandedFiles(_:)),
            name: .stolnkDidLandFiles,
            object: nil
        )
    }

    private func observeReceivedText() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleReceivedText(_:)),
            name: .stolnkDidReceiveText,
            object: nil
        )
    }

    @objc private func registrationDidChange() {
        showCurrentRegistrationState(animated: true)
        processPendingIncomingFileIfPossible()
        processPendingOpenReceivedIfPossible()
        processPendingTextIfPossible()
    }

    @objc private func handleLandedFiles(_ notification: Notification) {
        guard let files = notification.userInfo?["files"] as? [LandedFile], !files.isEmpty else { return }
        guard environment.stolnk.isRegistered else { return }
        if UIApplication.shared.applicationState != .active {
            postLocalReceivedNotification(for: files)
            return
        }
        if let drawer = current as? DrawerContainerViewController, drawer.isViewingReceivedFolder {
            return
        }
        presentReceivedDialog(for: files)
    }

    private func postLocalReceivedNotification(for files: [LandedFile]) {
        let content = UNMutableNotificationContent()
        if files.count == 1, let first = files.first {
            if let sender = first.senderLabel() {
                content.title = R.Strings.receiveFileTitleFrom.formatted(sender)
            } else {
                content.title = R.Strings.receiveFileTitle.localizedString()
            }
            content.body = first.name
        } else {
            if let sender = files.first?.senderLabel() {
                content.title = R.Strings.receiveFilesTitleFrom.formatted(files.count, sender)
            } else {
                content.title = R.Strings.receiveFilesTitle.formatted(files.count)
            }
            let firstName = files.first?.name ?? ""
            content.body = R.Strings.receiveFilesBody.formatted(firstName, files.count)
        }
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "stolnk.landed.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    @objc private func handleReceivedText(_ notification: Notification) {
        // 后台/锁屏收到时 `StolnkController` 已经发了本地通知，这里不再弹应用内提示。
        guard UIApplication.shared.applicationState == .active,
              environment.stolnk.isRegistered,
              let raw = notification.userInfo?["recordID"] as? String,
              let id = UUID(uuidString: raw),
              let record = environment.stolnk.textRecord(id: id) else { return }
        presentTextDialog(for: record)
    }

    private func presentTextDialog(for record: TextRecord) {
        let title: String
        if let sender = record.senderLabel() {
            title = R.Strings.receiveTextTitleFrom.formatted(sender)
        } else {
            title = R.Strings.textReceivedNotificationTitle.localizedString()
        }
        let preview = Self.textPreview(record.text)

        let alert = UIAlertController(title: title, message: preview, preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: R.Strings.textLater.localizedString(), style: .cancel))
        alert.addAction(UIAlertAction(
            title: R.Strings.textView.localizedString(), style: .default
        ) { [weak self] _ in
            self?.openTextRecord(id: record.id, animated: true)
        })

        let presentNow = { [weak self] in
            guard let self else { return }
            let presenter = self.topmostPresenter()
            self.activeTextAlert = alert
            presenter.present(alert, animated: true)
        }

        if let existing = activeTextAlert, existing.presentingViewController != nil {
            existing.dismiss(animated: false, completion: presentNow)
        } else {
            presentNow()
        }
    }

    private static func textPreview(_ text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        let source = trimmed.isEmpty ? text : trimmed
        return source.count > 160 ? String(source.prefix(160)) + "…" : source
    }

    /// 从本地通知或应用内提示打开一条文本。记录可能还没被控制器载入（冷启动），
    /// 所以先挂起，等注册态与抽屉壳就绪再推。
    func openTextRecord(id: UUID, animated: Bool = true) {
        pendingTextRecordID = id
        processPendingTextIfPossible(animated: animated)
    }

    private func processPendingTextIfPossible(animated: Bool = true) {
        guard let id = pendingTextRecordID,
              environment.stolnk.isRegistered,
              let drawer = current as? DrawerContainerViewController else { return }
        pendingTextRecordID = nil
        guard let record = environment.stolnk.textRecord(id: id) else { return }
        drawer.openTextRecord(record, animated: animated)
    }

    func openReceivedFolder(animated: Bool = true) {
        pendingOpenReceived = true
        processPendingOpenReceivedIfPossible(animated: animated)
    }

    private func processPendingOpenReceivedIfPossible(animated: Bool = true) {
        guard pendingOpenReceived,
              environment.stolnk.isRegistered,
              let drawer = current as? DrawerContainerViewController else { return }
        pendingOpenReceived = false
        drawer.openReceivedFolder(animated: animated)
    }

    private func presentReceivedDialog(for files: [LandedFile]) {
        let title: String
        let message: String
        if files.count == 1, let first = files.first {
            if let sender = first.senderLabel() {
                title = R.Strings.receiveFileTitleFrom.formatted(sender)
            } else {
                title = R.Strings.receiveFileTitle.localizedString()
            }
            message = first.name
        } else {
            if let sender = files.first?.senderLabel() {
                title = R.Strings.receiveFilesTitleFrom.formatted(files.count, sender)
            } else {
                title = R.Strings.receiveFilesTitle.formatted(files.count)
            }
            let firstName = files.first?.name ?? ""
            message = R.Strings.receiveFilesBody.formatted(firstName, files.count)
        }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: R.Strings.textLater.localizedString(), style: .cancel))
        alert.addAction(UIAlertAction(title: R.Strings.receiveOpenInbox.localizedString(), style: .default) { [weak self] _ in
            self?.openReceivedFolder(animated: true)
        })

        let presentNow = { [weak self] in
            guard let self else { return }
            let presenter = self.topmostPresenter()
            self.activeReceivedAlert = alert
            presenter.present(alert, animated: true)
        }

        if let existing = activeReceivedAlert, existing.presentingViewController != nil {
            existing.dismiss(animated: false, completion: presentNow)
        } else {
            presentNow()
        }
    }

    private func topmostPresenter() -> UIViewController {
        var top: UIViewController = self
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private func showCurrentRegistrationState(animated: Bool) {
        let registered = environment.stolnk.isRegistered
        // 已经是目标形态就不要重建，避免通知重复触发时闪一下
        switch current {
        case is DrawerContainerViewController where registered: return
        case is InboxOnboardingViewController where !registered: return
        default: break
        }

        let next: UIViewController = registered
            ? DrawerContainerViewController(environment: environment)
            : InboxOnboardingViewController(environment: environment)
        transition(to: next, animated: animated)
    }

    /// 系统「打开方式」入口：还没注册时暂存，注册完成后自动导入根目录。
    func handleIncomingFile(_ url: URL) {
        pendingIncomingURL = url
        processPendingIncomingFileIfPossible()
    }

    private func processPendingIncomingFileIfPossible() {
        guard environment.stolnk.isRegistered,
              let url = pendingIncomingURL,
              let drawer = current as? DrawerContainerViewController else { return }
        if drawer.importExternalFile(at: url) {
            pendingIncomingURL = nil
        } else {
            // 另一个系统面板仍在关闭时保留 URL，稍后再试，不能静默丢掉“打开方式”请求。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.processPendingIncomingFileIfPossible()
            }
        }
    }

    private func transition(to next: UIViewController, animated: Bool) {
        let previous = current
        current = next

        addChild(next)
        next.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(next.view)
        NSLayoutConstraint.activate([
            next.view.topAnchor.constraint(equalTo: view.topAnchor),
            next.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            next.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            next.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        next.didMove(toParent: self)

        if next is DrawerContainerViewController {
            DispatchQueue.main.async { [weak self] in
                self?.processPendingIncomingFileIfPossible()
                self?.processPendingOpenReceivedIfPossible(animated: false)
                self?.processPendingTextIfPossible(animated: false)
            }
        }

        guard let previous else { return }

        let finish = {
            previous.willMove(toParent: nil)
            previous.view.removeFromSuperview()
            previous.removeFromParent()
        }

        guard animated else {
            finish()
            return
        }

        next.view.alpha = 0
        UIView.animate(withDuration: 0.25) {
            next.view.alpha = 1
            previous.view.alpha = 0
        } completion: { _ in
            finish()
        }
    }
}
