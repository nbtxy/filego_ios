import UIKit

/**
 查看一条文本记录：从收到的文本通知点进来，或从历史页的文本行进来。

 文本可以选中复制；头部只说明方向、目标和时间，不重复正文。记录本身来自
 `TextTransferStore` 的持久化数据，不需要网络。
 */
@MainActor
final class TextViewController: UIViewController {
    private let environment: AppEnvironment
    private let record: TextRecord

    private let copyButton = PaperButton.secondary(
        title: R.Strings.textCopy.localizedString(),
        image: UIImage(systemName: "doc.on.doc")
    )
    private var copyResetTask: Task<Void, Never>?

    init(environment: AppEnvironment, record: TextRecord) {
        self.environment = environment
        self.record = record
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        copyResetTask?.cancel()
    }

    var recordID: UUID { record.id }

    override func viewDidLoad() {
        super.viewDidLoad()
        if !record.sent && !record.isRead {
            environment.stolnk.markTextRecordRead(id: record.id)
        }
        title = record.sent
            ? R.Strings.textSentTitle.localizedString()
            : R.Strings.textReceivedTitle.localizedString()
        view.backgroundColor = AppColor.background
        configureView()
    }

    private func configureView() {
        let header = makeHeader()
        let textCard = makeTextCard()

        header.translatesAutoresizingMaskIntoConstraints = false
        textCard.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        view.addSubview(textCard)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            textCard.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            textCard.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            textCard.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            textCard.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20)
        ])
    }

    private func makeHeader() -> UIView {
        let card = UIView()
        AppMaterial.raise(card, radius: AppRadius.card)

        let iconBox = UIView()
        iconBox.backgroundColor = AppColor.orange.withAlphaComponent(0.14)
        iconBox.layer.cornerRadius = AppRadius.control
        iconBox.layer.cornerCurve = .continuous
        iconBox.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "text.bubble.fill"))
        icon.tintColor = AppColor.orange
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon)

        let titleLabel = UILabel()
        titleLabel.text = record.sent
            ? R.Strings.textSentTitle.localizedString()
            : R.Strings.textReceivedTitle.localizedString()
        titleLabel.font = AppTypography.sectionTitle
        titleLabel.textColor = AppColor.textPrimary

        let subtitleLabel = UILabel()
        subtitleLabel.text = subtitle()
        subtitleLabel.font = .preferredFont(forTextStyle: .caption1)
        subtitleLabel.textColor = AppColor.textSecondary
        subtitleLabel.numberOfLines = 0

        let labels = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        labels.axis = .vertical
        labels.spacing = 2
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        copyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        copyButton.addAction(UIAction { [weak self] _ in self?.copyText() }, for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [iconBox, labels, copyButton])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)

        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 42),
            iconBox.heightAnchor.constraint(equalToConstant: 42),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            row.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16)
        ])
        return card
    }

    private func makeTextCard() -> UIView {
        let card = UIView()
        AppMaterial.raise(card, radius: AppRadius.card)

        let textView = UITextView()
        textView.text = record.text
        textView.font = AppTypography.body
        textView.textColor = AppColor.textPrimary
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.textContainer.lineFragmentPadding = 0
        textView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(textView)

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            textView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
            textView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -6),
            textView.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6)
        ])
        return card
    }

    private func subtitle() -> String {
        let when = record.date.formatted(date: .abbreviated, time: .shortened)
        if record.sent, let counterpart = record.counterpart, !counterpart.isEmpty {
            // 兼容存全地址的记录：显示时一律缩成短子域名。
            let target = environment.stolnk.shortAddress(counterpart)
            return "\(R.Strings.textSentTo.formatted(target)) · \(when)"
        }
        if !record.sent, let fromPhrase = record.fromSenderPhrase() {
            return "\(fromPhrase) · \(when)"
        }
        return when
    }

    private func copyText() {
        UIPasteboard.general.string = record.text
        updateCopyButton(copied: true)
        PaperToast.show(R.Strings.textCopied.localizedString(), in: view)
        HapticManager.notification(.success)

        copyResetTask?.cancel()
        copyResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.updateCopyButton(copied: false)
        }
    }

    private func updateCopyButton(copied: Bool) {
        var configuration = copyButton.configuration
        configuration?.title = copied
            ? R.Strings.textCopied.localizedString()
            : R.Strings.textCopy.localizedString()
        copyButton.configuration = configuration
    }
}
