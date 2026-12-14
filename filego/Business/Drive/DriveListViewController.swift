import PhotosUI
import StolnkCore
import UIKit
import UniformTypeIdentifiers

@MainActor
final class DriveListViewController: UIViewController {
    let folderId: String
    private let folderName: String
    private let rootId: String
    private let environment: AppEnvironment
    private let router: Router
    private let onShowMe: (() -> Void)?
    private let viewModel: DriveListViewModel
    private let breadcrumbBar = BreadcrumbBar()
    private let emptyView = PaperEmptyStateView(title: R.Strings.driveEmpty.localizedString())
    private let addFolderButton = PaperButton.primary()
    /// 左下角、与 `+` 对称的接收文件夹入口。只在根目录显示。
    private let receivedButton = PaperButton.primary()
    private let receivedBadge = UILabel()
    private let fileActivityIndicator = UIActivityIndicatorView(style: .medium)
    private let activityBackdrop = UIView()
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, String>!
    private var openFileTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var isSearching = false
    private var isSearchLoading = false
    private var searchQuery = ""
    private var searchResults: [DriveNode] = []
    private var hiddenSearchResults: [HiddenItem] = []
    private var isSelecting = false
    private var selectedNodeIDs: Set<String> = []
    private let selectionBar = UIView()
    private let selectionBarSeparator = UIView()
    private let selectionBarStack = UIStackView()
    private let batchMoveButton = UIButton(type: .system)
    private let batchCompressButton = UIButton(type: .system)
    private let batchHideButton = UIButton(type: .system)
    private let batchSaveToPhotosButton = UIButton(type: .system)
    private let batchShareButton = UIButton(type: .system)
    private let batchTrashButton = UIButton(type: .system)
    private lazy var searchBar: UISearchBar = {
        let searchBar = UISearchBar()
        searchBar.delegate = self
        searchBar.placeholder = R.Strings.driveSearchPlaceholder.localizedString()
        searchBar.searchBarStyle = .minimal
        searchBar.showsCancelButton = true
        // 网页 `.search-wrap .input` 的胶囊形状，做成压进纸里的凹槽。
        // 先清掉系统那层圆角灰底，否则它会盖在凹槽上面。
        searchBar.setSearchFieldBackgroundImage(UIImage(), for: .normal)
        let field = searchBar.searchTextField
        field.textColor = AppColor.textPrimary
        AppMaterial.inset(field, radius: 18)
        return searchBar
    }()
    /// 普通目录宫格/列表的偏好。收件箱不读也不写它：那边永远是宫格。
    private var gridPreference: Bool {
        didSet {
            guard !isReceivedFolder else { return }
            environment.keyValueStore.set(gridPreference, forKey: "drive.grid")
        }
    }
    /// 收件箱固定宫格；普通目录听用户的。
    private var isGrid: Bool { isReceivedFolder || gridPreference }
    /// 当前宫格布局是按多宽的窗口算的；窗口尺寸变了要重建（Duo 横竖屏/分屏）。
    private var lastGridWidth: CGFloat = 0

    // MARK: - 收件箱（收到的内容）

    /// 收件箱顶部的页签。文件与文本共用同一个网格，靠它切换数据源。
    private enum InboxTab: Int {
        case files
        case texts
    }

    private var inboxTab: InboxTab = .files {
        didSet { inboxTabControl.selectedSegmentIndex = inboxTab.rawValue }
    }
    private let inboxTabWrapper = UIView()
    private let inboxTabControl = UISegmentedControl(items: [
        R.Strings.tabFiles.localizedString(),
        R.Strings.historyTextLabel.localizedString(),
    ])
    private static let inboxTabBarHeight: CGFloat = 48
    private var textRecordsObserver: (any NSObjectProtocol)?

    /// 只在收件箱的「文本」页签里成立。
    private var isInboxTextMode: Bool { isReceivedFolder && inboxTab == .texts }
    private var inboxTitle: String { R.Strings.driveReceivedContentTitle.localizedString() }

    /// 收件文件夹里每个文件的收到时间。收件时间不在文件系统里（落盘用的是文件自己的
    /// 修改时间），只能从 `StolnkController.recent` 的 `LandedFile.receivedAt` 取。
    /// 键是绝对路径，和 `DriveNode.id` 的相对路径区分开。
    private var inboxReceivedDates: [String: Date] {
        var dates: [String: Date] = [:]
        for file in environment.stolnk.recent {
            dates[file.fileURL.standardizedFileURL.path] = file.receivedAt
        }
        return dates
    }

    private func receivedAt(for node: DriveNode, dates: [String: Date]) -> Date {
        // `recent` 只保留最近的落地记录（也可能被「清空历史」清掉），
        // 查不到就退回文件的修改时间——收到后没被改过的话两者相等。
        dates[environment.drive.url(for: node.id).standardizedFileURL.path] ?? node.updatedAt
    }

