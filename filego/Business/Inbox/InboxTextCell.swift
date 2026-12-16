import UIKit

/**
 收件箱「文本」页的宫格卡片。

 文件用 `DriveNodeCell` 的缩略图位表示，文本没有缩略图，能拿来认的只有正文本身——
 所以卡片的正文预览占主角，右下角补一行收到时间。尺寸与文件卡一致（同一个
 `gridItemHeight`），两种页签切换时网格不会跳。
 */
final class InboxTextCell: UICollectionViewCell {
    private let card = MaterialView(surface: .paper, elevation: .card)
    private let iconBox = UIView()
    private let icon = UIImageView()
    private let unreadDot = UIView()
    private let senderLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    private let previewLabel = UILabel()
    private let timeLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        // `MaterialView` 自身禁用了触摸，只当底层纸面背景；所有内容与按钮都挂在 `contentView` 上。
        card.frame = contentView.bounds
        card.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        card.cornerRadius = AppRadius.card
        contentView.addSubview(card)

        // 和 `TextViewController` 的头部同一个橙色文本气泡，让人一眼认出这是文本。
        iconBox.backgroundColor = AppColor.orange.withAlphaComponent(0.14)
        iconBox.layer.cornerRadius = AppRadius.control
        iconBox.layer.cornerCurve = .continuous
        iconBox.translatesAutoresizingMaskIntoConstraints = false

        icon.image = UIImage(systemName: "text.bubble.fill")
        icon.tintColor = AppColor.orange
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon)

        unreadDot.backgroundColor = AppColor.danger
        unreadDot.layer.cornerRadius = 5
        unreadDot.layer.borderWidth = 1.5
        unreadDot.layer.borderColor = AppColor.white.cgColor
        unreadDot.isUserInteractionEnabled = false
        unreadDot.isHidden = true
        unreadDot.translatesAutoresizingMaskIntoConstraints = false

        senderLabel.font = AppTypography.rowMeta
        senderLabel.adjustsFontForContentSizeCategory = true
        senderLabel.textColor = AppColor.textSecondary
        senderLabel.numberOfLines = 1
        senderLabel.lineBreakMode = .byTruncatingTail
        senderLabel.translatesAutoresizingMaskIntoConstraints = false

        moreButton.setImage(
            UIImage(
                systemName: "ellipsis",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            ),
            for: .normal
        )
        moreButton.tintColor = AppColor.textSecondary
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.translatesAutoresizingMaskIntoConstraints = false

        previewLabel.font = .preferredFont(forTextStyle: .subheadline)
        previewLabel.adjustsFontForContentSizeCategory = true
        previewLabel.textColor = AppColor.textPrimary
        previewLabel.numberOfLines = 4
        previewLabel.lineBreakMode = .byTruncatingTail
        // 卡片高度固定：时间必须完整，正文预览可以少显示几行。
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        previewLabel.setContentHuggingPriority(.defaultLow, for: .vertical)
        previewLabel.translatesAutoresizingMaskIntoConstraints = false

        timeLabel.font = AppTypography.rowMeta
        timeLabel.adjustsFontForContentSizeCategory = true
        timeLabel.textColor = AppColor.textSecondary
        timeLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(iconBox)
        contentView.addSubview(unreadDot)
        contentView.addSubview(senderLabel)
        contentView.addSubview(moreButton)
        contentView.addSubview(previewLabel)
        contentView.addSubview(timeLabel)

        NSLayoutConstraint.activate([
            iconBox.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            iconBox.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 14),
            iconBox.widthAnchor.constraint(equalToConstant: 30),
            iconBox.heightAnchor.constraint(equalToConstant: 30),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),

            unreadDot.centerXAnchor.constraint(equalTo: iconBox.trailingAnchor, constant: -1),
            unreadDot.centerYAnchor.constraint(equalTo: iconBox.topAnchor, constant: 1),
            unreadDot.widthAnchor.constraint(equalToConstant: 10),
            unreadDot.heightAnchor.constraint(equalToConstant: 10),

            senderLabel.leadingAnchor.constraint(equalTo: iconBox.trailingAnchor, constant: 8),
            senderLabel.trailingAnchor.constraint(lessThanOrEqualTo: moreButton.leadingAnchor, constant: -2),
            senderLabel.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),

            moreButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -2),
            moreButton.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            moreButton.widthAnchor.constraint(equalToConstant: 44),
            moreButton.heightAnchor.constraint(equalToConstant: 44),

            previewLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            previewLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            previewLabel.topAnchor.constraint(equalTo: iconBox.bottomAnchor, constant: 10),

            timeLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            timeLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            timeLabel.topAnchor.constraint(greaterThanOrEqualTo: previewLabel.bottomAnchor, constant: 8),
            timeLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(with record: TextRecord, menu: UIMenu) {
        let text = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        previewLabel.text = text.isEmpty
            ? R.Strings.historyTextLabel.localizedString()
            : text
        senderLabel.text = record.fromSenderPhrase()
        senderLabel.isHidden = (senderLabel.text == nil)
        timeLabel.text = record.date.formatted(date: .abbreviated, time: .shortened)
        unreadDot.isHidden = record.sent || record.isRead
        moreButton.menu = menu
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        previewLabel.text = nil
        senderLabel.text = nil
        senderLabel.isHidden = true
        timeLabel.text = nil
        unreadDot.isHidden = true
        moreButton.menu = nil
    }
}
