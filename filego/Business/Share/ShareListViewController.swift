import StolnkCore
import UIKit

private nonisolated enum Section: Hashable {
    case summary
    case shares
    case note
}

private nonisolated enum Row: Hashable {
    /// 汇总页 `{name}.stolnk.com/link`，点击直接复制。
    case summary(String)
    /// 带上整条 summary，否则改完路径、暂停或撤回之后这一行不会重绘：diffable 只认
    /// item 本身的相等性，一个只带 id 的行在前后是同一个 item。
    case share(ShareSummary)
    case note
    case empty
    /// 非会员：链接是会员功能，给一个去订阅的入口。
    case memberGate
}

/**
 这台设备发出去的下载链接。对应 Mac 端 `SharesView` 的一级列表。

 收件地址的出向孪生：那边是别人发给你，这边是你发给别人。创建入口不在这里——
 一条链接背后总得有个文件，所以建链接在「文件」里（长按菜单和预览页），这一页
 只管已经存在的那些。创建链接是会员功能：非会员在这里看到的是订阅入口。

 底部固定一条说明：这些链接不是端到端加密的。`docs/wire-format.md` 要求创建页
 披露这件事，而一个月后回来看列表的人未必记得当初那一屏，所以这里也挂着。
 */
@MainActor
final class ShareListViewController: UIViewController {
    private let environment: AppEnvironment
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Row>!

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = R.Strings.shareListTitle.localizedString()
        view.backgroundColor = AppColor.background
        configureCollectionView()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applySnapshot),
            name: .stolnkStateDidChange, object: nil)
        applySnapshot()
        Task { await environment.stolnk.refreshShares() }
    }

    private func configureCollectionView() {
        let configuration = UICollectionLayoutListConfiguration.paperInsetGrouped()
        collectionView = UICollectionView(
            frame: .zero,
            collectionViewLayout: PaperInsetGroupedLayout.make(configuration)
        )
        collectionView.backgroundColor = AppColor.background
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        let registration = UICollectionView.CellRegistration<UICollectionViewListCell, Row> {
            [weak self] cell, _, row in
            self?.configure(cell, for: row)
        }
        dataSource = UICollectionViewDiffableDataSource<Section, Row>(
            collectionView: collectionView
        ) { collectionView, indexPath, row in
            collectionView.dequeueConfiguredReusableCell(
                using: registration, for: indexPath, item: row)
        }
    }

    private func configure(_ cell: UICollectionViewListCell, for row: Row) {
        PaperListCellStyle.apply(to: cell)
        switch row {
        case .summary(let url):
            var content = UIListContentConfiguration.subtitleCell()
            content.applyPaperColors()
            content.image = UIImage(systemName: "link.circle.fill")
            content.imageProperties.tintColor = AppColor.FileTile.folderForeground
            content.text = R.Strings.shareSummaryTitle.localizedString()
            content.textProperties.font = AppTypography.rowName
            content.secondaryText = url.replacingOccurrences(of: "https://", with: "")
            content.secondaryTextProperties.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            content.secondaryTextProperties.color = AppColor.textSecondary
            cell.contentConfiguration = content
            cell.accessories = [.label(text: R.Strings.shareSummaryTapToCopy.localizedString())]

        case .share(let share):
            var content = UIListContentConfiguration.subtitleCell()
            content.applyPaperColors()
            content.text = share.filename
            content.textProperties.font = AppTypography.rowName
            let uploading = environment.stolnk.shareUpload?.shareID == share.shareID
            let state = ShareFormatting.state(of: share, isUploading: uploading)
            content.secondaryText = "\(state.text) · \(ByteFormatting.storage(Int64(share.size)))"
            content.secondaryTextProperties.font = AppTypography.rowMeta
            // 只有需要用户动手的状态才染成警示色——一条正常生效的链接不该看起来像出了事。
            content.secondaryTextProperties.color = state.isWarning
                ? AppColor.danger
                : AppColor.textSecondary
            cell.contentConfiguration = content
            cell.accessories = [.disclosureIndicator()]

        case .note:
            var content = UIListContentConfiguration.cell()
            content.applyPaperColors()
            content.text = R.Strings.shareListNote.localizedString()
            content.textProperties.color = AppColor.textSecondary
            content.textProperties.font = .preferredFont(forTextStyle: .footnote)
            cell.contentConfiguration = content
            cell.accessories = []

        case .memberGate:
            var content = UIListContentConfiguration.subtitleCell()
            content.applyPaperColors()
            content.image = UIImage(systemName: "sparkles")
            content.text = R.Strings.shareMemberOnlyTitle.localizedString()
            content.textProperties.font = AppTypography.rowName
            content.secondaryText = R.Strings.shareMemberOnlyMessage.localizedString()
            content.secondaryTextProperties.color = AppColor.textSecondary
            cell.contentConfiguration = content
            cell.accessories = [.label(text: R.Strings.memberSubscribeShort.localizedString()),
                                .disclosureIndicator()]

        case .empty:
            var content = UIListContentConfiguration.cell()
            content.applyPaperColors()
            content.text = R.Strings.shareListEmpty.localizedString()
            content.textProperties.color = AppColor.textSecondary
            cell.contentConfiguration = content
            cell.accessories = []
        }
    }

    @objc private func applySnapshot() {
        guard dataSource != nil else { return }
        let shares = environment.stolnk.shares
        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        if let summaryURL = environment.stolnk.linksPageURL {
            snapshot.appendSections([.summary])
            snapshot.appendItems([.summary(summaryURL)], toSection: .summary)
        }
        snapshot.appendSections([.shares, .note])
        let member = environment.stolnk.plan?.isPro == true
        var rows = shares.map(Row.share)
        if !member { rows.insert(.memberGate, at: 0) } else if rows.isEmpty { rows = [.empty] }
        snapshot.appendItems(rows, toSection: .shares)
        snapshot.appendItems([.note], toSection: .note)
        dataSource.apply(snapshot, animatingDifferences: false)
    }
}