    private var visibleNodes: [DriveNode] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isReceivedFolder else {
            return query.isEmpty ? viewModel.nodes : searchResults
        }
        // 虚拟收件箱：从核心的最近落地记录构造（跨根目录与所有子目录），按收到时间倒序。
        var seen = Set<String>()
        var items: [(DriveNode, Date)] = []
        for file in environment.stolnk.recent {
            guard FileManager.default.fileExists(atPath: file.fileURL.path),
                  let id = environment.drive.id(for: file.fileURL),
                  !id.isEmpty,
                  seen.insert(id).inserted,
                  let node = environment.drive.node(at: id) else { continue }
            if !query.isEmpty && !node.name.localizedCaseInsensitiveContains(query) { continue }
            items.append((node, file.receivedAt))
        }
        return items.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.0.name.localizedStandardCompare(rhs.0.name) == .orderedAscending
        }.map(\.0)
    }

    private var selectableNodes: [DriveNode] {
        // 文本页签不参与文件多选：批量操作只对看得见的文件成立。
        guard !isInboxTextMode else { return [] }
        return visibleNodes.filter { !LocalDriveStore.isReceived($0.id) }
    }

    private var selectedNodes: [DriveNode] {
        selectableNodes.filter { selectedNodeIDs.contains($0.id) }
    }

    /// 收件箱「文本」页签里的记录：只显示收到的（`sent == false`），最新的在前。
    private var receivedTextRecords: [TextRecord] {
        environment.stolnk.textRecords
            .filter { !$0.sent }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                // 同一时刻收到的两条记录给一个稳定次序，避免每次刷新顺序都跳。
                return lhs.id.uuidString > rhs.id.uuidString
            }
    }

    private var visibleTextRecords: [TextRecord] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return receivedTextRecords }
        return receivedTextRecords.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    /// 占位的 item id 前缀。节点 id 是相对路径，永远不以 `/` 开头，所以撞不上。
    private static let incomingPrefix = "/incoming/"
    /// 密码匹配出的隐藏文件前缀，仅在搜索态出现。
    private static let hiddenPrefix = "/hidden/"
    /// 收件箱文本记录的 item id 前缀。
    private static let textPrefix = "/text/"

    /// 本文件夹里正在路上的文件。搜索态不显示：搜的是已经在盘上的东西。
    private var visibleIncoming: [IncomingTransfer] {
        guard searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        guard !isInboxTextMode else { return [] }
        if isReceivedFolder {
            return Array(environment.stolnk.incoming.values)
        }
        return environment.stolnk.incoming(in: environment.drive.url(for: folderId))
    }

    /// 占位在前、隐藏匹配项次之、普通节点在后，和 `applySnapshot` 里的顺序一致。
    private var visibleItemIDs: [String] {
        if isInboxTextMode {
            return visibleTextRecords.map { Self.textPrefix + $0.id.uuidString }
        }
        return visibleIncoming.map { Self.incomingPrefix + $0.fileID }
            + hiddenSearchResults.map { Self.hiddenPrefix + $0.storageName }
            + visibleNodes.map(\.id)
    }

    private func textRecord(forItemID id: String) -> TextRecord? {
        guard id.hasPrefix(Self.textPrefix) else { return nil }
        let raw = String(id.dropFirst(Self.textPrefix.count))
        return receivedTextRecords.first { $0.id.uuidString == raw }
    }

    init(
        environment: AppEnvironment,
        router: Router,
        folderId: String,
        folderName: String,
        rootId: String,
        onShowMe: (() -> Void)? = nil
    ) {
        self.environment = environment
        self.router = router
        self.folderId = folderId
        self.folderName = folderName
        self.rootId = rootId
        self.onShowMe = onShowMe
        self.viewModel = DriveListViewModel(
            folderId: folderId,
            drive: environment.drive,
            preferences: environment.keyValueStore
        )
        if LocalDriveStore.isReceived(folderId) {
            // 收件箱永远是宫格，也绝不碰用户的宫格偏好。
            self.gridPreference = true
        } else {
            self.gridPreference =
                environment.keyValueStore.value(forKey: "drive.grid") ?? false
        }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var landedObserver: (any NSObjectProtocol)?
    private var incomingObserver: (any NSObjectProtocol)?
    private var stateObserver: (any NSObjectProtocol)?
    private var expiredObserver: (any NSObjectProtocol)?
    private var workspaceObserver: (any NSObjectProtocol)?

    private var isRoot: Bool { folderId == rootId }
    private var isReceivedFolder: Bool { LocalDriveStore.isReceived(folderId) }

    /// 进过接收文件夹之后落地的文件数。角标的另一半（在途的那一半来自 `incoming(in:)`）。
    private static let unseenKey = "drive.received.unseen"

    deinit {
        openFileTask?.cancel()
        searchTask?.cancel()
        // 基于 block 的观察者以 token 为键，`removeObserver(self)` 摘不掉它。
        if let landedObserver { NotificationCenter.default.removeObserver(landedObserver) }
        if let incomingObserver { NotificationCenter.default.removeObserver(incomingObserver) }
        if let stateObserver { NotificationCenter.default.removeObserver(stateObserver) }
        if let expiredObserver { NotificationCenter.default.removeObserver(expiredObserver) }
        if let workspaceObserver { NotificationCenter.default.removeObserver(workspaceObserver) }
        if let textRecordsObserver {
            NotificationCenter.default.removeObserver(textRecordsObserver)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = isReceivedFolder ? inboxTitle : folderName
        view.backgroundColor = AppColor.background
        configureNavigation()
        configureInboxTabBar()
        configureCollectionView()
        configureBreadcrumbs()
        configureAddFolderButton()
        configureReceivedButton()
        configureSelectionBar()
        configureFileActivityIndicator()
        observeContentSizeCategory()
        observeLandedFiles()
        observeAddress()
        observeTextRecords()
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if isReceivedFolder {
            // 看过了：清掉首页角标里「已落地未查看」的那一半。
            environment.keyValueStore.set(0, forKey: Self.unseenKey)
        }
        updateReceivedBadge()
    }

    /**
     文件是自己落进来的，不是用户放进来的。

     收件盘和普通文件浏览器的区别就在这里：内容会在没人操作的时候变。不监听的话，
     用户盯着一个写着「这个文件夹是空的」的屏幕，而文件其实已经在磁盘上了——
     直到他下拉刷新或者切个目录才看得到。
     */
    private func observeLandedFiles() {
        landedObserver = NotificationCenter.default.addObserver(
            forName: .stolnkDidLandFiles,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isRoot { self.countUnseen(note) }
                self.reload()
                self.updateReceivedBadge()
            }
        }
        /*
         占位的增删和进度。有占位消失时重读磁盘：它多半是刚落地了，真文件要在同一次
         apply 里顶上它的位置，否则中间会空一下。只是进度变了就不碰磁盘。
         */
        incomingObserver = NotificationCenter.default.addObserver(
            forName: .stolnkIncomingDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let shown = Set(self.dataSource.snapshot().itemIdentifiers
                    .filter { $0.hasPrefix(Self.incomingPrefix) })
                let now = Set(self.visibleIncoming.map { Self.incomingPrefix + $0.fileID })
                if shown.isSubset(of: now) { self.applySnapshot() } else { self.reload() }
                self.updateReceivedBadge()
            }
        }
        workspaceObserver = NotificationCenter.default.addObserver(
            forName: .stolnkWorkspaceDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reload()
            }
        }
    }

    /// 只有根目录那一份计数：每个页面都数一遍会重复累加。
    private func countUnseen(_ note: Notification) {
        guard let files = note.userInfo?["files"] as? [LandedFile], !files.isEmpty else { return }
        guard navigationController?.topViewController.map({
            ($0 as? DriveListViewController)?.isReceivedFolder != true
        }) ?? true else { return }
        let previous: Int = environment.keyValueStore.value(forKey: Self.unseenKey) ?? 0
        environment.keyValueStore.set(previous + files.count, forKey: Self.unseenKey)
    }

    /**
     地址变了（改名、到期失效、暂停）时重画导航栏里的地址按钮；根目录还要把
     「地址已到期」告诉用户一次——旧地址当场失效，发出去的链接都断了。
     */
    private func observeAddress() {
        stateObserver = NotificationCenter.default.addObserver(
            forName: .stolnkStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isReceivedFolder, !self.isSearching, !self.isSelecting else { return }
                // 文本记录也会触发 state 通知（`appendTextRecord` 补发的那一发），
                // 文本页签要跟着重画；文件页签只关心导航栏上的地址状态。
                if self.inboxTab == .texts {
                    self.applySnapshot()
                } else {
                    self.configureNavigation()
                }
            }
        }
        guard isRoot else { return }
        expiredObserver = NotificationCenter.default.addObserver(
            forName: .stolnkAddressDidExpire, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let alert = UIAlertController(
                    title: R.Strings.nameStatusExpired.localizedString(),
                    message: R.Strings.nameStatusExpiredDetail.localizedString(),
                    preferredStyle: .alert)
                // 原名已经释放，想继续接收只能重新设置子域名。
                alert.addAction(UIAlertAction(
                    title: R.Strings.nameSetNew.localizedString(), style: .default
                ) { [weak self] _ in
                    guard let self else { return }
                    self.router.push(InboxNameViewController(environment: self.environment))
                })
                alert.addAction(UIAlertAction(
                    title: R.Strings.commonOk.localizedString(), style: .cancel))
                (self.presentedViewController ?? self).present(alert, animated: true)
            }
        }
    }

    /**
     收到/发出的文本有变化时刷新「文本」页签。

     文本不写进收件文件夹，文件系统那套刷新不会带上它；`StolnkController` 在
     `appendTextRecord` 里专门发了这个通知。
     */
    private func observeTextRecords() {
        textRecordsObserver = NotificationCenter.default.addObserver(
            forName: .stolnkTextRecordsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isInboxTextMode else { return }
                self.applySnapshot()
            }
        }
    }

    /// 窗口宽度变了（旋转、Duo 折叠/分屏）：宫格的列数需要重排。
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard isGrid, collectionView != nil else { return }
        let width = view.bounds.width
        guard abs(width - lastGridWidth) > 1 else { return }
        lastGridWidth = width
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
    }

    /// 宫格卡的高度是算出来的常量，字号变了要重算一次，否则名字会被裁掉。
    private func observeContentSizeCategory() {
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (self: Self, _: UITraitCollection) in
            guard self.isGrid else { return }
            self.collectionView.setCollectionViewLayout(self.makeLayout(), animated: false)
        }
    }

    private func configureNavigation() {
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.prompt = nil
        // 导航栏外观统一由 AppAppearance 提供（纸色底 + 滚动后一条 --line 发丝线）。
        // 这里刻意不再逐页覆盖：之前的 transparent 让内容直接从标题下穿过去，
        // 纸色底又没有毛玻璃衬着，滚动时文字会糊成一团。

        if isSelecting {
            navigationItem.hidesBackButton = true
            navigationItem.titleView = nil
            let count = selectedNodeIDs.count
            if isReceivedFolder {
                // 收件箱标题始终是「收到的内容」，多选数量放到 prompt 那一行。
                title = inboxTitle
                navigationItem.prompt = count > 0
                    ? R.Strings.driveSelectedCount.formatted(Int64(count))
                    : R.Strings.driveSelectTitle.localizedString()
            } else {
                title = count > 0
                    ? R.Strings.driveSelectedCount.formatted(Int64(count))
                    : R.Strings.driveSelectTitle.localizedString()
            }
            let allSelected = !selectableNodes.isEmpty && selectedNodeIDs.count == selectableNodes.count
            let selectAllItem = UIBarButtonItem(
                title: (allSelected ? R.Strings.driveDeselectAll : R.Strings.driveSelectAll).localizedString(),
                style: .plain,
                target: self,
                action: #selector(toggleSelectAll)
            )
            selectAllItem.isEnabled = !selectableNodes.isEmpty
            navigationItem.leftBarButtonItem = selectAllItem
            let doneItem = UIBarButtonItem(
                title: R.Strings.commonDone.localizedString(),
                style: .done,
                target: self,
                action: #selector(exitSelectionModeAction)
            )
            // iOS 26 把 `.done` 渲染成 tint 色的实心胶囊，文字必须用白字反色；
            // 较早系统仍是透明导航按钮，保持墨绿字。
            let doneForeground: UIColor = if #available(iOS 26.0, *) { AppColor.white } else { AppColor.ink }
            let doneAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: doneForeground
            ]
            doneItem.tintColor = AppColor.ink
            doneItem.setTitleTextAttributes(doneAttributes, for: .normal)
            doneItem.setTitleTextAttributes(doneAttributes, for: .highlighted)
            navigationItem.rightBarButtonItems = [doneItem]
            return
        }

        title = isReceivedFolder ? inboxTitle : folderName
        if isSearching {
            navigationItem.hidesBackButton = true
            navigationItem.leftBarButtonItem = nil
            navigationItem.rightBarButtonItems = nil
            navigationItem.titleView = searchBar
            return
        }

        navigationItem.hidesBackButton = false
        navigationItem.titleView = nil
        if folderId == rootId {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                image: UIImage(systemName: "person.crop.circle"),
                style: .plain,
                target: self,
                action: #selector(showMe)
            )
            navigationItem.leftBarButtonItem?.accessibilityLabel = R.Strings.tabMe.localizedString()
        } else {
            navigationItem.leftBarButtonItem = nil
        }
        let searchButton = UIBarButtonItem(
            image: UIImage(systemName: "magnifyingglass"),
            style: .plain,
            target: self,
            action: #selector(showSearch)
        )
        searchButton.accessibilityLabel = R.Strings.driveSearch.localizedString()
        var rightItems: [UIBarButtonItem] = []
        if isReceivedFolder {
            // 收件箱没有「视图方式 / 排序」：页签固定宫格、时间倒序。
            // 只把「选择」留下来，批量分享/删除仍然可用。
            if inboxTab == .files, !selectableNodes.isEmpty {
                rightItems.append(inboxSelectButton())
            }
        } else {
            let displayOptionsButton = UIBarButtonItem(
                title: nil,
                image: UIImage(systemName: "slider.horizontal.3"),
                primaryAction: nil,
                menu: displayOptionsMenu()
            )
            displayOptionsButton.accessibilityLabel = R.Strings.driveDisplayOptions.localizedString()
            rightItems.append(displayOptionsButton)
        }
        rightItems.append(searchButton)
        if isReceivedFolder {
            let addressButton = UIBarButtonItem(
                title: nil,
                image: UIImage(systemName: environment.stolnk.inbox?.paused == true
                    ? "pause.circle" : "qrcode"),
                primaryAction: nil,
                menu: addressMenu()
            )
            addressButton.accessibilityLabel = R.Strings.receivedAddress.localizedString()
            rightItems.append(addressButton)
        }
        navigationItem.rightBarButtonItems = rightItems
    }

    /// 收件箱的「选择」入口。其余显示/排序项在这个页面不存在。
    private func inboxSelectButton() -> UIBarButtonItem {
        let select = UIAction(
            title: R.Strings.driveSelect.localizedString(),
            image: UIImage(systemName: "checkmark.circle")
        ) { [weak self] _ in self?.enterSelectionMode(initialID: nil) }
        let item = UIBarButtonItem(
            image: UIImage(systemName: "checkmark.circle"),
            primaryAction: nil,
            menu: UIMenu(children: [select])
        )
        item.accessibilityLabel = R.Strings.driveSelect.localizedString()
        return item
    }

    // MARK: - 收件箱页签

    /// 收件箱顶部固定的「文件 / 文本」页签。放在导航栏下面，不随内容滚动。
    private func configureInboxTabBar() {
        guard isReceivedFolder else { return }

        inboxTabControl.selectedSegmentIndex = inboxTab.rawValue
        inboxTabControl.selectedSegmentTintColor = AppColor.ink
        inboxTabControl.setTitleTextAttributes(
            [.foregroundColor: AppColor.white, .font: AppTypography.button],
            for: .selected
        )
        inboxTabControl.setTitleTextAttributes(
            [.foregroundColor: AppColor.textPrimary, .font: AppTypography.button],
            for: .normal
        )
        inboxTabControl.addTarget(self, action: #selector(inboxTabChanged), for: .valueChanged)
        inboxTabControl.translatesAutoresizingMaskIntoConstraints = false
        inboxTabControl.accessibilityLabel = inboxTitle

        inboxTabWrapper.backgroundColor = AppColor.background
        inboxTabWrapper.translatesAutoresizingMaskIntoConstraints = false
        inboxTabWrapper.addSubview(inboxTabControl)
        view.addSubview(inboxTabWrapper)

        NSLayoutConstraint.activate([
            inboxTabWrapper.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            inboxTabWrapper.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            inboxTabWrapper.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            inboxTabWrapper.heightAnchor.constraint(equalToConstant: Self.inboxTabBarHeight),
            inboxTabControl.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            inboxTabControl.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            inboxTabControl.centerYAnchor.constraint(equalTo: inboxTabWrapper.centerYAnchor)
        ])
        updateSearchPlaceholder()
    }

    @objc private func inboxTabChanged() {
        guard isReceivedFolder,
              let tab = InboxTab(rawValue: inboxTabControl.selectedSegmentIndex),
              tab != inboxTab else { return }

        if isSelecting { exitSelectionMode() }
        inboxTab = tab
        updateSearchPlaceholder()
        HapticManager.selection()

        // 上一个页签的搜索命中不能带到另一个页签里；还停在搜索态就按新页签重跑。
        searchResults = []
        hiddenSearchResults = []
        isSearchLoading = false
        if isSearching {
            scheduleSearch(for: searchBar.text ?? "")
        }
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
        applySnapshot()
    }

    private func updateSearchPlaceholder() {
        searchBar.placeholder = isInboxTextMode
            ? R.Strings.driveReceivedSearchTextPlaceholder.localizedString()
            : R.Strings.driveSearchPlaceholder.localizedString()
    }

    /**
     接收文件夹导航栏上的「地址」菜单：标题就是 `<name>.stolnk.com`，下面是复制、分享、
     二维码，最后一项进收件设置（暂停、发件人看到的名字、子域名）。
     */
    private func addressMenu() -> UIMenu {
        let stolnk = environment.stolnk
        guard let inbox = stolnk.inbox else {
            return UIMenu(title: R.Strings.receivedAddressUnavailable.localizedString(), children: [
                UIAction(
                    title: R.Strings.receivedSettings.localizedString(),
                    image: UIImage(systemName: "gearshape")
                ) { [weak self] _ in self?.openReceiveSettings() }
            ])
        }
        var title = inbox.url
        if inbox.paused { title += "\n" + R.Strings.receivedPaused.localizedString() }
        return UIMenu(title: title, children: [
            UIMenu(options: .displayInline, children: [
                UIAction(
                    title: R.Strings.driveImportCopyAddress.localizedString(),
                    image: UIImage(systemName: "doc.on.doc")
                ) { [weak self] _ in
                    guard let self else { return }
                    UIPasteboard.general.string = inbox.url
                    PaperToast.show(R.Strings.inboxCopied.localizedString(), in: self.view)
                    HapticManager.notification(.success)
                },
                UIAction(
                    title: R.Strings.driveImportShareAddress.localizedString(),
                    image: UIImage(systemName: "square.and.arrow.up")
                ) { [weak self] _ in
                    guard let url = URL(string: inbox.url) else { return }
                    self?.shareImportAddress(url)
                },
                UIAction(
                    title: R.Strings.inboxQr.localizedString(),
                    image: UIImage(systemName: "qrcode")
                ) { [weak self] _ in self?.showAddressQRCode(inbox) }
            ]),
            UIAction(
                title: R.Strings.receivedSettings.localizedString(),
                image: UIImage(systemName: "gearshape")
            ) { [weak self] _ in self?.openReceiveSettings() }
        ])
    }

    private func showAddressQRCode(_ inbox: InboxSummary) {
        guard let image = QRCode.image(for: inbox.url) else { return }
        present(InboxQRViewController(image: image, address: inbox.url), animated: true)
    }

    private func openReceiveSettings() {
        router.push(InboxDetailViewController(environment: environment))
    }

    private func displayOptionsMenu() -> UIMenu {
        let viewActions = [
            UIAction(
                title: R.Strings.driveViewList.localizedString(),
                image: UIImage(systemName: "list.bullet"),
                state: isGrid ? .off : .on
            ) { [weak self] _ in self?.changeLayout(isGrid: false) },
            UIAction(
                title: R.Strings.driveViewGrid.localizedString(),
                image: UIImage(systemName: "square.grid.2x2"),
                state: isGrid ? .on : .off
            ) { [weak self] _ in self?.changeLayout(isGrid: true) }
        ]

        let choices: [(NodeSort, String)] = [
            (.name, R.Strings.driveSortName.localizedString()),
            (.updated, R.Strings.driveSortDate.localizedString()),
            (.size, R.Strings.driveSortSize.localizedString())
        ]
        let sortActions = choices.map { sort, title in
            UIAction(title: title, state: viewModel.sort == sort ? .on : .off) { [weak self] _ in
                self?.changeSort(sort)
            }
        }

        let orderActions = [
            UIAction(
                title: R.Strings.driveOrderAscending.localizedString(),
                image: UIImage(systemName: "arrow.up"),
                state: viewModel.order == .ascending ? .on : .off
            ) { [weak self] _ in self?.changeOrder(.ascending) },
            UIAction(
                title: R.Strings.driveOrderDescending.localizedString(),
                image: UIImage(systemName: "arrow.down"),
                state: viewModel.order == .descending ? .on : .off
            ) { [weak self] _ in self?.changeOrder(.descending) }
        ]

        var sections: [UIMenuElement] = []
        if !selectableNodes.isEmpty {
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(
                    title: R.Strings.driveSelect.localizedString(),
                    image: UIImage(systemName: "checkmark.circle")
                ) { [weak self] _ in self?.enterSelectionMode(initialID: nil) }
            ]))
        }
        sections.append(contentsOf: [
            UIMenu(
                title: R.Strings.driveView.localizedString(),
                options: .displayInline,
                children: viewActions
            ),
            UIMenu(
                title: R.Strings.driveSort.localizedString(),
                options: .displayInline,
                children: sortActions
            ),
            UIMenu(
                title: R.Strings.driveOrder.localizedString(),
                options: .displayInline,
                children: orderActions
            )
        ])
        return UIMenu(children: sections)
    }

    private func configureBreadcrumbs() {
        // 收件箱顶部让给页签；它只有一层，返回按钮就够导航了。
        let showsBreadcrumbs = folderId != rootId && !isReceivedFolder
        breadcrumbBar.isHidden = !showsBreadcrumbs
        breadcrumbBar.translatesAutoresizingMaskIntoConstraints = false
        breadcrumbBar.onSelect = { [weak self] node in self?.openBreadcrumb(node) }
        view.addSubview(breadcrumbBar)
        NSLayoutConstraint.activate([
            breadcrumbBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            breadcrumbBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            breadcrumbBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            breadcrumbBar.heightAnchor.constraint(equalToConstant: showsBreadcrumbs ? 36 : 0)
        ])
    }

    private func configureCollectionView() {
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
        collectionView.backgroundColor = AppColor.background
        collectionView.alwaysBounceVertical = true
        collectionView.contentInset.bottom = 88
        collectionView.verticalScrollIndicatorInsets.bottom = 88
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.register(DriveNodeCell.self, forCellWithReuseIdentifier: "node")
        collectionView.register(InboxTextCell.self, forCellWithReuseIdentifier: "text")
        collectionView.refreshControl = UIRefreshControl()
        collectionView.refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.4
        collectionView.addGestureRecognizer(longPress)
        view.addSubview(collectionView)
        // 收件箱顶部的页签占一条固定高度的带子；普通目录则是面包屑（36）或根目录（0）。
        let topInset: CGFloat
        if isReceivedFolder {
            topInset = Self.inboxTabBarHeight
        } else {
            topInset = folderId == rootId ? 0 : 36
        }
        let topConstraint = collectionView.topAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.topAnchor,
            constant: topInset
        )
        NSLayoutConstraint.activate([
            // 左右跟着安全区，而不是整个 view。Duo 折叠时状态栏在右侧，横屏时
            // 也可能有侧边安全区；贴着 view 会让每行最右边的「更多」按钮钻到状态栏
            // 或刘海底下，既看不见也不好点。
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            topConstraint,
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        collectionView.backgroundView = emptyView
        lastGridWidth = view.bounds.width

        dataSource = UICollectionViewDiffableDataSource<String, String>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, id in
            guard let self else { return nil }
            let ids = visibleItemIDs
            if id.hasPrefix(Self.textPrefix) {
                guard let record = textRecord(forItemID: id),
                      let cell = collectionView.dequeueReusableCell(
                        withReuseIdentifier: "text", for: indexPath
                      ) as? InboxTextCell else { return nil }
                cell.configure(with: record)
                return cell
            }
            if id.hasPrefix(Self.incomingPrefix) {
                let fileID = String(id.dropFirst(Self.incomingPrefix.count))
                guard let transfer = visibleIncoming.first(where: { $0.fileID == fileID }),
                      let cell = collectionView.dequeueReusableCell(
                        withReuseIdentifier: "node", for: indexPath
                      ) as? DriveNodeCell else { return nil }
                cell.configure(
                    incoming: transfer,
                    grid: isGrid,
                    isFirst: id == ids.first,
                    isLast: id == ids.last,
                    onCancel: { [weak self] in
                        guard let self else { return }
                        HapticManager.impact(.light)
                        Task { await self.environment.stolnk.cancelIncoming(transfer.fileID) }
                    }
                )
                return cell
            }
            if id.hasPrefix(Self.hiddenPrefix) {
                let storageName = String(id.dropFirst(Self.hiddenPrefix.count))
                guard let item = hiddenSearchResults.first(where: { $0.storageName == storageName }),
                      let cell = collectionView.dequeueReusableCell(
                        withReuseIdentifier: "node", for: indexPath
                      ) as? DriveNodeCell else { return nil }
                cell.configure(
                    with: item.displayNode,
                    menu: hiddenActions(for: item),
                    grid: isGrid,
                    isFirst: id == ids.first,
                    isLast: id == ids.last,
                    isSelecting: false,
                    isSelected: false,
                    isHiddenItem: true
                )
                return cell
            }
            guard let node = visibleNodes.first(where: { $0.id == id }),
                  let cell = collectionView.dequeueReusableCell(
                    withReuseIdentifier: "node", for: indexPath
                  ) as? DriveNodeCell else { return nil }
            let selectable = !LocalDriveStore.isReceived(node.id)
            cell.configure(
                with: node,
                menu: actions(for: node),
                grid: isGrid,
                isFirst: id == ids.first,
                isLast: id == ids.last,
                isSelecting: isSelecting && selectable,
                isSelected: isSelecting && selectedNodeIDs.contains(node.id)
            )
            return cell
        }
    }

    private func configureAddFolderButton() {
        var configuration = addFolderButton.configuration ?? .plain()
        configuration.contentInsets = .zero
        configuration.image = UIImage(
            systemName: "plus",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        )
        // 与网页 `.seg button.active` / `.nav-item.active` 同一套：墨绿底 + 柠檬绿图形，
        // 底是 `PaperButton.primary` 那张凸起的墨绿渐变。
        configuration.baseForegroundColor = AppColor.lime
        addFolderButton.configuration = configuration
        addFolderButton.cornerRadius = AppRadius.capsule
        addFolderButton.accessibilityLabel = R.Strings.driveAdd.localizedString()
        addFolderButton.menu = UIMenu(children: [
            UIMenu(options: .displayInline, children: [
                UIAction(
                    title: R.Strings.driveNewFolder.localizedString(),
                    image: UIImage(systemName: "folder.badge.plus")
                ) { [weak self] _ in self?.addFolder() }
            ]),
            UIMenu(options: .displayInline, children: [
                UIAction(
                    title: R.Strings.driveImportPhoto.localizedString(),
                    image: UIImage(systemName: "photo")
                ) { [weak self] _ in self?.openPhotos() },
                UIAction(
                    title: R.Strings.driveImportFile.localizedString(),
                    image: UIImage(systemName: "doc")
                ) { [weak self] _ in self?.openFileImporter() }
            ])
        ])
        addFolderButton.showsMenuAsPrimaryAction = true
        // 接收文件夹只收对方发来的文件，没有“新建/导入”这件事，右下角的 + 不出现。
        addFolderButton.isHidden = isReceivedFolder
        addFolderButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(addFolderButton)

        NSLayoutConstraint.activate([
            addFolderButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            addFolderButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            addFolderButton.widthAnchor.constraint(equalToConstant: 56),
            addFolderButton.heightAnchor.constraint(equalToConstant: 56)
        ])
    }

    /**
     左下角的接收文件夹入口，和右下角的 `+` 镜像：同一个 `PaperButton.primary()`、同样
     56×56 的胶囊、同样离安全区 20。只在根目录出现；搜索时和 `+` 一起收起。
     */
    private func configureReceivedButton() {
        var configuration = receivedButton.configuration ?? .plain()
        configuration.contentInsets = .zero
        configuration.image = UIImage(
            systemName: "tray.and.arrow.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        )
        configuration.baseForegroundColor = AppColor.lime
        receivedButton.configuration = configuration
        receivedButton.cornerRadius = AppRadius.capsule
        receivedButton.accessibilityLabel = R.Strings.driveReceivedTitle.localizedString()
        receivedButton.addAction(UIAction { [weak self] _ in self?.openReceived() }, for: .touchUpInside)
        receivedButton.translatesAutoresizingMaskIntoConstraints = false
        receivedButton.isHidden = !isRoot
        view.addSubview(receivedButton)

        receivedBadge.font = .systemFont(ofSize: 12, weight: .bold)
        receivedBadge.textColor = AppColor.white
        receivedBadge.backgroundColor = AppColor.danger
        receivedBadge.textAlignment = .center
        receivedBadge.layer.cornerRadius = 10
        receivedBadge.layer.masksToBounds = true
        receivedBadge.isHidden = true
        receivedBadge.isUserInteractionEnabled = false
        receivedBadge.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(receivedBadge)

        NSLayoutConstraint.activate([
            receivedButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            receivedButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            receivedButton.widthAnchor.constraint(equalToConstant: 56),
            receivedButton.heightAnchor.constraint(equalToConstant: 56),
            receivedBadge.centerXAnchor.constraint(equalTo: receivedButton.trailingAnchor, constant: -6),
            receivedBadge.centerYAnchor.constraint(equalTo: receivedButton.topAnchor, constant: 6),
            receivedBadge.heightAnchor.constraint(equalToConstant: 20),
            receivedBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 20)
        ])
    }

    /// 在途的 + 落地后还没看过的。
    private func updateReceivedBadge() {
        guard isRoot else { return }
        let inFlight = environment.stolnk.incoming.count
        let unseen: Int = environment.keyValueStore.value(forKey: Self.unseenKey) ?? 0
        let total = inFlight + unseen
        receivedBadge.text = total > 99 ? "99+" : " \(total) "
        receivedBadge.isHidden = total == 0 || receivedButton.isHidden
        receivedButton.accessibilityValue = total > 0 ? String(total) : nil
    }

    private func openReceived() {
        router.push(DriveListViewController(
            environment: environment,
            router: router,
            folderId: LocalDriveStore.receivedID,
            folderName: R.Strings.driveReceivedTitle.localizedString(),
            rootId: rootId,
            onShowMe: onShowMe
        ))
    }

    // MARK: - 多选操作栏

    private func configureSelectionBar() {
        selectionBar.backgroundColor = AppColor.surface
        selectionBar.isHidden = true
        selectionBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(selectionBar)

        selectionBarSeparator.backgroundColor = AppColor.line
        selectionBarSeparator.translatesAutoresizingMaskIntoConstraints = false
        selectionBar.addSubview(selectionBarSeparator)

        configureSelectionBarButton(
            batchMoveButton,
            title: R.Strings.driveMove.localizedString(),
            symbol: "folder",
            tint: AppColor.ink
        ) { [weak self] in self?.batchMove() }

        configureSelectionBarButton(
            batchCompressButton,
            title: R.Strings.driveCompress.localizedString(),
            symbol: "doc.zipper",
            tint: AppColor.ink
        ) { [weak self] in self?.batchCompress() }

        configureSelectionBarButton(
            batchHideButton,
            title: R.Strings.driveHide.localizedString(),
            symbol: "eye.slash",
            tint: AppColor.ink
        ) { [weak self] in self?.batchHide() }

        configureSelectionBarButton(
            batchSaveToPhotosButton,
            title: R.Strings.driveSaveToPhotos.localizedString(),
            symbol: "square.and.arrow.down",
            tint: AppColor.ink
        ) { [weak self] in self?.batchSaveToPhotos() }

        configureSelectionBarButton(
            batchShareButton,
            title: R.Strings.driveShare.localizedString(),
            symbol: "square.and.arrow.up",
            tint: AppColor.ink
        ) { [weak self] in self?.batchShare() }

        configureSelectionBarButton(
            batchTrashButton,
            title: R.Strings.driveTrash.localizedString(),
            symbol: "trash",
            tint: AppColor.danger
        ) { [weak self] in self?.batchTrash() }

        selectionBarStack.axis = .horizontal
        selectionBarStack.distribution = .fillEqually
        selectionBarStack.alignment = .center
        selectionBarStack.translatesAutoresizingMaskIntoConstraints = false
        for button in [batchMoveButton, batchCompressButton, batchHideButton, batchSaveToPhotosButton, batchShareButton, batchTrashButton] {
            selectionBarStack.addArrangedSubview(button)
        }
        selectionBar.addSubview(selectionBarStack)

        NSLayoutConstraint.activate([
            selectionBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            selectionBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            selectionBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            selectionBarSeparator.topAnchor.constraint(equalTo: selectionBar.topAnchor),
            selectionBarSeparator.leadingAnchor.constraint(equalTo: selectionBar.leadingAnchor),
            selectionBarSeparator.trailingAnchor.constraint(equalTo: selectionBar.trailingAnchor),
            selectionBarSeparator.heightAnchor.constraint(equalToConstant: 0.5),

            selectionBarStack.topAnchor.constraint(equalTo: selectionBar.topAnchor, constant: 8),
            selectionBarStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            selectionBarStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            selectionBarStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            selectionBarStack.heightAnchor.constraint(greaterThanOrEqualToConstant: 48)
        ])
    }

    private func configureSelectionBarButton(
        _ button: UIButton,
        title: String,
        symbol: String,
        tint: UIColor,
        action: @escaping () -> Void
    ) {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        )
        config.title = title
        config.imagePlacement = .top
        config.imagePadding = 4
        config.baseForegroundColor = tint
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2)
        config.titleLineBreakMode = .byTruncatingTail
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 11, weight: .medium)
            return outgoing
        }
        button.configuration = config
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !isSelecting, !isInboxTextMode else { return }
        let point = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let id = dataSource.itemIdentifier(for: indexPath),
              !id.hasPrefix(Self.incomingPrefix),
              !id.hasPrefix(Self.hiddenPrefix),
              !id.hasPrefix(Self.textPrefix),
              let node = visibleNodes.first(where: { $0.id == id }),
              !LocalDriveStore.isReceived(node.id) else { return }
        HapticManager.impact(.medium)
        enterSelectionMode(initialID: node.id)
    }

    private func enterSelectionMode(initialID: String?) {
        guard !isSelecting else { return }
        isSelecting = true
        selectedNodeIDs = initialID.map { [$0] } ?? []
        if isSearching {
            searchBar.resignFirstResponder()
        }
        addFolderButton.isHidden = true
        receivedButton.isHidden = true
        receivedBadge.isHidden = true
        selectionBar.isHidden = false
        selectionBar.alpha = 0
        selectionBar.transform = CGAffineTransform(translationX: 0, y: 24)
        UIView.animate(withDuration: 0.22) {
            self.selectionBar.alpha = 1
            self.selectionBar.transform = .identity
        }
        configureNavigation()
        updateSelectionBar()
        applySnapshot()
    }

    @objc private func exitSelectionModeAction() {
        exitSelectionMode()
    }

    private func exitSelectionMode() {
        guard isSelecting else { return }
        isSelecting = false
        selectedNodeIDs.removeAll()
        addFolderButton.isHidden = isSearching || isReceivedFolder
        receivedButton.isHidden = isSearching || !isRoot
        updateReceivedBadge()
        UIView.animate(withDuration: 0.18, animations: {
            self.selectionBar.alpha = 0
            self.selectionBar.transform = CGAffineTransform(translationX: 0, y: 24)
        }, completion: { _ in
            if !self.isSelecting {
                self.selectionBar.isHidden = true
                self.selectionBar.transform = .identity
            }
        })
        configureNavigation()
        applySnapshot()
    }

    @objc private func toggleSelectAll() {
        let allIDs = Set(selectableNodes.map(\.id))
        if !allIDs.isEmpty && selectedNodeIDs == allIDs {
            selectedNodeIDs.removeAll()
        } else {
            selectedNodeIDs = allIDs
        }
        HapticManager.selection()
        configureNavigation()
        updateSelectionBar()
        applySnapshot()
    }

    private func updateSelectionBar() {
        let nodes = selectedNodes
        let hasSelection = !nodes.isEmpty
        let canShare = hasSelection && nodes.allSatisfy { !$0.isFolder }
        let canSaveToPhotos = hasSelection && !savablePhotoItems(from: nodes).isEmpty
        batchMoveButton.isEnabled = hasSelection
        batchCompressButton.isEnabled = hasSelection
        batchHideButton.isEnabled = hasSelection
        batchSaveToPhotosButton.isEnabled = canSaveToPhotos
        batchShareButton.isEnabled = canShare
        batchTrashButton.isEnabled = hasSelection
    }

    private func savablePhotoItems(from nodes: [DriveNode]) -> [(url: URL, kind: PhotoLibrarySaver.MediaKind)] {
        nodes.compactMap { node in
            guard !node.isFolder,
                  let mediaKind = PhotoLibrarySaver.MediaKind(fileKind: FileKind(fileName: node.name)) else {
                return nil
            }
            return (url: viewModel.fileURL(for: node), kind: mediaKind)
        }
    }

    private func batchSaveToPhotos() {
        let items = savablePhotoItems(from: selectedNodes)
        guard !items.isEmpty else { return }
        batchSaveToPhotosButton.isEnabled = false
        PhotoLibrarySaver.save(items: items, from: self) { [weak self] savedCount in
            guard let self else { return }
            if savedCount > 0 {
                self.exitSelectionMode()
            } else {
                self.updateSelectionBar()
            }
        }
    }

    private func batchMove() {
        let nodes = selectedNodes
        guard !nodes.isEmpty else { return }
        pickFolder(for: nodes)
    }

    private func batchHide() {
        let nodes = selectedNodes
        guard !nodes.isEmpty else { return }
        promptHide(for: nodes)
    }

    private func batchCompress() {
        let nodes = selectedNodes
        guard !nodes.isEmpty else { return }
        runArchiveOperation { [weak self] in
            guard let self else { return }
            let archive = try await self.viewModel.compress(nodes, in: self.folderId)
            if !self.searchQuery.isEmpty {
                self.searchResults = (try? await self.viewModel.searchRecursively(query: self.searchQuery)) ?? []
            }
            HapticManager.notification(.success)
            self.exitSelectionMode()
            self.presentToast(R.Strings.driveArchiveCompressed.formatted(archive.name))
        }
    }

    private func batchShare() {
        let nodes = selectedNodes.filter { !$0.isFolder }
        guard !nodes.isEmpty else { return }
        let isZh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let sheet = UIAlertController(
            title: isZh ? "分享文件" : "Share Files", message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(
            title: isZh ? "创建 Stolnk 链接" : "Create Stolnk Links", style: .default
        ) { [weak self] _ in
            guard let self else { return }
            let files = nodes.map {
                BatchShareViewController.File(
                    url: self.viewModel.fileURL(for: $0),
                    filename: $0.name,
                    size: $0.size)
            }
            ShareLauncher.startBatch(from: self, environment: self.environment, files: files)
        })
        sheet.addAction(UIAlertAction(
            title: isZh ? "系统分享" : "System Share", style: .default
        ) { [weak self] _ in
            guard let self else { return }
            let urls = nodes.map { self.viewModel.fileURL(for: $0) }
            let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
            if let popover = controller.popoverPresentationController {
                popover.sourceView = self.batchShareButton
                popover.sourceRect = self.batchShareButton.bounds
            }
            self.present(controller, animated: true)
        })
        sheet.addAction(UIAlertAction(title: R.Strings.commonCancel.localizedString(), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = batchShareButton
            popover.sourceRect = batchShareButton.bounds
        }
        present(sheet, animated: true)
    }

    private func batchTrash() {
        let nodes = selectedNodes
        guard !nodes.isEmpty else { return }
        Task {
            do {
                try await viewModel.moveToTrash(nodes)
                HapticManager.notification(.success)
                exitSelectionMode()
            } catch {
                showError(error)
                applySnapshot()
            }
        }
    }

    private func configureFileActivityIndicator() {
        // 凸起白卡，浮在内容上，与 Toast 同一档高度。
        AppMaterial.raise(activityBackdrop, radius: AppRadius.tile, elevation: .floating)
        activityBackdrop.isHidden = true
        activityBackdrop.translatesAutoresizingMaskIntoConstraints = false

        fileActivityIndicator.hidesWhenStopped = true
        fileActivityIndicator.color = AppColor.muted
        fileActivityIndicator.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(activityBackdrop)
        activityBackdrop.addSubview(fileActivityIndicator)
        NSLayoutConstraint.activate([
            activityBackdrop.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            activityBackdrop.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            activityBackdrop.widthAnchor.constraint(equalToConstant: 52),
            activityBackdrop.heightAnchor.constraint(equalToConstant: 52),
            fileActivityIndicator.centerXAnchor.constraint(equalTo: activityBackdrop.centerXAnchor),
            fileActivityIndicator.centerYAnchor.constraint(equalTo: activityBackdrop.centerYAnchor)
        ])
    }

    /// 打开文件时的转圈。卡片跟着指示器一起显隐，否则会留一张空白卡在屏幕中间。
    private func setFileActivity(_ running: Bool) {
        activityBackdrop.isHidden = !running
        running ? fileActivityIndicator.startAnimating() : fileActivityIndicator.stopAnimating()
    }

    /// 网格卡的高度。网页 `.card` 是 14 内边距 + 104 的缩略图位 + 两行名字 + meta。
    ///
    /// 跟着字号一起长：卡片是固定高度，不放大的话超大字号下名字会被从中间裁掉。
    /// 封顶 1.8 倍，否则辅助功能字号下一屏放不下一张卡。
    private var gridItemHeight: CGFloat {
        let scaled = UIFontMetrics(forTextStyle: .subheadline).scaledValue(
            for: 188, compatibleWith: traitCollection
        )
        return min(scaled, 188 * 1.8)
    }

    private func makeLayout() -> UICollectionViewLayout {
        if isGrid {
            // 普通 iPhone 两列；Duo 横屏/宽窗口三列，卡片才不会被拉得太宽。
            let columns = view.bounds.width >= 620 ? 3 : 2
            let height = gridItemHeight
            let item = NSCollectionLayoutItem(layoutSize: .init(
                widthDimension: .fractionalWidth(1 / CGFloat(columns)),
                heightDimension: .absolute(height)
            ))
            // 网页 `.grid` 的 gap 是 14，两侧各摊一半。
            item.contentInsets = .init(top: 7, leading: 7, bottom: 7, trailing: 7)
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)),
                subitems: Array(repeating: item, count: columns)
            )
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = .init(top: 7, leading: 9, bottom: 16, trailing: 9)
            return UICollectionViewCompositionalLayout(section: section)
        }

        // 网页 `.rows`：整段套一张白卡。子文件夹上面已经有一条面包屑隔开导航栏，只留一点缝。
        return PaperSectionBackgroundView.makeListLayout(
            topInset: folderId == rootId ? 16 : 4
        ) { [weak self] _ in
            self?.visibleItemIDs.count ?? 0
        }
    }

    /// 收件箱的两个页签各有一句「还没收到东西」，普通目录沿用原来的空态。
    private func updateEmptyState() {
        if isInboxTextMode {
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emptyView.update(
                    symbol: "text.bubble",
                    title: R.Strings.driveReceivedTextsEmpty.localizedString(),
                    body: R.Strings.driveReceivedTextsEmptyHint.localizedString()
                )
            } else {
                emptyView.update(
                    symbol: "magnifyingglass",
                    title: R.Strings.driveSearchEmpty.localizedString()
                )
            }
            return
        }
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            emptyView.update(
                symbol: "magnifyingglass",
                title: R.Strings.driveSearchEmpty.localizedString()
            )
            return
        }
        if isReceivedFolder {
            emptyView.update(
                symbol: "tray",
                title: R.Strings.driveReceivedFilesEmpty.localizedString(),
                body: R.Strings.driveReceivedFilesEmptyHint.localizedString()
            )
        } else {
            emptyView.update(symbol: "folder", title: R.Strings.driveEmpty.localizedString())
        }
    }

    private func applySnapshot() {
        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        snapshot.appendSections(["main"])
        let ids = visibleItemIDs
        snapshot.appendItems(ids)
        // id 不变但内容变了（改名后大小/时间刷新等）时 diff 为空，需显式 reconfigure 才会重建 cell。
        let previousIDs = dataSource.snapshot().itemIdentifiers
        let existing = Set(previousIDs)
        let reconfigured = ids.filter(existing.contains)
        // 纯内容更新时不能开动画：apply 的交叉淡入会在 cell 上留下一张旧内容的快照，盖在新
        // 内容上面，直到 cell 被重建（切换列表/宫格触发 reloadData）才消失。
        // 只有增删移这类结构变化才需要动画。
        let isStructuralChange = previousIDs != ids
        snapshot.reconfigureItems(reconfigured)
        dataSource.apply(snapshot, animatingDifferences: isStructuralChange)
        // 空/非空之间切换时（搜索无结果、清空目录）要重算 section，
        // 否则那张白卡会以 0 行的高度留在原地，成为一条扁药丸。
        if previousIDs.isEmpty != ids.isEmpty {
            collectionView.collectionViewLayout.invalidateLayout()
        }

        updateEmptyState()
        emptyView.isHidden = isSearchLoading || !ids.isEmpty
        breadcrumbBar.configure(nodes: viewModel.ancestors)

        if isSelecting {
            let validIDs = Set(selectableNodes.map(\.id))
            selectedNodeIDs.formIntersection(validIDs)
            if validIDs.isEmpty {
                exitSelectionMode()
            } else {
                configureNavigation()
                updateSelectionBar()
            }
        } else if !isSearching {
            configureNavigation()
        }
    }

    private func reload() {
        Task {
            do {
                _ = try await viewModel.reload()
                applySnapshot()
            } catch {
                showError(error)
            }
            collectionView.refreshControl?.endRefreshing()
        }
    }

    @objc private func refresh() { reload() }

    @objc private func showMe() {
        if let onShowMe {
            onShowMe()
        } else {
            router.push(MeViewController(environment: environment))
        }
    }

    @objc private func showSearch() {
        isSearching = true
        addFolderButton.isHidden = true
        receivedButton.isHidden = true
        receivedBadge.isHidden = true
        configureNavigation()
        DispatchQueue.main.async { [weak self] in
            self?.searchBar.becomeFirstResponder()
        }
    }

    private func dismissSearch() {
        searchTask?.cancel()
        searchBar.resignFirstResponder()
        searchBar.text = nil
        searchQuery = ""
        searchResults = []
        hiddenSearchResults = []
        isSearchLoading = false
        isSearching = false
        addFolderButton.isHidden = isReceivedFolder
        receivedButton.isHidden = !isRoot
        updateReceivedBadge()
        configureNavigation()
        applySnapshot()
    }

    private func scheduleSearch(for text: String) {
        searchTask?.cancel()
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        searchQuery = query
        searchResults = []
        hiddenSearchResults = []
        if isInboxTextMode {
            // 文本不在文件树里，本地过滤就够，不跑递归文件搜索。
            isSearchLoading = false
            applySnapshot()
            return
        }
        guard !query.isEmpty else {
            isSearchLoading = false
            applySnapshot()
            return
        }

        isSearchLoading = true
        applySnapshot()
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled else { return }
                let hiddenMatches = viewModel.matchingHiddenItems(forPassword: query)
                let nodes = try await viewModel.searchRecursively(query: query)
                guard !Task.isCancelled, searchQuery == query else { return }
                hiddenSearchResults = hiddenMatches
                searchResults = nodes
                isSearchLoading = false
                applySnapshot()
            } catch is CancellationError {
                // 用户仍在输入或已退出搜索，无需展示错误。
            } catch {
                guard let self, searchQuery == query else { return }
                isSearchLoading = false
                applySnapshot()
                showError(error)
            }
        }
    }

    private func changeLayout(isGrid: Bool) {
        // 收件箱固定宫格，菜单里也没有这一项；防一手旧入口。
        guard !isReceivedFolder, self.gridPreference != isGrid else { return }
        gridPreference = isGrid
        collectionView.setCollectionViewLayout(makeLayout(), animated: true)
        configureNavigation()
        collectionView.reloadData()
    }

    private func changeSort(_ sort: NodeSort) {
        // 收件箱按收到时间倒序，忽略排序偏好。
        guard !isReceivedFolder else { return }
        viewModel.sort = sort
        configureNavigation()
        reload()
    }

    private func changeOrder(_ order: SortOrder) {
        guard !isReceivedFolder, viewModel.order != order else { return }
        viewModel.order = order
        configureNavigation()
        reload()
    }

    private func openFileImporter() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        present(picker, animated: true)
    }

    private func openPhotos() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    /**
     把系统「打开方式」或「文件」App 交来的文件拷进当前目录。

     改造前这里是一次上传：先跑完整个文件的 SHA-256，再 `/uploads/init`，再分片。
     现在收件盘就在本机，导入只是一次 `copyItem` —— 配额预检、上传进度、中途失败
     要清理临时文件这一整套都不再存在。进度条留着，是因为大文件的拷贝在手机上
     仍然要几秒。
     */
    private func importFile(at url: URL) {
        let progress = FileImportProgressViewController(fileName: url.lastPathComponent)
        present(progress, animated: true) { [weak self, weak progress] in
            guard let self, let progress else { return }
            Task {
                do {
                    _ = try await self.viewModel.importFile(at: url)
                    self.cleanupTemporaryImport(url)
                    progress.dismiss(animated: true) { [self] in self.reload() }
                } catch {
                    self.cleanupTemporaryImport(url)
                    progress.dismiss(animated: true) { [self] in self.showError(error) }
                }
            }
        }
    }

    func importExternalFile(at url: URL) -> Bool {
        guard presentedViewController == nil else { return false }
        importFile(at: url)
        return true
    }

    nonisolated private static func writeTemporaryImport(
        data: Data,
        extension fileExtension: String
    ) throws -> URL {
        let ext = fileExtension.isEmpty ? "bin" : fileExtension
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("filego-import-\(UUID().uuidString).\(ext)")
        try data.write(to: url, options: .atomic)
        return url
    }

    nonisolated private static func copyTemporaryImport(
        from source: URL,
        extension fileExtension: String
    ) throws -> URL {
        let ext = fileExtension.isEmpty ? "bin" : fileExtension
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("filego-import-\(UUID().uuidString).\(ext)")
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private func cleanupTemporaryImport(_ url: URL) {
        guard url.lastPathComponent.hasPrefix("filego-import-") || url.path.contains("/Inbox/") else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    private func addFolder() {
        prompt(title: R.Strings.driveNewFolder.localizedString(), value: nil) { [weak self] name in
            guard let self else { return }
            Task {
                do {
                    try await self.viewModel.createFolder(name: name)
                    self.applySnapshot()
                } catch { self.showError(error) }
            }
        }
    }

    private func shareImportAddress(_ address: URL) {
        let controller = UIActivityViewController(activityItems: [address], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.barButtonItem = navigationItem.rightBarButtonItems?.last
        }
        present(controller, animated: true)
    }

    private func open(_ node: DriveNode) {
        if node.isFolder {
            if LocalDriveStore.isReceived(node.id) { return openReceived() }
            router.push(DriveListViewController(
                environment: environment,
                router: router,
                folderId: node.id,
                folderName: node.name,
                rootId: rootId,
                onShowMe: onShowMe
            ))
            return
        }

        // 改造前这里要先把文件从服务端下下来（带缓存、带去重、带取消）。现在文件
        // 就在本机，直接把原件借给预览器——`borrowing` 而不是 `init`，因为后者的
        // deinit 会删掉父目录，而这里的父目录是用户的收件文件夹。
        let file = PreviewTemporaryFile.borrowing(viewModel.fileURL(for: node))
        router.push(PreviewCoordinator.makeViewController(
            for: node, file: file, environment: environment))
    }

    private func openBreadcrumb(_ node: DriveNode) {
        guard node.id != folderId else { return }
        if isSelecting { exitSelectionMode() }
        if let existing = router.navigationController?.viewControllers
            .compactMap({ $0 as? DriveListViewController })
            .first(where: { $0.folderId == node.id }) {
            router.popTo(existing)
        }
    }

    private func actions(for node: DriveNode) -> UIMenu {
        // 接收文件夹只在搜索结果里露面。它绑着唯一的收件地址，改名、移动、删除都不给。
        if LocalDriveStore.isReceived(node.id) {
            return UIMenu(children: [UIAction(
                title: R.Strings.driveReceivedTitle.localizedString(),
                image: UIImage(systemName: "tray.and.arrow.down")
            ) { [weak self] _ in self?.openReceived() }])
        }
        let rename = UIAction(
            title: R.Strings.driveRename.localizedString(), image: UIImage(systemName: "pencil")
        ) { [weak self] _ in self?.rename(node) }
        let move = UIAction(
            title: R.Strings.driveMove.localizedString(), image: UIImage(systemName: "folder")
        ) { [weak self] _ in self?.pickFolder(for: [node]) }
        let archiveAction: UIAction
        if !node.isFolder && LocalDriveStore.canExtract(fileName: node.name) {
            archiveAction = UIAction(
                title: R.Strings.driveExtract.localizedString(),
                image: UIImage(systemName: "archivebox")
            ) { [weak self] _ in self?.extractArchive(node) }
        } else {
            archiveAction = UIAction(
                title: R.Strings.driveCompress.localizedString(),
                image: UIImage(systemName: "doc.zipper")
            ) { [weak self] _ in self?.compressSingle(node) }
        }
        let hideAction = UIAction(
            title: R.Strings.driveHide.localizedString(),
            image: UIImage(systemName: "eye.slash")
        ) { [weak self] _ in self?.promptHide(for: [node]) }
        var children = [rename, move, archiveAction, hideAction]
        children.append(UIAction(
            title: R.Strings.sendToDevice.localizedString(),
            image: UIImage(systemName: "paperplane")
        ) { [weak self] _ in self?.sendToDevice(node) })
        if !node.isFolder {
            // 只给文件，不给文件夹：一条下载链接背后是一个文件，服务端也只收一个。
            children.append(UIAction(
                title: R.Strings.shareCreate.localizedString(), image: UIImage(systemName: "link")
            ) { [weak self] _ in self?.createShareLink(for: node) })
        }
        // 移入回收站是可还原的，不做二次确认。
        let trash = UIAction(
            title: R.Strings.driveTrash.localizedString(),
            image: UIImage(systemName: "trash"),
            attributes: .destructive
        ) { [weak self] _ in self?.moveToTrash(node) }
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: children),
            UIMenu(options: .displayInline, children: [trash])
        ])
    }

    private func hiddenActions(for item: HiddenItem) -> UIMenu {
        let unhide = UIAction(
            title: R.Strings.driveUnhide.localizedString(),
            image: UIImage(systemName: "eye")
        ) { [weak self] _ in self?.pickFolderToUnhide(item) }
        let deleteForever = UIAction(
            title: R.Strings.trashDeleteForever.localizedString(),
            image: UIImage(systemName: "trash.slash"),
            attributes: .destructive
        ) { [weak self] _ in self?.confirmDeleteHidden(item) }
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: [unhide]),
            UIMenu(options: .displayInline, children: [deleteForever])
        ])
    }

    private func promptHide(for nodes: [DriveNode]) {
        guard !nodes.isEmpty else { return }
        let alert = UIAlertController(
            title: R.Strings.driveHideTitle.localizedString(),
            message: R.Strings.driveHideMessage.localizedString(),
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = R.Strings.driveHidePasswordPlaceholder.localizedString()
            field.isSecureTextEntry = true
        }
        alert.addTextField { field in
            field.placeholder = R.Strings.driveHidePasswordConfirmPlaceholder.localizedString()
            field.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(
            title: R.Strings.commonCancel.localizedString(),
            style: .cancel
        ))
        alert.addAction(UIAlertAction(
            title: R.Strings.driveHide.localizedString(),
            style: .default
        ) { [weak self] _ in
            guard let self else { return }
            let password = alert.textFields?.first?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let confirm = alert.textFields?.dropFirst().first?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !password.isEmpty else {
                PaperToast.show(R.Strings.driveHidePasswordEmpty.localizedString(), in: self.view, isError: true)
                return
            }
            guard password == confirm else {
                PaperToast.show(R.Strings.driveHidePasswordMismatch.localizedString(), in: self.view, isError: true)
                return
            }
            Task {
                do {
                    try await self.viewModel.hide(nodes, password: password)
                    if !self.searchQuery.isEmpty {
                        self.hiddenSearchResults = self.viewModel.matchingHiddenItems(forPassword: self.searchQuery)
                        self.searchResults = (try? await self.viewModel.searchRecursively(query: self.searchQuery)) ?? []
                    }
                    HapticManager.notification(.success)
                    if self.isSelecting {
                        self.exitSelectionMode()
                    } else {
                        self.applySnapshot()
                    }
                    NotificationCenter.default.post(name: .stolnkDidLandFiles, object: nil)
                    self.presentToast(R.Strings.driveHiddenSuccess.localizedString())
                } catch {
                    self.showError(error)
                }
            }
        })
        present(alert, animated: true)
    }

    private func pickFolderToUnhide(_ item: HiddenItem) {
        let picker = FolderPickerNavigationController.make(
            environment: environment,
            rootId: rootId,
            excludedNodeIds: [],
            confirmTitle: R.Strings.driveUnhideHere.localizedString()
        ) { [weak self] targetId in
            guard let self else { return }
            dismiss(animated: true)
            Task {
                do {
                    try await self.viewModel.unhide(item, to: targetId)
                    if !self.searchQuery.isEmpty {
                        self.hiddenSearchResults = self.viewModel.matchingHiddenItems(forPassword: self.searchQuery)
                        self.searchResults = (try? await self.viewModel.searchRecursively(query: self.searchQuery)) ?? []
                    }
                    HapticManager.notification(.success)
                    self.applySnapshot()
                    NotificationCenter.default.post(name: .stolnkDidLandFiles, object: nil)
                    self.presentToast(R.Strings.driveUnhiddenSuccess.localizedString())
                } catch {
                    self.showError(error)
                }
            }
        }
        present(picker, animated: true)
    }

    private func confirmDeleteHidden(_ item: HiddenItem) {
        let alert = UIAlertController(
            title: R.Strings.trashDeleteConfirm.formatted(item.name),
            message: nil,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: R.Strings.commonCancel.localizedString(), style: .cancel))
        alert.addAction(UIAlertAction(
            title: R.Strings.trashDeleteForever.localizedString(),
            style: .destructive
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                do {
                    try await self.viewModel.deleteHidden(item)
                    if !self.searchQuery.isEmpty {
                        self.hiddenSearchResults = self.viewModel.matchingHiddenItems(forPassword: self.searchQuery)
                    }
                    self.applySnapshot()
                } catch {
                    self.showError(error)
                }
            }
        })
        present(alert, animated: true)
    }

    /// 发送文件或文件夹到任意 `{name}.stolnk.com`（支持同账号其他设备快捷选择）。
    private func sendToDevice(_ node: DriveNode) {
        SendFileViewController.present(
            from: self,
            environment: environment,
            files: [viewModel.fileURL(for: node)]
        )
    }

    /// 把这个文件变成一条公开的下载链接。校验和表单都在 `ShareLauncher` 里——
    /// 预览页那个入口要做的检查一模一样，两处各写一份就是它们开始走样的起点。
    private func createShareLink(for node: DriveNode) {
        ShareLauncher.start(
            from: self,
            environment: environment,
            file: viewModel.fileURL(for: node),
            filename: node.name,
            size: node.size)
    }

    private func moveToTrash(_ node: DriveNode) {
        Task {
            do { try await viewModel.moveToTrash(node); applySnapshot() }
            catch { showError(error) }
        }
    }

    private func rename(_ node: DriveNode) {
        prompt(title: R.Strings.driveRename.localizedString(), value: node.name) { [weak self] name in
            guard let self else { return }
            Task {
                do { try await self.viewModel.rename(node, to: name); self.applySnapshot() }
                catch { self.showError(error) }
            }
        }
    }

    private func compressSingle(_ node: DriveNode) {
        let targetParent = node.parentId ?? folderId
        runArchiveOperation { [weak self] in
            guard let self else { return }
            let archive = try await self.viewModel.compress([node], in: targetParent)
            if !self.searchQuery.isEmpty {
                self.searchResults = (try? await self.viewModel.searchRecursively(query: self.searchQuery)) ?? []
            }
            HapticManager.notification(.success)
            self.applySnapshot()
            NotificationCenter.default.post(name: .stolnkDidLandFiles, object: nil)
            self.presentToast(R.Strings.driveArchiveCompressed.formatted(archive.name))
        }
    }

    private func extractArchive(_ node: DriveNode) {
        runArchiveOperation { [weak self] in
            guard let self else { return }
            let extracted = try await self.viewModel.extract(node)
            if !self.searchQuery.isEmpty {
                self.searchResults = (try? await self.viewModel.searchRecursively(query: self.searchQuery)) ?? []
            }
            HapticManager.notification(.success)
            self.applySnapshot()
            NotificationCenter.default.post(name: .stolnkDidLandFiles, object: nil)
            self.presentToast(R.Strings.driveArchiveExtracted.formatted(extracted.name))
        }
    }

    private func runArchiveOperation(_ work: @escaping () async throws -> Void) {
        setFileActivity(true)
        view.isUserInteractionEnabled = false
        Task { @MainActor [weak self] in
            defer {
                self?.view.isUserInteractionEnabled = true
                self?.setFileActivity(false)
            }
            do {
                try await work()
            } catch {
                self?.showError(error)
            }
        }
    }

    private func pickFolder(for nodes: [DriveNode]) {
        let excluded = Set(nodes.filter(\.isFolder).map(\.id))
        let picker = FolderPickerNavigationController.make(
            environment: environment,
            rootId: rootId,
            excludedNodeIds: excluded
        ) { [weak self] targetId in
            guard let self else { return }
            dismiss(animated: true)
            Task {
                do {
                    try await self.viewModel.move(nodes, to: targetId)
                    if !self.searchQuery.isEmpty {
                        self.searchResults = (try? await self.viewModel.searchRecursively(query: self.searchQuery)) ?? []
                    }
                    if self.isSelecting {
                        self.exitSelectionMode()
                    } else {
                        self.applySnapshot()
                    }
                    // 目标目录（如主目录或上级目录）若在导航栈里排在后面，退回去不会自动重读，
                    // 与回收站还原保持一致，广播通知让其他已打开的目录刷新。
                    NotificationCenter.default.post(name: .stolnkDidLandFiles, object: nil)
                } catch {
                    self.showError(error)
                    self.applySnapshot()
                }
            }
        }
        present(picker, animated: true)
    }

    private func prompt(title: String, value: String?, completion: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        alert.addTextField { $0.text = value }
        alert.addAction(UIAlertAction(title: R.Strings.commonCancel.localizedString(), style: .cancel))
        alert.addAction(UIAlertAction(title: R.Strings.commonOk.localizedString(), style: .default) { _ in
            guard let name = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { return }
            completion(name)
        })
        present(alert, animated: true)
    }

    private func showError(_ error: Error) {
        // 服务端的 message 写死了 "This Mac…"，一律按 code 映射自己的文案，
        // 不要直接渲染它（见计划 §J）。
        if let apiError = error as? APIError {
            // 402 是会员门槛：弹会员页，而不是把它说成「额度用完」。
            if apiError.isUpgradeRequired {
                return PlanViewController.handleUpgradeRequired(
                    on: self, environment: environment)
            }
            if apiError.isQuota {
                showQuotaExceeded()
                return
            }
        }
        let alert = UIAlertController(
            title: R.Strings.commonError.localizedString(),
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: R.Strings.commonOk.localizedString(), style: .default))
        present(alert, animated: true)
    }

    private func presentToast(_ message: String) {
        PaperToast.show(message, in: view)
    }

    /**
     额度或会员门槛撞上了。服务端的 402 与配额错误走同一个出口：不是会员就弹会员页
     （App 内 StoreKit 订阅，符合 3.1.1），是会员则只说明已到当前方案上限。
     */
    private func showQuotaExceeded() {
        let alert = UIAlertController(
            title: R.Strings.quotaExceededTitle.localizedString(),
            message: R.Strings.quotaExceededMessage.localizedString(),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: R.Strings.commonOk.localizedString(), style: .cancel))
        present(alert, animated: true)
    }

}

