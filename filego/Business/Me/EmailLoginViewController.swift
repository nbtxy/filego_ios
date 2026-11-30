import StolnkCore
import UIKit

/**
 邮箱验证码登录页。

 两个入口复用这一屏：
 1. 「我的 → 邮箱账号」push 进来；
 2. 付费墙购买/恢复会员前未登录时 modal 弹出（`present(from:environment:prompt:onSuccess:)`），
    登录成功后通过 `onSuccess` 自动衔接购买或恢复流程。
 */
@MainActor
final class EmailLoginViewController: UIViewController {
    private let environment: AppEnvironment
    private let promptText: String?
    private let onSuccess: (() -> Void)?

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let emailField = UITextField()
    private let codeField = UITextField()
    private let sendCodeButton = PaperButton.secondary(
        title: R.Strings.accountSendCode.localizedString())
    private let verifyButton = PaperButton.primary(
        title: R.Strings.accountSignIn.localizedString())
    private let feedbackLabel = UILabel()
    private let activity = UIActivityIndicatorView(style: .medium)

    private var isSending = false
    private var isVerifying = false
    private var hasSentCode = false
    private var cooldownRemaining = 0
    private var cooldownTimer: Timer?

    init(
        environment: AppEnvironment,
        prompt: String? = nil,
        onSuccess: (() -> Void)? = nil
    ) {
        self.environment = environment
        self.promptText = prompt
        self.onSuccess = onSuccess
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        cooldownTimer?.invalidate()
    }

