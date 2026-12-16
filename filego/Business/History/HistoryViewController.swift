import StolnkCore
import StolnkLAN
import UIKit

/// 历史页的三类记录。脚本记录明确不在这一刀里。
private nonisolated enum HistoryKind: Hashable {
    case sentFile
    case receivedFile
    case text
}

/// 顶部筛选。文本按方向归入「已发送 / 已接收」，没有脚本筛选项。
private nonisolated enum HistoryFilter: Int, CaseIterable {
    case all
    case sent
    case received
}

/// 一条历史记录。文件行带 `fileURL`（收到的文件才有），文本行带 `textID`。
///
/// `nonisolated`：diffable 的条目类型要跨隔离域使用，理由同 `MeViewController.Row`。
private nonisolated struct HistoryEntry: Hashable, Identifiable {
    let id: String
    let kind: HistoryKind
    let sent: Bool
    let name: String
    let detail: String
    let date: Date
    let size: Int64
    let fileURL: URL?
    let textID: UUID?
}

/**
 只读的传输历史：发出去的文件、收到的文件、发出/收到的文本，混在一条时间线里。

 与 macOS 的 `HistoryWindowView` 对齐，但去掉了脚本记录。文件行能预览就预览；
 iOS 上发出去的记录没有文件路径（`SentRecordItem` 本来就不带），因此只能说明
 「文件不可用」，而不是打开一个空预览。
 */
@MainActor
final class HistoryViewController: UIViewController {
    private let environment: AppEnvironment

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, HistoryEntry>!

    private let filterWrapper = UIView()
    private let filterControl = UISegmentedControl(items: [
        R.Strings.historyFilterAll.localizedString(),
        R.Strings.historyFilterSent.localizedString(),
        R.Strings.historyFilterReceived.localizedString(),
    ])

    private let emptyView = PaperEmptyStateView(
        symbol: "clock.arrow.circlepath",
        title: R.Strings.historyEmpty.localizedString(),
        body: R.Strings.historyEmptyHint.localizedString()
    )
    private let noneMatchView = PaperEmptyStateView(
        symbol: "line.3.horizontal.decrease.circle",
        title: R.Strings.historyNoneMatch.localizedString()
    )

    private var allEntries: [HistoryEntry] = []
    private var filter: HistoryFilter = .all

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = R.Strings.historyTitle.localizedString()
        view.backgroundColor = AppColor.background

        configureFilter()
        configureCollectionView()
        observeChanges()
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    // MARK: - 视图