extension DriveListViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        if id.hasPrefix(Self.textPrefix) {
            guard let record = textRecord(forItemID: id) else {
                presentToast(R.Strings.textUnavailable.localizedString())
                return
            }
            HapticManager.selection()
            router.push(TextViewController(environment: environment, record: record))
            return
        }
        if id.hasPrefix(Self.hiddenPrefix) {
            let storageName = String(id.dropFirst(Self.hiddenPrefix.count))
            guard let item = hiddenSearchResults.first(where: { $0.storageName == storageName }) else { return }
            if item.isFolder {
                pickFolderToUnhide(item)
            } else {
                let file = PreviewTemporaryFile.borrowing(viewModel.hiddenFileURL(for: item))
                router.push(PreviewCoordinator.makeViewController(
                    for: item.displayNode,
                    file: file,
                    environment: environment,
                    allowExtract: false
                ))
            }
            return
        }
        guard let node = visibleNodes.first(where: { $0.id == id }) else { return }
        if isSelecting {
            guard !LocalDriveStore.isReceived(node.id) else { return }
            if selectedNodeIDs.contains(node.id) {
                selectedNodeIDs.remove(node.id)
            } else {
                selectedNodeIDs.insert(node.id)
            }
            HapticManager.selection()
            (collectionView.cellForItem(at: indexPath) as? DriveNodeCell)?
                .updateSelection(isSelected: selectedNodeIDs.contains(node.id))
            configureNavigation()
            updateSelectionBar()
            return
        }
        open(node)
    }

}