    /// 模态弹出（带关闭按钮）。购买/恢复会员前未登录时走这里。
    static func present(
        from presenter: UIViewController,
        environment: AppEnvironment,
        prompt: String? = nil,
        onSuccess: (() -> Void)? = nil
    ) {
        let controller = EmailLoginViewController(
            environment: environment,
            prompt: prompt,
            onSuccess: onSuccess
        )
        let navigation = UINavigationController(rootViewController: controller)
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .close,
            primaryAction: UIAction { [weak navigation] _ in navigation?.dismiss(animated: true) }
        )
        presenter.present(navigation, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = R.Strings.accountLoginTitle.localizedString()
        view.backgroundColor = AppColor.background
        configureView()
        render()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            cooldownTimer?.invalidate()
            cooldownTimer = nil
        }
    }

    // MARK: - 视图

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
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24)
        ])

        let subtitle = UILabel()
        subtitle.text = promptText ?? R.Strings.accountLoginSubtitle.localizedString()
        subtitle.font = AppTypography.body
        subtitle.textColor = AppColor.textSecondary
        subtitle.numberOfLines = 0
        stack.addArrangedSubview(subtitle)

        let card = UIStackView()
        card.axis = .vertical
        card.spacing = 12
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = .init(top: 16, leading: 16, bottom: 16, trailing: 16)
        AppMaterial.raise(card, radius: AppRadius.card)

        configureField(
            emailField,
            placeholder: R.Strings.accountEmailPlaceholder.localizedString(),
            keyboard: .emailAddress,
            contentType: .emailAddress
        )
        emailField.returnKeyType = .next
        emailField.addTarget(self, action: #selector(textDidChange), for: .editingChanged)
        emailField.delegate = self

        let emailRow = UIStackView(arrangedSubviews: [wrapField(emailField)])
        emailRow.axis = .horizontal
        card.addArrangedSubview(emailRow)

        configureField(
            codeField,
            placeholder: R.Strings.accountCodePlaceholder.localizedString(),
            keyboard: .numberPad,
            contentType: .oneTimeCode
        )
        codeField.addTarget(self, action: #selector(textDidChange), for: .editingChanged)
        codeField.delegate = self

        sendCodeButton.setContentHuggingPriority(.required, for: .horizontal)
        sendCodeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        sendCodeButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        sendCodeButton.addAction(UIAction { [weak self] _ in self?.sendCode() }, for: .touchUpInside)

        let codeRow = UIStackView(arrangedSubviews: [wrapField(codeField), sendCodeButton])
        codeRow.axis = .horizontal
        codeRow.spacing = 10
        codeRow.alignment = .fill
        card.addArrangedSubview(codeRow)

        stack.addArrangedSubview(card)

        feedbackLabel.font = .preferredFont(forTextStyle: .footnote)
        feedbackLabel.adjustsFontForContentSizeCategory = true
        feedbackLabel.numberOfLines = 0
        feedbackLabel.isHidden = true
        stack.addArrangedSubview(feedbackLabel)

        verifyButton.heightAnchor.constraint(equalToConstant: 50).isActive = true
        verifyButton.addAction(UIAction { [weak self] _ in self?.verify() }, for: .touchUpInside)
        stack.addArrangedSubview(verifyButton)

        activity.hidesWhenStopped = true
        stack.addArrangedSubview(activity)

        let tap = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    private func configureField(
        _ field: UITextField,
        placeholder: String,
        keyboard: UIKeyboardType,
        contentType: UITextContentType
    ) {
        field.placeholder = placeholder
        field.font = AppTypography.body
        field.textColor = AppColor.textPrimary
        field.keyboardType = keyboard
        field.textContentType = contentType
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.clearButtonMode = .whileEditing
        field.translatesAutoresizingMaskIntoConstraints = false
    }

    private func wrapField(_ field: UITextField) -> UIView {
        let container = UIView()
        container.backgroundColor = AppColor.well
        container.layer.cornerRadius = AppRadius.control
        container.layer.borderWidth = 1
        container.layer.borderColor = AppColor.line.cgColor
        container.translatesAutoresizingMaskIntoConstraints = false
        container.heightAnchor.constraint(equalToConstant: 44).isActive = true
        container.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            field.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        return container
    }

    // MARK: - 状态与渲染

    private var trimmedEmail: String {
        (emailField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var trimmedCode: String {
        (codeField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isEmailValid: Bool {
        let email = trimmedEmail
        guard let at = email.firstIndex(of: "@") else { return false }
        let local = email[..<at]
        let domain = email[email.index(after: at)...]
        return !local.isEmpty && domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }

    private var isCodeValid: Bool {
        trimmedCode.count == 6 && trimmedCode.allSatisfy(\.isNumber)
    }

    private func render() {
        let busy = isSending || isVerifying
        busy ? activity.startAnimating() : activity.stopAnimating()

        emailField.isEnabled = !busy
        codeField.isEnabled = !busy

        var sendConfig = sendCodeButton.configuration
        if cooldownRemaining > 0 {
            sendConfig?.title = R.Strings.accountResendCountdown.formatted(cooldownRemaining)
        } else if hasSentCode {
            sendConfig?.title = R.Strings.accountResendCode.localizedString()
        } else {
            sendConfig?.title = R.Strings.accountSendCode.localizedString()
        }
        sendCodeButton.configuration = sendConfig
        sendCodeButton.isEnabled = !busy && cooldownRemaining == 0 && isEmailValid

        verifyButton.isEnabled = !busy && isEmailValid && isCodeValid
    }

    private func showFeedback(_ message: String?, isError: Bool) {
        feedbackLabel.text = message
        feedbackLabel.textColor = isError ? AppColor.danger : AppColor.textSecondary
        feedbackLabel.isHidden = message == nil
    }

    private func startCooldown(_ seconds: Int) {
        cooldownTimer?.invalidate()
        cooldownRemaining = max(1, seconds)
        render()
        cooldownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.cooldownRemaining = max(0, self.cooldownRemaining - 1)
                if self.cooldownRemaining == 0 {
                    timer.invalidate()
                    self.cooldownTimer = nil
                }
                self.render()
            }
        }
    }

    // MARK: - 操作

    @objc private func textDidChange() {
        render()
    }

    @objc private func dismissKeyboard() {
        view.endEditing(true)
    }

    private func sendCode() {
        guard !isSending, !isVerifying, isEmailValid else { return }
        let email = trimmedEmail
        isSending = true
        showFeedback(nil, isError: false)
        render()

        Task {
            do {
                let cooldown = try await environment.stolnk.sendEmailCode(email: email)
                isSending = false
                hasSentCode = true
                showFeedback(R.Strings.accountCodeSent.formatted(email), isError: false)
                startCooldown(cooldown)
                codeField.becomeFirstResponder()
            } catch {
                isSending = false
                showFeedback(error.localizedDescription, isError: true)
                render()
            }
        }
    }

    private func verify() {
        guard !isSending, !isVerifying, isEmailValid, isCodeValid else { return }
        let email = trimmedEmail
        let code = trimmedCode
        isVerifying = true
        showFeedback(nil, isError: false)
        view.endEditing(true)
        render()

        Task {
            do {
                _ = try await environment.stolnk.verifyEmailCode(email: email, code: code)
                isVerifying = false
                cooldownTimer?.invalidate()
                cooldownTimer = nil
                HapticManager.notification(.success)
                finishLogin()
            } catch {
                isVerifying = false
                showFeedback(error.localizedDescription, isError: true)
                render()
            }
        }
    }

    private func finishLogin() {
        let callback = onSuccess
        if presentingViewController != nil {
            dismiss(animated: true) {
                callback?()
            }
        } else {
            if let callback {
                callback()
            } else {
                navigationController?.popViewController(animated: true)
            }
        }
    }
}

extension EmailLoginViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if textField === emailField {
            if hasSentCode {
                codeField.becomeFirstResponder()
            } else {
                sendCode()
            }
        }
        return true
    }

    func textField(
        _ textField: UITextField,
        shouldChangeCharactersIn range: NSRange,
        replacementString string: String
    ) -> Bool {
        guard textField === codeField else { return true }
        let current = textField.text ?? ""
        guard let swiftRange = Range(range, in: current) else { return true }
        let updated = current.replacingCharacters(in: swiftRange, with: string)
        let digitsOnly = updated.filter(\.isNumber)
        if digitsOnly != updated || digitsOnly.count > 6 {
            textField.text = String(digitsOnly.prefix(6))
            textDidChange()
            return false
        }
        return true
    }
}