    private func configureFilter() {
        filterControl.selectedSegmentIndex = 0
        filterControl.selectedSegmentTintColor = AppColor.ink
        filterControl.setTitleTextAttributes(
            [.foregroundColor: AppColor.white, .font: AppTypography.button],
            for: .selected
        )
        filterControl.setTitleTextAttributes(
            [.foregroundColor: AppColor.textPrimary, .font: AppTypography.button],
            for: .normal
        )
        filterControl.addTarget(self, action: #selector(filterChanged), for: .valueChanged)
        filterControl.translatesAutoresizingMaskIntoConstraints = false

        filterWrapper.addSubview(filterControl)
        filterWrapper.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            filterControl.topAnchor.constraint(equalTo: filterWrapper.topAnchor, constant: 8),
            filterControl.leadingAnchor.constraint(equalTo: filterWrapper.leadingAnchor, constant: 20),
            filterControl.trailingAnchor.constraint(equalTo: filterWrapper.trailingAnchor, constant: -20),
            filterControl.bottomAnchor.constraint(equalTo: filterWrapper.bottomAnchor, constant: -4)
        ])
    }

    private func configureCollectionView() {
        let configuration = UICollectionLayoutListConfiguration.paperInsetGrouped()
        collectionView = UICollectionView(
            frame: .zero,
            collectionViewLayout: PaperInsetGroupedLayout.make(configuration)
        )
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false

        let registration = UICollectionView.CellRegistration<UICollectionViewListCell, HistoryEntry> {
            [weak self] cell, _, entry in
            self?.configure(cell, for: entry)
        }
        dataSource = UICollectionViewDiffableDataSource<Int, HistoryEntry>(
            collectionView: collectionView
        ) { collectionView, indexPath, entry in
            collectionView.dequeueConfiguredReusableCell(
                using: registration, for: indexPath, item: entry)
        }

        let container = UIStackView(arrangedSubviews: [filterWrapper, collectionView])
        container.axis = .vertical
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func configure(_ cell: UICollectionViewListCell, for entry: HistoryEntry) {
        PaperListCellStyle.apply(to: cell)
        var content = UIListContentConfiguration.subtitleCell()
        content.applyPaperColors()
        content.text = entry.name
        content.textProperties.numberOfLines = 1
        content.secondaryText = entry.detail
        content.secondaryTextProperties.numberOfLines = 1
        content.image = UIImage(systemName: iconName(entry.kind))
        content.imageProperties.tintColor = iconColor(entry.kind)
        cell.contentConfiguration = content
        cell.accessories = [PaperListCellStyle.disclosure]
    }

    // MARK: - 数据

    private func observeChanges() {
        // 文件、文本、状态快照任一变化都会影响这条混排时间线。
        for name in [
            Notification.Name.stolnkStateDidChange,
            .stolnkTextRecordsDidChange,
            .stolnkDidReceiveText,
            .stolnkDidLandFiles,
        ] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(recordsDidChange), name: name, object: nil)
        }
    }

    @objc private func recordsDidChange() { reload() }

    @objc private func filterChanged() {
        filter = HistoryFilter(rawValue: filterControl.selectedSegmentIndex) ?? .all
        applySnapshot()
    }

    private func reload() {
        allEntries = makeEntries()
        filterWrapper.isHidden = allEntries.isEmpty
        updateBackgroundView()
        applySnapshot()
    }

    private func updateBackgroundView() {
        if allEntries.isEmpty {
            collectionView.backgroundView = emptyView
        } else if visibleEntries.isEmpty {
            collectionView.backgroundView = noneMatchView
        } else {
            collectionView.backgroundView = nil
        }
    }

    private var visibleEntries: [HistoryEntry] {
        switch filter {
        case .all: return allEntries
        case .sent: return allEntries.filter(\.sent)
        case .received: return allEntries.filter { !$0.sent }
        }
    }

    private func applySnapshot() {
        guard dataSource != nil else { return }
        updateBackgroundView()
        var snapshot = NSDiffableDataSourceSnapshot<Int, HistoryEntry>()
        snapshot.appendSections([0])
        snapshot.appendItems(visibleEntries, toSection: 0)
        // 同 `MeViewController`：条目标识不含内容，光 apply 相同标识不会重画旧值。
        let existing = Set(dataSource.snapshot().itemIdentifiers)
        let carried = snapshot.itemIdentifiers.filter(existing.contains)
        if !carried.isEmpty { snapshot.reconfigureItems(carried) }
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// 发出文件、收到文件、文本记录混排，最新的在前。
    private func makeEntries() -> [HistoryEntry] {
        let stolnk = environment.stolnk
        var entries: [HistoryEntry] = []

        for item in stolnk.recentSent {
            let target = stolnk.shortAddress(item.targetAddress)
            var parts: [String] = []
            if !target.isEmpty {
                parts.append(R.Strings.historySentTo.formatted(target))
            }
            if item.size > 0 {
                parts.append(ByteFormatting.storage(Int64(item.size)))
            }
            if !item.transport.isEmpty {
                parts.append("[\(transportLabel(item.transport))]")
            }
            parts.append(timestamp(item.sentAt))
            entries.append(HistoryEntry(
                id: "sent-\(item.id)",
                kind: .sentFile,
                sent: true,
                name: item.filename,
                detail: parts.joined(separator: " · "),
                date: item.sentAt,
                size: Int64(item.size),
                fileURL: item.path.map { URL(fileURLWithPath: $0) },
                textID: nil
            ))
        }

        for file in stolnk.recent {
            var parts: [String] = []
            if let fromPhrase = file.fromSenderPhrase() {
                parts.append(fromPhrase)
            }
            parts.append(ByteFormatting.storage(Int64(file.size)))
            parts.append(timestamp(file.receivedAt))
            entries.append(HistoryEntry(
                id: "received-\(file.id)",
                kind: .receivedFile,
                sent: false,
                name: file.name,
                detail: parts.joined(separator: " · "),
                date: file.receivedAt,
                size: Int64(file.size),
                fileURL: file.fileURL,
                textID: nil
            ))
        }

        for record in stolnk.textRecords {
            var parts = [R.Strings.historyTextLabel.localizedString()]
            if record.sent, let target = record.counterpart, !target.isEmpty {
                parts.append(R.Strings.historySentTo.formatted(stolnk.shortAddress(target)))
            } else if !record.sent, let fromPhrase = record.fromSenderPhrase() {
                parts.append(fromPhrase)
            }
            parts.append(timestamp(record.date))
            let preview = snippet(record.text)
            entries.append(HistoryEntry(
                id: "text-\(record.id.uuidString)",
                kind: .text,
                sent: record.sent,
                name: preview.isEmpty
                    ? R.Strings.historyTextLabel.localizedString() : preview,
                detail: parts.joined(separator: " · "),
                date: record.date,
                size: 0,
                fileURL: nil,
                textID: record.id
            ))
        }

        return entries.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            // 同一秒内的自发送会同时产生发出与收到两条记录：给一个稳定次序，
            // 避免每次刷新顺序都跳。
            return lhs.id > rhs.id
        }
    }

    private func snippet(_ text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 80 ? String(trimmed.prefix(80)) + "…" : trimmed
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private func transportLabel(_ wire: String) -> String {
        switch TransferTransport(wire: wire) {
        case .local: return R.Strings.sendTransportLocal.localizedString()
        case .lan: return R.Strings.sendTransportLan.localizedString()
        case .p2p: return R.Strings.sendTransportP2p.localizedString()
        case .relay: return R.Strings.sendTransportCloud.localizedString()
        }
    }

    private func iconName(_ kind: HistoryKind) -> String {
        switch kind {
        case .sentFile: return "arrow.up.circle.fill"
        case .receivedFile: return "arrow.down.circle.fill"
        case .text: return "text.bubble.fill"
        }
    }

    private func iconColor(_ kind: HistoryKind) -> UIColor {
        switch kind {
        case .sentFile: return AppColor.ink
        case .receivedFile: return AppColor.FileTile.folderForeground
        case .text: return AppColor.orange
        }
    }

    // MARK: - 打开

    private func open(_ entry: HistoryEntry) {
        if let textID = entry.textID {
            guard let record = environment.stolnk.textRecord(id: textID) else {
                showMessage(
                    title: R.Strings.textUnavailable.localizedString(),
                    message: R.Strings.textUnavailable.localizedString())
                return
            }
            navigationController?.pushViewController(
                TextViewController(environment: environment, record: record),
                animated: true)
            return
        }

        // 发出去的文件没有留下路径（`SentRecordItem` 只有名字与目标），
        // 不能像 macOS 那样在 Finder 里定位，只能老实说不可用。
        guard entry.kind != .sentFile, let url = entry.fileURL else {
            showMessage(
                title: R.Strings.historyFileUnavailableTitle.localizedString(),
                message: R.Strings.historyFileUnavailableMessage.localizedString())
            return
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            showMessage(
                title: R.Strings.historyFileUnavailableTitle.localizedString(),
                message: "\(entry.name)\n\(url.path)")
            return
        }

        let node = DriveNode(
            id: url.path,
            parentId: nil,
            kind: .file,
            name: entry.name,
            size: entry.size,
            updatedAt: entry.date
        )
        let file = PreviewTemporaryFile.borrowing(url)
        navigationController?.pushViewController(
            PreviewCoordinator.makeViewController(
                for: node, file: file, environment: environment),
            animated: true)
    }

    private func showMessage(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: R.Strings.commonOk.localizedString(), style: .default))
        present(alert, animated: true)
    }
}

extension HistoryViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let entry = dataSource.itemIdentifier(for: indexPath) else { return }
        open(entry)
    }
}