extension DriveListViewController: UISearchBarDelegate {
    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        scheduleSearch(for: searchText)
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        dismissSearch()
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }
}

extension DriveListViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        controller.dismiss(animated: true) { [weak self] in self?.importFile(at: url) }
    }
}

extension DriveListViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let typeIdentifier = provider.registeredTypeIdentifiers.first ?? UTType.data.identifier
        let fileExtension = UTType(typeIdentifier)?.preferredFilenameExtension ?? "bin"
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self, weak picker] sourceURL, error in
            let copied = Result<URL, Error> {
                guard let sourceURL else {
                    throw error ?? CocoaError(.fileReadUnknown)
                }
                // PHPicker 的临时 URL 只保证在本回调返回前有效，必须在这里同步复制。
                return try Self.copyTemporaryImport(from: sourceURL, extension: fileExtension)
            }
            Task { @MainActor [weak self, weak picker] in
                guard let self, let picker else { return }
                picker.dismiss(animated: true) {
                    switch copied {
                    case .success(let url): self.importFile(at: url)
                    case .failure(let error): self.showError(error)
                    }
                }
            }
        }
    }
}

extension DriveListViewController: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        if let mediaURL = info[.mediaURL] as? URL {
            do {
                let url = try Self.copyTemporaryImport(from: mediaURL, extension: mediaURL.pathExtension)
                picker.dismiss(animated: true) { [weak self] in self?.importFile(at: url) }
            } catch {
                picker.dismiss(animated: true) { [weak self] in self?.showError(error) }
            }
            return
        }
        guard let image = info[.originalImage] as? UIImage,
              let data = image.jpegData(compressionQuality: 0.9) else {
            picker.dismiss(animated: true)
            return
        }
        do {
            let url = try Self.writeTemporaryImport(data: data, extension: "jpg")
            picker.dismiss(animated: true) { [weak self] in self?.importFile(at: url) }
        } catch {
            picker.dismiss(animated: true) { [weak self] in self?.showError(error) }
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }
}
