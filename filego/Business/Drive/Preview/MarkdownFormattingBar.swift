import UIKit

/// Markdown 编辑器的格式工具栏，作为 `UITextView.inputAccessoryView` 挂在键盘上方。
///
/// 8 个动作在窄屏上放不下，所以按钮放在横向滚动容器里，而不是硬挤进一个 `UIToolbar`。
final class MarkdownFormattingBar: UIView {
    private static let barHeight: CGFloat = 48

    var onAction: ((MarkdownTextFormatter.Action) -> Void)?

    private struct Item {
        let action: MarkdownTextFormatter.Action
        let symbol: String
        let label: String
        let identifier: String
    }

    init() {
        // 键盘容器会按键盘宽度拉伸（flexibleWidth）；这里给个非零初始宽度，避免布局前宽度为 0。
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: Self.barHeight))
        backgroundColor = AppColor.surface
        autoresizingMask = [.flexibleWidth]
        accessibilityIdentifier = "markdown.formattingBar"
        configure()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.barHeight)
    }

    private func configure() {
        let separator = UIView()
        separator.backgroundColor = AppColor.separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)

        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        let stackView = UIStackView()
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stackView)

        let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        for item in Self.items {
            let button = UIButton(type: .system)
            button.tintColor = AppColor.textPrimary
            button.setImage(
                UIImage(systemName: item.symbol, withConfiguration: symbolConfiguration),
                for: .normal
            )
            button.accessibilityLabel = item.label
            button.accessibilityIdentifier = "markdown.format.\(item.identifier)"
            button.translatesAutoresizingMaskIntoConstraints = false
            let action = item.action
            button.addAction(UIAction { [weak self] _ in
                self?.onAction?(action)
            }, for: .touchUpInside)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 40),
                button.heightAnchor.constraint(equalToConstant: 40)
            ])
            stackView.addArrangedSubview(button)
        }

        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 8),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -8),
            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stackView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])
    }

    private static var items: [Item] {
        [
            Item(
                action: .bold, symbol: "bold",
                label: R.Strings.previewMarkdownToolbarBold.localizedString(),
                identifier: "bold"),
            Item(
                action: .italic, symbol: "italic",
                label: R.Strings.previewMarkdownToolbarItalic.localizedString(),
                identifier: "italic"),
            Item(
                action: .heading, symbol: "textformat.size",
                label: R.Strings.previewMarkdownToolbarHeading.localizedString(),
                identifier: "heading"),
            Item(
                action: .bulletList, symbol: "list.bullet",
                label: R.Strings.previewMarkdownToolbarBulletList.localizedString(),
                identifier: "bulletList"),
            Item(
                action: .quote, symbol: "text.quote",
                label: R.Strings.previewMarkdownToolbarQuote.localizedString(),
                identifier: "quote"),
            Item(
                action: .inlineCode, symbol: "chevron.left.forwardslash.chevron.right",
                label: R.Strings.previewMarkdownToolbarInlineCode.localizedString(),
                identifier: "inlineCode"),
            Item(
                action: .codeFence, symbol: "curlybraces",
                label: R.Strings.previewMarkdownToolbarCodeFence.localizedString(),
                identifier: "codeFence"),
            Item(
                action: .link, symbol: "link",
                label: R.Strings.previewMarkdownToolbarLink.localizedString(),
                identifier: "link")
        ]
    }
}
