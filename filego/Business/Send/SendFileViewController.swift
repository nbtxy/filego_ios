import StolnkCore
import PhotosUI
import StolnkLAN
import UIKit
import UniformTypeIdentifiers

/**
 iOS 端文件发送页：支持端到端加密发送到任意 `{name}.stolnk.com` 收件箱，
 优先局域网 WebRTC 直传，失败或对方离线自动回落云端中转。

 - 已登录邮箱时自动展示「我的设备」快捷选项，一键发给同账号下的 Mac / 其他设备；
 - 输入子域名时无需填写公共后缀（`.stolnk.com`），粘贴完整域名也兼容；
 - 支持直接发送本机 Drive 的文件/文件夹（文件夹自动打包 `.zip`），也支持从系统「文件」App 临时添加文件。
 */
@MainActor
final class SendFileViewController: UIViewController {
    private static let recentTargetsKey = "send.recentTargets"

    private let environment: AppEnvironment

    private struct StagedItem: Equatable {
        let url: URL
        let securityScoped: Bool
        var name: String { url.lastPathComponent }
        var isDirectory: Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    private var stagedItems: [StagedItem]
    private var recentTargets: [String] = []
    private var isSending = false
    private var fileModeViews: [UIView] = []
    private var sendTask: Task<Void, Never>?
    private var stateObserver: NSObjectProtocol?

    private let scrollView = UIScrollView()
    private let stack = UIStackView()

    // Recipient input
    private let targetField = UITextField()
    private let suffixLabel = UILabel()
    private let devicesSection = UIStackView()
    private let devicesChipStack = UIStackView()
    private let recentSection = UIStackView()
    private let recentChipStack = UIStackView()
    private let lanSection = UIStackView()
    private let lanChipStack = UIStackView()

    // Optional password
    private let passwordCard = UIStackView()
    private let passwordField = UITextField()
    private var needsPassword = false

    // Files list
    private let filesHeaderLabel = UILabel()
    private let addPhotoButton = PaperButton.ghost(
        title: (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "相册" : "Photos"),
        image: UIImage(systemName: "photo.on.rectangle")
    )
    private let addFileButton = PaperButton.ghost(
        title: (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "文件" : "Files"),
        image: UIImage(systemName: "folder")
    )
    private let filesListStack = UIStackView()

    // Progress & feedback
    private let progressCard = UIStackView()
    private let progressTitleLabel = UILabel()
    private let progressMetaLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let errorLabel = UILabel()

    // Action button
    private let sendButton = PaperButton.primary(title: R.Strings.sendAction.localizedString())

    // 文件 / 文本 mode
    private let modeContainer = UIView()
    private let modeControl = UISegmentedControl(items: [
        (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "文件" : "Files"),
        (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "文本" : "Text"),
    ])
    private let filesCardView = UIStackView()
    private let textModeCard = UIStackView()
    private let textView = UITextView()
    private let textPlaceholder = UILabel()
    private let textCountLabel = UILabel()
    private let textSendButton = PaperButton.primary(
        title: (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "发送文本" : "Send Text"))
    private var isSendingText = false

    // Recent sent history
    private let recentSentCard = UIStackView()
    private let recentSentHeaderLabel = UILabel()
    private let clearRecentSentButton = UIButton(type: .system)
    private let recentSentListStack = UIStackView()

    init(environment: AppEnvironment, files: [URL] = []) {
        self.environment = environment
        self.stagedItems = files.map { StagedItem(url: $0, securityScoped: false) }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        sendTask?.cancel()
        if let stateObserver {
            NotificationCenter.default.removeObserver(stateObserver)
        }
    }

    static func present(
        from presenter: UIViewController,
        environment: AppEnvironment,
        files: [URL] = []
    ) {
        let controller = SendFileViewController(environment: environment, files: files)
        let navigation = UINavigationController(rootViewController: controller)
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .close,
            primaryAction: UIAction { [weak controller] _ in controller?.handleClose() }
        )
        presenter.present(navigation, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = R.Strings.sendTitle.localizedString()
        view.backgroundColor = AppColor.background
        loadRecentTargets()
        configureView()
        prefillInitialTarget()
        render()

        stateObserver = NotificationCenter.default.addObserver(
            forName: .stolnkStateDidChange,
            object: environment.stolnk,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.renderChips()
                self?.renderRecentSent()
            }
        }

        if environment.stolnk.isLoggedIn {
            Task {
                _ = try? await environment.stolnk.refreshAccountOverview()
                prefillInitialTarget()
                renderChips()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            sendTask?.cancel()
            releaseSecurityScopedResources()
        }
    }

