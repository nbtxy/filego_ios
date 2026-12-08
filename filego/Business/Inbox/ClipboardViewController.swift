import StolnkCore
import UIKit

/// 共享剪贴板页面：对应 `{name}.stolnk.com/clip`，通过 WebSocket 与网页端实时双向同步文本。
@MainActor
final class ClipboardViewController: UIViewController {
    private let environment: AppEnvironment

    private let addressCard = UIView()
    private let addressLabel = UILabel()
    private let statusDot = UIView()
    private let statusLabel = UILabel()
    private let accountHintLabel = UILabel()
    private let copyAddressButton = UIButton(type: .system)
    private let qrButton = UIButton(type: .system)
    private let shareAddressButton = UIButton(type: .system)

    private let editorCard = UIView()
    private let editorWell = UIView()
    private let textView = UITextView()
    private let placeholderLabel = UILabel()
    private let countLabel = UILabel()
    private let syncedHintLabel = UILabel()

    private let clearButton = PaperButton.secondary()

    private var debounceTask: Task<Void, Never>?
    private var isApplyingRemote = false
    private var isActive = false
    private var foregroundObserver: (any NSObjectProtocol)?
    private var stateObserver: (any NSObjectProtocol)?
    private var accountObserver: (any NSObjectProtocol)?
    private var clipObserver: (any NSObjectProtocol)?

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        if let stateObserver { NotificationCenter.default.removeObserver(stateObserver) }
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = R.Strings.clipTitle.localizedString()
        view.backgroundColor = AppColor.background
        navigationItem.largeTitleDisplayMode = .never
        buildLayout()
        updateAddress()
        updateStatus(connected: false, reconnecting: false)
        updateControls()
        observeLifecycle()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isActive = true
        updateAddress()
        applyClipState(syncSystemClipboard: false)
        environment.stolnk.reconnectClipIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            isActive = false
            debounceTask?.cancel()
            debounceTask = nil
        }
    }

    // MARK: - 布局

    private func buildLayout() {
        AppMaterial.raise(addressCard, radius: AppRadius.card)
        addressCard.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(addressCard)

        addressLabel.font = AppTypography.mono
        addressLabel.textColor = AppColor.textPrimary
        addressLabel.lineBreakMode = .byTruncatingMiddle
        addressLabel.translatesAutoresizingMaskIntoConstraints = false

        statusDot.layer.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = AppTypography.rowMeta
        statusLabel.textColor = AppColor.textSecondary
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        accountHintLabel.font = AppTypography.metaSmall
        accountHintLabel.textColor = AppColor.textSecondary
        accountHintLabel.numberOfLines = 0
        accountHintLabel.translatesAutoresizingMaskIntoConstraints = false

        configureIconButton(copyAddressButton, symbol: "doc.on.doc", label: R.Strings.driveImportCopyAddress.localizedString()) { [weak self] in
            self?.copyAddress()
        }
        configureIconButton(qrButton, symbol: "qrcode", label: R.Strings.inboxQr.localizedString()) { [weak self] in
            self?.showQRCode()
        }
        configureIconButton(shareAddressButton, symbol: "square.and.arrow.up", label: R.Strings.driveImportShareAddress.localizedString()) { [weak self] in
            self?.shareAddress()
        }

        let iconStack = UIStackView(arrangedSubviews: [copyAddressButton, qrButton, shareAddressButton])
        iconStack.axis = .horizontal
        iconStack.spacing = 4
        iconStack.translatesAutoresizingMaskIntoConstraints = false

        let statusRow = UIStackView(arrangedSubviews: [statusDot, statusLabel])
        statusRow.axis = .horizontal
        statusRow.alignment = .center
        statusRow.spacing = 6
        statusRow.translatesAutoresizingMaskIntoConstraints = false

        addressCard.addSubview(addressLabel)
        addressCard.addSubview(statusRow)
        addressCard.addSubview(accountHintLabel)
        addressCard.addSubview(iconStack)

        AppMaterial.raise(editorCard, radius: AppRadius.card)
        editorCard.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(editorCard)

        AppMaterial.inset(editorWell, radius: AppRadius.control)
        editorWell.translatesAutoresizingMaskIntoConstraints = false
        editorCard.addSubview(editorWell)

        textView.delegate = self
        textView.font = AppTypography.body
        textView.textColor = AppColor.textPrimary
        textView.tintColor = AppColor.accent
        textView.backgroundColor = .clear
        textView.isEditable = true
        textView.isSelectable = true
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.translatesAutoresizingMaskIntoConstraints = false

        let accessory = UIToolbar()
        accessory.sizeToFit()
        accessory.items = [
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            UIBarButtonItem(
                title: R.Strings.commonDone.localizedString(),
                style: .done,
                target: self,
                action: #selector(dismissKeyboard)
            )
        ]
        textView.inputAccessoryView = accessory

        placeholderLabel.text = R.Strings.clipPlaceholder.localizedString()
        placeholderLabel.font = AppTypography.body
        placeholderLabel.textColor = AppColor.textSecondary
        placeholderLabel.numberOfLines = 0
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false

        countLabel.font = AppTypography.metaSmall
        countLabel.textColor = AppColor.textSecondary
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        editorWell.addSubview(textView)
        editorWell.addSubview(placeholderLabel)
        editorCard.addSubview(countLabel)

        syncedHintLabel.text = R.Strings.clipSyncedToSystem.localizedString()
        syncedHintLabel.font = AppTypography.metaSmall
        syncedHintLabel.textColor = AppColor.FileTile.folderForeground
        syncedHintLabel.isHidden = true
        syncedHintLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(syncedHintLabel)

        var clearConfig = clearButton.configuration ?? .plain()
        clearConfig.title = R.Strings.clipClear.localizedString()
        clearConfig.image = UIImage(systemName: "trash")
        clearConfig.imagePadding = 6
        clearButton.configuration = clearConfig
        clearButton.addAction(UIAction { [weak self] _ in self?.clearText() }, for: .touchUpInside)
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(clearButton)

        let tapOutside = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tapOutside.cancelsTouchesInView = false
        addressCard.addGestureRecognizer(tapOutside)

        NSLayoutConstraint.activate([
            addressCard.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            addressCard.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            addressCard.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),

            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),

            addressLabel.topAnchor.constraint(equalTo: addressCard.topAnchor, constant: 14),
            addressLabel.leadingAnchor.constraint(equalTo: addressCard.leadingAnchor, constant: 16),
            addressLabel.trailingAnchor.constraint(lessThanOrEqualTo: iconStack.leadingAnchor, constant: -8),

            statusRow.topAnchor.constraint(equalTo: addressLabel.bottomAnchor, constant: 6),
            statusRow.leadingAnchor.constraint(equalTo: addressLabel.leadingAnchor),

            accountHintLabel.topAnchor.constraint(equalTo: statusRow.bottomAnchor, constant: 4),
            accountHintLabel.leadingAnchor.constraint(equalTo: addressLabel.leadingAnchor),
            accountHintLabel.trailingAnchor.constraint(equalTo: addressCard.trailingAnchor, constant: -16),
            accountHintLabel.bottomAnchor.constraint(equalTo: addressCard.bottomAnchor, constant: -12),

            iconStack.topAnchor.constraint(equalTo: addressCard.topAnchor, constant: 8),
            iconStack.trailingAnchor.constraint(equalTo: addressCard.trailingAnchor, constant: -10),

            editorCard.topAnchor.constraint(equalTo: addressCard.bottomAnchor, constant: 14),
            editorCard.leadingAnchor.constraint(equalTo: addressCard.leadingAnchor),
            editorCard.trailingAnchor.constraint(equalTo: addressCard.trailingAnchor),
            editorCard.bottomAnchor.constraint(equalTo: syncedHintLabel.topAnchor, constant: -8),

            editorWell.topAnchor.constraint(equalTo: editorCard.topAnchor, constant: 14),
            editorWell.leadingAnchor.constraint(equalTo: editorCard.leadingAnchor, constant: 14),
            editorWell.trailingAnchor.constraint(equalTo: editorCard.trailingAnchor, constant: -14),
            editorWell.bottomAnchor.constraint(equalTo: countLabel.topAnchor, constant: -10),

            textView.topAnchor.constraint(equalTo: editorWell.topAnchor),
            textView.leadingAnchor.constraint(equalTo: editorWell.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: editorWell.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: editorWell.bottomAnchor),

            placeholderLabel.topAnchor.constraint(equalTo: editorWell.topAnchor, constant: 12),
            placeholderLabel.leadingAnchor.constraint(equalTo: editorWell.leadingAnchor, constant: 15),
            placeholderLabel.trailingAnchor.constraint(equalTo: editorWell.trailingAnchor, constant: -15),

            countLabel.leadingAnchor.constraint(equalTo: editorCard.leadingAnchor, constant: 16),
            countLabel.bottomAnchor.constraint(equalTo: editorCard.bottomAnchor, constant: -12),

            syncedHintLabel.leadingAnchor.constraint(equalTo: addressCard.leadingAnchor, constant: 4),
            syncedHintLabel.trailingAnchor.constraint(equalTo: addressCard.trailingAnchor, constant: -4),
            syncedHintLabel.bottomAnchor.constraint(equalTo: clearButton.topAnchor, constant: -10),

            clearButton.leadingAnchor.constraint(equalTo: addressCard.leadingAnchor),
            clearButton.trailingAnchor.constraint(equalTo: addressCard.trailingAnchor),
            clearButton.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -14),
            clearButton.heightAnchor.constraint(equalToConstant: 48)
        ])
    }

    private func configureIconButton(
        _ button: UIButton,
        symbol: String,
        label: String,
        action: @escaping () -> Void
    ) {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        )
        config.baseForegroundColor = AppColor.ink
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        button.configuration = config
        button.accessibilityLabel = label
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    // MARK: - 状态与交互

    private func updateAddress() {
        let url = environment.stolnk.clipURL
        addressLabel.text = url ?? R.Strings.receivedAddressUnavailable.localizedString()
        let hasURL = url != nil
        copyAddressButton.isEnabled = hasURL
        qrButton.isEnabled = hasURL
        shareAddressButton.isEnabled = hasURL
        if let email = environment.stolnk.account?.email {
            accountHintLabel.text = R.Strings.clipAccountShared.formatted(email)
        } else {
            accountHintLabel.text = R.Strings.clipAccountSignInHint.localizedString()
        }
    }

    private func updateStatus(connected: Bool, reconnecting: Bool) {
        if connected {
            statusDot.backgroundColor = AppColor.FileTile.folderForeground
            statusLabel.text = R.Strings.clipStatusConnected.localizedString()
            statusLabel.textColor = AppColor.FileTile.folderForeground
        } else {
            statusDot.backgroundColor = AppColor.orange
            statusLabel.text = (reconnecting
                ? R.Strings.clipStatusReconnecting
                : R.Strings.clipStatusConnecting).localizedString()
            statusLabel.textColor = AppColor.textSecondary
        }
    }

    private func updateControls() {
        let text = textView.text ?? ""
        placeholderLabel.isHidden = !text.isEmpty
        clearButton.isEnabled = !text.isEmpty
        countLabel.text = R.Strings.clipCharCount.formatted(Int64(text.count))
    }

    private func observeLifecycle() {
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                self.environment.stolnk.reconnectClipIfNeeded()
            }
        }
        stateObserver = NotificationCenter.default.addObserver(
            forName: .stolnkStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAddress() }
        }
        accountObserver = NotificationCenter.default.addObserver(
            forName: .stolnkAccountDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateAddress()
                if self.isActive {
                    self.environment.stolnk.reconnectClipIfNeeded()
                }
            }
        }
        clipObserver = NotificationCenter.default.addObserver(
            forName: .stolnkClipDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyClipState(syncSystemClipboard: true)
            }
        }
    }

    @objc private func dismissKeyboard() {
        view.endEditing(true)
    }

    private func copyAddress() {
        guard let url = environment.stolnk.clipURL else { return }
        UIPasteboard.general.string = url
        HapticManager.notification(.success)
        PaperToast.show(R.Strings.inboxCopied.localizedString(), in: view)
    }

    private func showQRCode() {
        guard let address = environment.stolnk.clipURL,
              let image = QRCode.image(for: address) else { return }
        present(InboxQRViewController(image: image, address: address), animated: true)
    }

    private func shareAddress() {
        guard let address = environment.stolnk.clipURL, let url = URL(string: address) else { return }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = shareAddressButton
        controller.popoverPresentationController?.sourceRect = shareAddressButton.bounds
        present(controller, animated: true)
    }

    private func syncToSystemClipboard(_ text: String) {
        guard !text.isEmpty else {
            syncedHintLabel.isHidden = true
            return
        }
        UIPasteboard.general.string = text
        syncedHintLabel.isHidden = false
    }

    private func clearText() {
        debounceTask?.cancel()
        textView.text = ""
        syncedHintLabel.isHidden = true
        updateControls()
        HapticManager.selection()
        sendClipUpdate("")
    }

    // MARK: - C++ Engine 实时同步

    private func applyClipState(syncSystemClipboard: Bool) {
        let stolnk = environment.stolnk
        switch stolnk.clipConnectionState {
        case "connected":
            updateStatus(connected: true, reconnecting: false)
        case "reconnecting":
            updateStatus(connected: false, reconnecting: true)
        default:
            updateStatus(connected: false, reconnecting: false)
        }

        if let err = stolnk.clipError, !err.isEmpty {
            let msg = (err == "too_large") ? R.Strings.clipTooLarge.localizedString() : err
            PaperToast.show(msg, in: view, isError: true)
        }

        let incoming = stolnk.clipText
        if textView.text != incoming {
            isApplyingRemote = true
            textView.text = incoming
            isApplyingRemote = false
            updateControls()
            if syncSystemClipboard {
                syncToSystemClipboard(incoming)
            }
        }
    }

    private func scheduleSendUpdate(_ text: String) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.sendClipUpdate(text)
            self.syncToSystemClipboard(text)
        }
    }

    private func sendClipUpdate(_ text: String) {
        environment.stolnk.updateLocalClip(text)
    }
}

extension ClipboardViewController: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) {
        guard !isApplyingRemote else { return }
        updateControls()
        // 中文等输入法拼写候选态暂不发送，等选词上屏后再防抖同步。
        guard textView.markedTextRange == nil else { return }
        scheduleSendUpdate(textView.text ?? "")
    }
}