extension ShareListViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        if case .summary(let url) = dataSource.itemIdentifier(for: indexPath) {
            UIPasteboard.general.string = url
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(.success)
            let alert = UIAlertController(
                title: R.Strings.shareSummaryCopied.localizedString(),
                message: url,
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(
                title: R.Strings.shareSummaryOpenInBrowser.localizedString(),
                style: .default
            ) { _ in
                if let target = URL(string: url) {
                    UIApplication.shared.open(target)
                }
            })
            alert.addAction(UIAlertAction(title: R.Strings.commonOk.localizedString(), style: .cancel))
            present(alert, animated: true)
            return
        }
        if case .memberGate = dataSource.itemIdentifier(for: indexPath) {
            return PlanViewController.present(from: self, environment: environment)
        }
        guard case .share(let share) = dataSource.itemIdentifier(for: indexPath) else { return }
        navigationController?.pushViewController(
            ShareDetailViewController(environment: environment, share: share), animated: true)
    }

    func collectionView(
        _ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath
    ) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .summary, .share, .memberGate: return true
        default: return false
        }
    }

    /// 长按直接给「复制链接」。和收件地址那边一样的理由：复制是这个页面上最高频的
    /// 动作，不该每次都要先进详情。
    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard case .share(let share) = dataSource.itemIdentifier(for: indexPath),
              share.isLive else { return nil }
        // The menu provider and the action below are nested closures; both must
        // capture self the same way, or Swift 6 warns about mismatched ownership.
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [UIAction(
                title: R.Strings.shareCopy.localizedString(),
                image: UIImage(systemName: "doc.on.doc")
            ) { [weak self] _ in
                guard let self else { return }
                UIPasteboard.general.string = share.url
                PaperToast.show(R.Strings.shareCopied.localizedString(), in: self.view)
                HapticManager.notification(.success)
            }])
        }
    }
}