    // MARK: - 视图搭建

    private func configureView() {
        scrollView.keyboardDismissMode = .interactive
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = AppSpacing.medium
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        scrollView.addSubview(stack)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -28)
        ])

        configureTargetCard()
        configureTextModeCard()
        configurePasswordCard()
        configureFilesCard()
        configureProgressCard()

        errorLabel.font = .preferredFont(forTextStyle: .footnote)
        errorLabel.adjustsFontForContentSizeCategory = true
        errorLabel.textColor = AppColor.danger
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        stack.addArrangedSubview(errorLabel)

        sendButton.heightAnchor.constraint(equalToConstant: 50).isActive = true
        sendButton.addAction(UIAction { [weak self] _ in self?.startSending() }, for: .touchUpInside)
        stack.addArrangedSubview(sendButton)

        configureRecentSentCard()
        // Every view that belongs to file mode; text mode hides these in render().
        fileModeViews = [passwordCard, filesCardView, progressCard, sendButton, recentSentCard]

        let tap = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    private func configureTargetCard() {
        let card = UIStackView()
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = .init(top: 14, leading: 16, bottom: 14, trailing: 16)
        AppMaterial.raise(card, radius: AppRadius.card)

        let titleLabel = UILabel()
        titleLabel.text = R.Strings.sendRecipientTitle.localizedString()
        titleLabel.font = .preferredFont(forTextStyle: .footnote)
        titleLabel.textColor = AppColor.textSecondary
        card.addArrangedSubview(titleLabel)

        targetField.placeholder = R.Strings.sendRecipientPlaceholder.localizedString()
        targetField.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
        targetField.textColor = AppColor.textPrimary
        targetField.autocapitalizationType = .none
        targetField.autocorrectionType = .no
        targetField.keyboardType = .URL
        targetField.returnKeyType = .done
        targetField.clearButtonMode = .whileEditing
        targetField.addTarget(self, action: #selector(targetTextChanged), for: .editingChanged)
        targetField.delegate = self
        targetField.translatesAutoresizingMaskIntoConstraints = false

        let fieldBox = UIView()
        fieldBox.backgroundColor = AppColor.well
        fieldBox.layer.cornerRadius = AppRadius.control
        fieldBox.layer.borderWidth = 1
        fieldBox.layer.borderColor = AppColor.line.cgColor
        fieldBox.translatesAutoresizingMaskIntoConstraints = false
        fieldBox.heightAnchor.constraint(equalToConstant: 44).isActive = true
        fieldBox.addSubview(targetField)
        NSLayoutConstraint.activate([
            targetField.leadingAnchor.constraint(equalTo: fieldBox.leadingAnchor, constant: 12),
            targetField.trailingAnchor.constraint(equalTo: fieldBox.trailingAnchor, constant: -10),
            targetField.centerYAnchor.constraint(equalTo: fieldBox.centerYAnchor)
        ])

        suffixLabel.text = environment.stolnk.nameSuffix
        suffixLabel.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        suffixLabel.textColor = AppColor.textSecondary
        suffixLabel.setContentHuggingPriority(.required, for: .horizontal)
        suffixLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let inputRow = UIStackView(arrangedSubviews: [fieldBox, suffixLabel])
        inputRow.axis = .horizontal
        inputRow.alignment = .center
        inputRow.spacing = 8
        card.addArrangedSubview(inputRow)
        configureModeControl(in: card)

        // My Devices chip row
        devicesSection.axis = .vertical
        devicesSection.spacing = 6
        let devicesTitle = UILabel()
        devicesTitle.text = R.Strings.sendMyDevices.localizedString()
        devicesTitle.font = .preferredFont(forTextStyle: .caption1)
        devicesTitle.textColor = AppColor.textSecondary
        devicesSection.addArrangedSubview(devicesTitle)
        devicesSection.addArrangedSubview(makeChipScroll(stack: devicesChipStack))
        card.addArrangedSubview(devicesSection)

        // Recent targets chip row
        recentSection.axis = .vertical
        recentSection.spacing = 6
        let recentTitle = UILabel()
        recentTitle.text = R.Strings.sendRecentRecipients.localizedString()
        recentTitle.font = .preferredFont(forTextStyle: .caption1)
        recentTitle.textColor = AppColor.textSecondary
        recentSection.addArrangedSubview(recentTitle)
        recentSection.addArrangedSubview(makeChipScroll(stack: recentChipStack))

        // LAN devices (peers discovered on this network that are not account devices)
        lanSection.axis = .vertical
        lanSection.spacing = 6
        let lanTitle = UILabel()
        lanTitle.text = Locale.preferredLanguages.first?.hasPrefix("zh") == true
            ? "局域网设备" : "LAN Devices"
        lanTitle.font = .preferredFont(forTextStyle: .caption1)
        lanTitle.textColor = AppColor.textSecondary
        lanSection.addArrangedSubview(lanTitle)
        lanSection.addArrangedSubview(makeChipScroll(stack: lanChipStack))
        lanSection.isHidden = true
        card.addArrangedSubview(lanSection)
        card.addArrangedSubview(recentSection)

        stack.addArrangedSubview(card)
    }

    private func makeChipScroll(stack chipStack: UIStackView) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        chipStack.axis = .horizontal
        chipStack.spacing = 8
        chipStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(chipStack)
        NSLayoutConstraint.activate([
            chipStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            chipStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            chipStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            chipStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            chipStack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)
        ])
        return scroll
    }

    private func configurePasswordCard() {
        passwordCard.axis = .vertical
        passwordCard.spacing = 8
        passwordCard.isLayoutMarginsRelativeArrangement = true
        passwordCard.directionalLayoutMargins = .init(top: 14, leading: 16, bottom: 14, trailing: 16)
        AppMaterial.raise(passwordCard, radius: AppRadius.card)

        let title = UILabel()
        title.text = R.Strings.sendPasswordTitle.localizedString()
        title.font = .preferredFont(forTextStyle: .footnote)
        title.textColor = AppColor.textSecondary
        passwordCard.addArrangedSubview(title)

        passwordField.placeholder = R.Strings.sendPasswordPlaceholder.localizedString()
        passwordField.font = AppTypography.body
        passwordField.textColor = AppColor.textPrimary
        passwordField.isSecureTextEntry = true
        passwordField.returnKeyType = .done
        passwordField.delegate = self
        passwordField.translatesAutoresizingMaskIntoConstraints = false

        let box = UIView()
        box.backgroundColor = AppColor.well
        box.layer.cornerRadius = AppRadius.control
        box.layer.borderWidth = 1
        box.layer.borderColor = AppColor.line.cgColor
        box.translatesAutoresizingMaskIntoConstraints = false
        box.heightAnchor.constraint(equalToConstant: 44).isActive = true
        box.addSubview(passwordField)
        NSLayoutConstraint.activate([
            passwordField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            passwordField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            passwordField.centerYAnchor.constraint(equalTo: box.centerYAnchor)
        ])
        passwordCard.addArrangedSubview(box)
        passwordCard.isHidden = true
        stack.addArrangedSubview(passwordCard)
    }

    private func configureModeControl(in parent: UIStackView) {
        modeContainer.backgroundColor = AppColor.paper2
        modeContainer.layer.cornerRadius = 10
        modeContainer.clipsToBounds = true
        modeContainer.translatesAutoresizingMaskIntoConstraints = false

        modeControl.selectedSegmentIndex = 0
        modeControl.selectedSegmentTintColor = AppColor.ink
        modeControl.backgroundColor = .clear
        modeControl.setTitleTextAttributes(
            [.foregroundColor: AppColor.textPrimary,
             .font: UIFont.systemFont(ofSize: 14, weight: .medium)],
            for: .normal)
        modeControl.setTitleTextAttributes(
            [.foregroundColor: UIColor.white,
             .font: UIFont.systemFont(ofSize: 14, weight: .semibold)],
            for: .selected)
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        modeContainer.addSubview(modeControl)

        NSLayoutConstraint.activate([
            modeContainer.heightAnchor.constraint(equalToConstant: 40),
            modeControl.topAnchor.constraint(equalTo: modeContainer.topAnchor, constant: 3),
            modeControl.bottomAnchor.constraint(equalTo: modeContainer.bottomAnchor, constant: -3),
            modeControl.leadingAnchor.constraint(equalTo: modeContainer.leadingAnchor, constant: 3),
            modeControl.trailingAnchor.constraint(equalTo: modeContainer.trailingAnchor, constant: -3),
        ])
        parent.addArrangedSubview(modeContainer)
    }

    private func configureTextModeCard() {
        textModeCard.axis = .vertical
        textModeCard.spacing = 10
        textModeCard.isLayoutMarginsRelativeArrangement = true
        textModeCard.directionalLayoutMargins = .init(top: 14, leading: 16, bottom: 14, trailing: 16)
        AppMaterial.raise(textModeCard, radius: AppRadius.card)

        let editorBox = UIView()
        editorBox.backgroundColor = AppColor.well
        editorBox.layer.cornerRadius = AppRadius.control
        editorBox.layer.borderWidth = 1
        editorBox.layer.borderColor = AppColor.line.cgColor
        editorBox.translatesAutoresizingMaskIntoConstraints = false

        textView.font = AppTypography.body
        textView.backgroundColor = .clear
        textView.textColor = AppColor.textPrimary
        textView.textContainerInset = .init(top: 10, left: 8, bottom: 10, right: 8)
        textView.delegate = self
        textView.translatesAutoresizingMaskIntoConstraints = false
        editorBox.addSubview(textView)

        textPlaceholder.text = Locale.preferredLanguages.first?.hasPrefix("zh") == true
            ? "输入或粘贴要发送的文本…" : "Type or paste the text to send…"
        textPlaceholder.font = AppTypography.body
        textPlaceholder.textColor = AppColor.textSecondary
        textPlaceholder.numberOfLines = 0
        textPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        editorBox.addSubview(textPlaceholder)

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: editorBox.topAnchor),
            textView.leadingAnchor.constraint(equalTo: editorBox.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: editorBox.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: editorBox.bottomAnchor),
            textView.heightAnchor.constraint(equalToConstant: 150),
            textPlaceholder.topAnchor.constraint(equalTo: editorBox.topAnchor, constant: 12),
            textPlaceholder.leadingAnchor.constraint(equalTo: editorBox.leadingAnchor, constant: 13),
            textPlaceholder.trailingAnchor.constraint(equalTo: editorBox.trailingAnchor, constant: -13),
        ])
        textModeCard.addArrangedSubview(editorBox)

        let pasteButton = UIButton(type: .system)
        pasteButton.setTitle(
            Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "粘贴" : "Paste",
            for: .normal)
        pasteButton.setImage(UIImage(systemName: "doc.on.clipboard"), for: .normal)
        pasteButton.addTarget(self, action: #selector(pasteIntoText), for: .touchUpInside)

        textCountLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textCountLabel.textColor = AppColor.textSecondary
        textCountLabel.setContentHuggingPriority(.required, for: .horizontal)

        let metaRow = UIStackView(arrangedSubviews: [pasteButton, textCountLabel, UIView()])
        metaRow.axis = .horizontal
        metaRow.spacing = 10
        metaRow.alignment = .center
        textModeCard.addArrangedSubview(metaRow)

        textSendButton.heightAnchor.constraint(equalToConstant: 46).isActive = true
        textSendButton.addAction(
            UIAction { [weak self] _ in self?.sendTextMessage() }, for: .touchUpInside)
        textModeCard.addArrangedSubview(textSendButton)

        textModeCard.isHidden = true
        stack.addArrangedSubview(textModeCard)
    }

    @objc private func modeChanged() {
        view.endEditing(true)
        render()
        scrollView.setContentOffset(.zero, animated: false)
    }

    @objc private func pasteIntoText() {
        guard let pasted = UIPasteboard.general.string, !pasted.isEmpty else { return }
        if textView.text.isEmpty {
            textView.text = pasted
        } else {
            textView.text += (textView.text.hasSuffix("\n") ? "" : "\n") + pasted
        }
        render()
    }

    private func sendTextMessage() {
        guard !isSendingText, parseTarget() != nil else { return }
        let text = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isSendingText = true
        textSendButton.isEnabled = false
        Task {
            do {
                try await environment.stolnk.sendText(text, to: trimmedTarget)
                textView.text = ""
                HapticManager.notification(.success)
                PaperToast.show(
                    Locale.preferredLanguages.first?.hasPrefix("zh") == true
                        ? "文本已发送" : "Text sent", in: view)
            } catch {
                showError(error.localizedDescription)
            }
            isSendingText = false
            render()
        }
    }

    private func configureFilesCard() {
        let card = filesCardView
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = .init(top: 14, leading: 16, bottom: 14, trailing: 16)
        AppMaterial.raise(card, radius: AppRadius.card)

        filesHeaderLabel.font = .preferredFont(forTextStyle: .footnote)
        filesHeaderLabel.textColor = AppColor.textSecondary

        addPhotoButton.addAction(
            UIAction { [weak self] _ in self?.presentPhotoPicker() }, for: .touchUpInside)
        addFileButton.addAction(
            UIAction { [weak self] _ in self?.presentFilePicker() }, for: .touchUpInside)
        let addButtons = UIStackView(arrangedSubviews: [addPhotoButton, addFileButton])
        addButtons.axis = .horizontal
        addButtons.spacing = 6
        addButtons.setContentHuggingPriority(.required, for: .horizontal)

        let header = UIStackView(arrangedSubviews: [filesHeaderLabel, UIView(), addButtons])
        header.axis = .horizontal
        header.alignment = .center
        card.addArrangedSubview(header)

        filesListStack.axis = .vertical
        filesListStack.spacing = 8
        card.addArrangedSubview(filesListStack)

        stack.addArrangedSubview(card)
    }

    private func configureProgressCard() {
        progressCard.axis = .vertical
        progressCard.spacing = 8
        progressCard.isLayoutMarginsRelativeArrangement = true
        progressCard.directionalLayoutMargins = .init(top: 14, leading: 16, bottom: 14, trailing: 16)
        AppMaterial.raise(progressCard, radius: AppRadius.card)

        progressTitleLabel.font = AppTypography.body
        progressTitleLabel.textColor = AppColor.textPrimary
        progressTitleLabel.lineBreakMode = .byTruncatingMiddle

        progressMetaLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        progressMetaLabel.textColor = AppColor.textSecondary

        progressView.tintColor = AppColor.ink
        progressView.trackTintColor = AppColor.paper2

        progressCard.addArrangedSubview(progressTitleLabel)
        progressCard.addArrangedSubview(progressView)
        progressCard.addArrangedSubview(progressMetaLabel)
        progressCard.isHidden = true
        stack.addArrangedSubview(progressCard)
    }

    private func configureRecentSentCard() {
        recentSentCard.axis = .vertical
        recentSentCard.spacing = 10
        recentSentCard.isLayoutMarginsRelativeArrangement = true
        recentSentCard.directionalLayoutMargins = .init(top: 14, leading: 16, bottom: 14, trailing: 16)
        AppMaterial.raise(recentSentCard, radius: AppRadius.card)

        let isZh = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
        recentSentHeaderLabel.text = isZh ? "最近发送" : "Recent Sent"
        recentSentHeaderLabel.font = .preferredFont(forTextStyle: .footnote)
        recentSentHeaderLabel.textColor = AppColor.textSecondary

        clearRecentSentButton.setTitle(isZh ? "清空" : "Clear", for: .normal)
        clearRecentSentButton.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
        clearRecentSentButton.setTitleColor(AppColor.danger, for: .normal)
        clearRecentSentButton.setContentHuggingPriority(.required, for: .horizontal)
        clearRecentSentButton.addAction(UIAction { [weak self] _ in self?.confirmClearRecentSent() }, for: .touchUpInside)

        let header = UIStackView(arrangedSubviews: [recentSentHeaderLabel, UIView(), clearRecentSentButton])
        header.axis = .horizontal
        header.alignment = .center
        recentSentCard.addArrangedSubview(header)

        recentSentListStack.axis = .vertical
        recentSentListStack.spacing = 8
        recentSentCard.addArrangedSubview(recentSentListStack)

        recentSentCard.isHidden = true
        stack.addArrangedSubview(recentSentCard)
    }

    private func confirmClearRecentSent() {
        let isZh = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
        let alert = UIAlertController(
            title: isZh ? "清空发送记录" : "Clear Sent History",
            message: isZh ? "确定清空所有最近发送记录吗？" : "Clear all recent sent history records?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: isZh ? "取消" : "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: isZh ? "清空" : "Clear", style: .destructive) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                _ = await self.environment.stolnk.clearSentHistory()
                self.renderRecentSent()
            }
        })
        present(alert, animated: true)
    }

    private func renderRecentSent() {
        let items = environment.stolnk.recentSent
        recentSentCard.isHidden = items.isEmpty
        recentSentListStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !items.isEmpty else { return }

        let formatter = ByteCountFormatter()
        formatter.countStyle = .file

        for item in items.prefix(15) {
            let row = UIStackView()
            row.axis = .vertical
            row.spacing = 2

            let nameLabel = UILabel()
            nameLabel.text = item.filename
            nameLabel.font = AppTypography.body
            nameLabel.textColor = AppColor.textPrimary
            nameLabel.lineBreakMode = .byTruncatingMiddle

            let targetShort = shortSubdomain(item.targetAddress)
            let sizeText = item.size > 0 ? formatter.string(fromByteCount: Int64(item.size)) : ""
            let transportText: String
            if item.transport.isEmpty {
                transportText = ""
            } else {
                transportText = "[\(TransferTransport(wire: item.transport).label)]"
            }
            let metaParts = ["→ \(targetShort)", sizeText, transportText].filter { !$0.isEmpty }
            let metaLabel = UILabel()
            metaLabel.text = metaParts.joined(separator: " · ")
            metaLabel.font = .preferredFont(forTextStyle: .caption1)
            metaLabel.textColor = AppColor.textSecondary
            metaLabel.lineBreakMode = .byTruncatingTail

            row.addArrangedSubview(nameLabel)
            row.addArrangedSubview(metaLabel)
            recentSentListStack.addArrangedSubview(row)
        }
    }

    // MARK: - 状态与渲染

    private var trimmedTarget: String {
        (targetField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasExplicitDomain: Bool {
        trimmedTarget.contains(".") || trimmedTarget.contains(":")
    }

    private func shortSubdomain(_ raw: String) -> String {
        TargetAddress.shortSubdomain(raw, defaultBaseHost: environment.stolnk.sendBaseHost)
    }

    private func parseTarget() -> (label: String, origin: URL)? {
        TargetAddress.parse(
            trimmedTarget,
            defaultBaseHost: environment.stolnk.sendBaseHost,
            defaultScheme: environment.stolnk.sendScheme
        )
    }

    private func prefillInitialTarget() {
        guard trimmedTarget.isEmpty else { return }
        if let firstDevice = environment.stolnk.otherAccountDevices.first?.name {
            targetField.text = firstDevice
        } else if let firstRecent = recentTargets.first {
            targetField.text = shortSubdomain(firstRecent)
        }
    }

    private func render() {
        suffixLabel.isHidden = hasExplicitDomain
        let textMode = modeControl.selectedSegmentIndex == 1
        for view in fileModeViews { view.isHidden = textMode }
        textModeCard.isHidden = !textMode
        passwordCard.isHidden = textMode || !needsPassword
        progressCard.isHidden = textMode || !isSending
        modeControl.isEnabled = !isSending && !isSendingText
        let trimmedText = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        textCountLabel.text = textMode
            ? "\(trimmedText.utf8.count) " + (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "字节" : "bytes")
            : ""
        textPlaceholder.isHidden = !trimmedText.isEmpty
        textSendButton.isEnabled = !isSendingText && !trimmedText.isEmpty && parseTarget() != nil
        targetField.isEnabled = !isSending
        passwordField.isEnabled = !isSending
        addFileButton.isEnabled = !isSending

        var btnConfig = sendButton.configuration
        btnConfig?.title = isSending
            ? R.Strings.sendSending.localizedString()
            : R.Strings.sendAction.localizedString()
        sendButton.configuration = btnConfig
        sendButton.isEnabled = !isSending && !stagedItems.isEmpty && parseTarget() != nil

        renderChips()
        renderFiles()
        renderRecentSent()
    }

    private func renderChips() {
        let currentShort = shortSubdomain(trimmedTarget).lowercased()
        let isZh = Locale.preferredLanguages.first?.hasPrefix("zh") == true

        // My Devices
        devicesChipStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let devices = environment.stolnk.otherAccountDevices
        devicesSection.isHidden = devices.isEmpty
        for device in devices {
            guard let name = device.name else { continue }
            let selected = currentShort == name.lowercased()
            let title = environment.stolnk.isOnSameLAN(name: name)
                ? name + (isZh ? " · 局域网" : " · LAN")
                : name
            let chip = makeChip(title: title, icon: "laptopcomputer", selected: selected) { [weak self] in
                self?.selectTarget(name)
            }
            devicesChipStack.addArrangedSubview(chip)
        }

        // Recent Targets (deduplicated against My Devices)
        recentChipStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let deviceNames = Set(devices.compactMap { $0.name?.lowercased() })
        let filteredRecent = recentTargets
            .map { shortSubdomain($0) }
            .filter { !$0.isEmpty && !deviceNames.contains($0.lowercased()) }
        recentSection.isHidden = filteredRecent.isEmpty
        for short in filteredRecent {
            let selected = currentShort == short.lowercased()
            let chip = makeChip(title: short, icon: nil, selected: selected) { [weak self] in
                self?.selectTarget(short)
            }
            recentChipStack.addArrangedSubview(chip)
        }

        // LAN Devices: peers discovered on this network that are NOT in the
        // signed-in account's device list. Legacy peers without a name can't
        // be send targets, so they stay hidden.
        lanChipStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let accountIDs = Set(environment.stolnk.accountDevices.map(\.deviceID))
        var takenNames = deviceNames
        if let me = environment.stolnk.name, !me.isEmpty {
            takenNames.insert(shortSubdomain(me).lowercased())
        }
        var seenNames: Set<String> = []
        let lanPeers = environment.stolnk.lanPeers.filter { peer in
            guard let rawName = peer.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty else { return false }
            guard !accountIDs.contains(peer.deviceID) else { return false }
            let short = shortSubdomain(rawName)
            guard !short.isEmpty, !environment.stolnk.isSelfTarget(short) else { return false }
            let key = short.lowercased()
            guard !takenNames.contains(key), seenNames.insert(key).inserted else { return false }
            return true
        }
        lanSection.isHidden = lanPeers.isEmpty
        for peer in lanPeers {
            guard let rawName = peer.name else { continue }
            let short = shortSubdomain(rawName)
            let selected = currentShort == short.lowercased()
            let chip = makeChip(title: short, icon: "wifi", selected: selected) { [weak self] in
                self?.selectTarget(short)
            }
            lanChipStack.addArrangedSubview(chip)
        }
    }

    private func makeChip(
        title: String,
        icon: String?,
        selected: Bool,
        action: @escaping () -> Void
    ) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        if let icon {
            config.image = UIImage(systemName: icon)
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 11)
            config.imagePadding = 5
        }
        config.cornerStyle = .capsule
        config.contentInsets = .init(top: 6, leading: 10, bottom: 6, trailing: 10)
        config.baseBackgroundColor = selected ? AppColor.ink : AppColor.paper2
        config.baseForegroundColor = selected ? AppColor.white : AppColor.textPrimary
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
            return out
        }
        let button = UIButton(configuration: config)
        button.isEnabled = !isSending
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func renderFiles() {
        filesHeaderLabel.text = R.Strings.sendFilesHeader.formatted(stagedItems.count)
        filesListStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        if stagedItems.isEmpty {
            let empty = UILabel()
            empty.text = R.Strings.sendFilesEmpty.localizedString()
            empty.font = AppTypography.body
            empty.textColor = AppColor.textSecondary
            empty.textAlignment = .center
            empty.numberOfLines = 0
            filesListStack.addArrangedSubview(empty)
            return
        }

        for (index, item) in stagedItems.enumerated() {
            let icon = UIImageView(image: UIImage(systemName: item.isDirectory ? "folder.fill" : "doc.fill"))
            icon.tintColor = item.isDirectory
                ? AppColor.FileTile.folderForeground
                : AppColor.FileTile.documentForeground
            icon.contentMode = .scaleAspectFit
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 22).isActive = true

            let nameLabel = UILabel()
            nameLabel.text = item.name
            nameLabel.font = AppTypography.body
            nameLabel.textColor = AppColor.textPrimary
            nameLabel.lineBreakMode = .byTruncatingMiddle

            let sizeLabel = UILabel()
            sizeLabel.font = .preferredFont(forTextStyle: .caption1)
            sizeLabel.textColor = AppColor.textSecondary
            if item.isDirectory {
                sizeLabel.text = R.Strings.sendFolderAutoZip.localizedString()
            } else {
                let attrs = try? FileManager.default.attributesOfItem(atPath: item.url.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                sizeLabel.text = ByteFormatting.storage(size)
            }

            let textStack = UIStackView(arrangedSubviews: [nameLabel, sizeLabel])
            textStack.axis = .vertical
            textStack.spacing = 2

            let row = UIStackView(arrangedSubviews: [icon, textStack])
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 10

            if !isSending {
                let removeBtn = UIButton(type: .system)
                removeBtn.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
                removeBtn.tintColor = AppColor.textSecondary
                removeBtn.setContentHuggingPriority(.required, for: .horizontal)
                removeBtn.addAction(UIAction { [weak self] _ in
                    self?.removeItem(at: index)
                }, for: .touchUpInside)
                row.addArrangedSubview(removeBtn)
            }
            filesListStack.addArrangedSubview(row)
        }
    }

    // MARK: - 交互

    private func selectTarget(_ name: String) {
        guard !isSending else { return }
        targetField.text = shortSubdomain(name)
        needsPassword = false
        showError(nil)
        render()
    }

    @objc private func targetTextChanged() {
        needsPassword = false
        showError(nil)
        render()
    }

    @objc private func dismissKeyboard() {
        view.endEditing(true)
    }

    private func removeItem(at index: Int) {
        guard stagedItems.indices.contains(index) else { return }
        let removed = stagedItems.remove(at: index)
        if removed.securityScoped {
            removed.url.stopAccessingSecurityScopedResource()
        }
        render()
    }

    private func presentFilePicker() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item, .folder])
        picker.allowsMultipleSelection = true
        picker.delegate = self
        present(picker, animated: true)
    }

    private func handleClose() {
        sendTask?.cancel()
        dismiss(animated: true)
    }

    private func showError(_ message: String?) {
        errorLabel.text = message
        errorLabel.isHidden = message == nil
    }

    // MARK: - 发送

    private func startSending() {
        guard !isSending, !stagedItems.isEmpty else { return }
        guard let parsed = parseTarget() else {
            showError(SendError.invalidAddress.localizedDescription)
            return
        }

        view.endEditing(true)
        isSending = true
        showError(nil)
        progressView.progress = 0
        progressTitleLabel.text = R.Strings.sendConnecting.localizedString()
        progressMetaLabel.text = parsed.label
        render()

        let items = stagedItems
        let password = (passwordField.text ?? "").isEmpty ? nil : passwordField.text

        sendTask = Task { [weak self] in
            guard let self else { return }
            do {
                self.recordRecentTarget(parsed.label)
                var paths: [String] = []
                for item in items {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: item.url.path, isDirectory: &isDir), isDir.boolValue {
                        let tempURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent("stolnk-\(UUID().uuidString)-\(item.url.lastPathComponent).zip")
                        try await Task.detached(priority: .userInitiated) {
                            try ArchiveService.compress(sources: [item.url], to: tempURL)
                        }.value
                        paths.append(tempURL.path)
                    } else {
                        paths.append(item.url.path)
                    }
                }

                try await self.environment.stolnk.sendFiles(
                    target: parsed.label,
                    paths: paths,
                    password: password
                ) { [weak self] fraction, bytesPerSecond, transport in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.progressView.setProgress(Float(fraction), animated: true)
                        let transportText: String
                        switch transport {
                        case .local:
                            transportText = R.Strings.sendTransportLocal.localizedString()
                        case .lan:
                            transportText = R.Strings.sendTransportLan.localizedString()
                        case .p2p:
                            transportText = R.Strings.sendTransportP2p.localizedString()
                        case .relay:
                            transportText = R.Strings.sendTransportCloud.localizedString()
                        }
                        let speed = formatTransferSpeed(bytesPerSecond)
                        self.progressMetaLabel.text = "\(transportText) · \(speed) · \(Int(fraction * 100))%"
                    }
                }

                self.isSending = false
                HapticManager.notification(.success)
                let parentView = self.presentingViewController?.view
                self.dismiss(animated: true) {
                    if let parentView {
                        PaperToast.show(
                            R.Strings.sendSuccess.formatted(self.shortSubdomain(parsed.label)),
                            in: parentView
                        )
                    }
                }
            } catch is CancellationError {
                self.isSending = false
                self.render()
            } catch let sendError as SendError {
                self.isSending = false
                if case .wrongPassword = sendError {
                    self.needsPassword = true
                }
                self.showError(sendError.localizedDescription)
                self.render()
            } catch {
                self.isSending = false
                self.showError(error.localizedDescription)
                self.render()
            }
        }
    }

    // MARK: - 历史记录与资源清理

    private func loadRecentTargets() {
        recentTargets = environment.keyValueStore.value(forKey: Self.recentTargetsKey) ?? []
    }

    private func recordRecentTarget(_ address: String) {
        let short = shortSubdomain(address)
        guard !short.isEmpty else { return }
        recentTargets.removeAll { $0.caseInsensitiveCompare(short) == .orderedSame }
        recentTargets.insert(short, at: 0)
        if recentTargets.count > 8 {
            recentTargets = Array(recentTargets.prefix(8))
        }
        environment.keyValueStore.set(recentTargets, forKey: Self.recentTargetsKey)
    }

    private func releaseSecurityScopedResources() {
        for item in stagedItems where item.securityScoped {
            item.url.stopAccessingSecurityScopedResource()
        }
    }
}

extension SendFileViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}

extension SendFileViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        for url in urls {
            if stagedItems.contains(where: { $0.url == url }) { continue }
            let accessed = url.startAccessingSecurityScopedResource()
            stagedItems.append(StagedItem(url: url, securityScoped: accessed))
        }
        render()
    }
}

extension SendFileViewController: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) {
        render()
    }
}

extension SendFileViewController: PHPickerViewControllerDelegate {
    private func presentPhotoPicker() {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 0
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("StolnkSendPhotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        for result in results {
            let provider = result.itemProvider
            guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { continue }
            let base = provider.suggestedName ?? "Photo"
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) {
                [weak self] url, _ in
                guard let self, let url else { return }
                let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
                let destination = folder.appendingPathComponent(
                    "\(base)-\(UUID().uuidString.prefix(8)).\(ext)")
                guard (try? FileManager.default.copyItem(at: url, to: destination)) != nil else {
                    return
                }
                DispatchQueue.main.async {
                    self.stagedItems.append(
                        StagedItem(url: destination, securityScoped: false))
                    self.render()
                }
            }
        }
    }
}
