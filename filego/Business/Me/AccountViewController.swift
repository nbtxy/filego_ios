import StolnkCore
import UIKit

private nonisolated enum AccountSection: Int, Hashable {
    case profile
    case devices
    case actions
}

private nonisolated enum AccountItem: Hashable {
    case email
    case membership
    case device(AccountDevice)
    case emptyDevices
    case signOut
}

/**
 邮箱账号详情页：展示当前登录邮箱、会员状态、该邮箱下关联的所有设备，以及退出登录入口。
 */
@MainActor
final class AccountViewController: UIViewController {
    private let environment: AppEnvironment

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<AccountSection, AccountItem>!
    private var isLoading = false

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = R.Strings.accountTitle.localizedString()
        view.backgroundColor = AppColor.background
        configureCollectionView()
        NotificationCenter.default.addObserver(
            self, selector: #selector(stateDidChange),
            name: .stolnkStateDidChange, object: nil)
        applySnapshot()
        refresh()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    @objc private func stateDidChange() {
        applySnapshot()
    }

    private func refresh() {
        guard !isLoading else { return }
        isLoading = true
        Task {
            defer { isLoading = false }
            _ = try? await environment.stolnk.refreshAccountOverview()
            applySnapshot()
        }
    }

    // MARK: - 视图

    private func configureCollectionView() {
        var configuration = UICollectionLayoutListConfiguration.paperInsetGrouped()
        configuration.headerMode = .supplementary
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

        let cellRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, AccountItem> {
            [weak self] cell, _, item in
            self?.configure(cell, for: item)
        }

        let headerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] headerView, _, indexPath in
            guard let section = self?.dataSource.snapshot().sectionIdentifiers[indexPath.section] else {
                return
            }
            var content = headerView.defaultContentConfiguration()
            switch section {
            case .profile:
                content.text = nil
            case .devices:
                content.text = R.Strings.accountDevicesSection.localizedString()
            case .actions:
                content.text = nil
            }
            content.textProperties.color = AppColor.textSecondary
            headerView.contentConfiguration = content
        }

        dataSource = UICollectionViewDiffableDataSource<AccountSection, AccountItem>(
            collectionView: collectionView
        ) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(
                using: cellRegistration, for: indexPath, item: item)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(
                using: headerRegistration, for: indexPath)
        }
    }

    private func configure(_ cell: UICollectionViewListCell, for item: AccountItem) {
        PaperListCellStyle.apply(to: cell)
        let stolnk = environment.stolnk

        switch item {
        case .email:
            var content = UIListContentConfiguration.valueCell()
            content.applyPaperColors()
            content.image = UIImage(systemName: "envelope.fill")
            content.imageProperties.tintColor = AppColor.FileTile.folderForeground
            content.text = R.Strings.accountEmailRow.localizedString()
            content.secondaryText = stolnk.account?.email ?? R.Strings.accountNotSignedIn.localizedString()
            cell.accessories = []
            cell.contentConfiguration = content

        case .membership:
            var content = UIListContentConfiguration.valueCell()
            content.applyPaperColors()
            content.image = UIImage(systemName: "sparkles")
            content.text = R.Strings.mePlan.localizedString()
            if let plan = stolnk.plan {
                content.secondaryText = plan.isPro
                    ? R.Strings.mePlanPro.localizedString()
                    : R.Strings.mePlanFree.localizedString()
            }
            cell.accessories = [.disclosureIndicator()]
            cell.contentConfiguration = content

        case .device(let device):
            var content = UIListContentConfiguration.subtitleCell()
            content.applyPaperColors()
            content.image = UIImage(systemName: device.isCurrent ? "iphone.radiowaves.left.and.right" : device.symbolName)
            content.imageProperties.tintColor = device.online
                ? AppColor.FileTile.folderForeground
                : AppColor.textSecondary

            if let name = device.name, device.addressActive {
                content.text = name + stolnk.nameSuffix
            } else {
                content.text = R.Strings.accountDeviceNoAddress.localizedString()
            }

            let statusText = device.online
                ? R.Strings.accountDeviceOnline.localizedString()
                : R.Strings.accountDeviceOffline.localizedString()
            let baseStatus: String
            if device.isCurrent {
                baseStatus = R.Strings.accountDeviceCurrentStatus.formatted(statusText)
            } else if device.online {
                baseStatus = statusText
            } else {
                let seen = Self.relativeDateFormatter.localizedString(for: device.lastSeenDate, relativeTo: Date())
                baseStatus = R.Strings.accountDeviceOfflineLastSeen.formatted(statusText, seen)
            }
            let isZh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
            var statusLine = baseStatus
            if !device.isCurrent, let name = device.name,
               environment.stolnk.isOnSameLAN(name: name) {
                statusLine += isZh ? " · 局域网" : " · LAN"
            }
            if let osLabel = device.platformLabel {
                content.secondaryText = "\(osLabel) · \(statusLine)"
            } else {
                content.secondaryText = statusLine
            }
            content.secondaryTextProperties.color = device.online
                ? AppColor.FileTile.folderForeground
                : AppColor.textSecondary
            cell.accessories = []
            cell.contentConfiguration = content

        case .emptyDevices:
            var content = UIListContentConfiguration.cell()
            content.applyPaperColors()
            content.text = R.Strings.accountDevicesEmpty.localizedString()
            content.textProperties.color = AppColor.textSecondary
            cell.accessories = []
            cell.contentConfiguration = content

        case .signOut:
            var content = UIListContentConfiguration.cell()
            content.applyPaperColors()
            content.text = R.Strings.accountSignOut.localizedString()
            content.textProperties.color = AppColor.danger
            content.textProperties.alignment = .center
            cell.accessories = []
            cell.contentConfiguration = content
        }
    }

    private func applySnapshot() {
        guard dataSource != nil else { return }
        var snapshot = NSDiffableDataSourceSnapshot<AccountSection, AccountItem>()
        snapshot.appendSections([.profile, .devices, .actions])
        snapshot.appendItems([.email, .membership], toSection: .profile)

        let devices = environment.stolnk.accountDevices
        if devices.isEmpty {
            snapshot.appendItems([.emptyDevices], toSection: .devices)
        } else {
            snapshot.appendItems(devices.map { .device($0) }, toSection: .devices)
        }
        snapshot.appendItems([.signOut], toSection: .actions)

        let existing = Set(dataSource.snapshot().itemIdentifiers)
        let carried = snapshot.itemIdentifiers.filter(existing.contains)
        if !carried.isEmpty { snapshot.reconfigureItems(carried) }
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    // MARK: - 退出登录

    private func confirmSignOut() {
        let alert = UIAlertController(
            title: R.Strings.accountSignOutTitle.localizedString(),
            message: R.Strings.accountSignOutMessage.localizedString(),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: R.Strings.commonCancel.localizedString(), style: .cancel))
        alert.addAction(UIAlertAction(
            title: R.Strings.accountSignOut.localizedString(), style: .destructive
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                do {
                    try await self.environment.stolnk.logoutAccount()
                    self.navigationController?.popViewController(animated: true)
                } catch {
                    let failure = UIAlertController(
                        title: R.Strings.accountSignOutFailed.localizedString(),
                        message: error.localizedDescription,
                        preferredStyle: .alert)
                    failure.addAction(UIAlertAction(
                        title: R.Strings.commonOk.localizedString(), style: .default))
                    self.present(failure, animated: true)
                }
            }
        })
        present(alert, animated: true)
    }
}

extension AccountViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        switch item {
        case .membership:
            navigationController?.pushViewController(
                PlanViewController(environment: environment), animated: true)
        case .signOut:
            confirmSignOut()
        case .email, .device, .emptyDevices:
            break
        }
    }
}
