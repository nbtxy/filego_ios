import SafariServices
import UIKit
import WebKit

/// Markdown 文件预览与编辑。
///
/// iOS QuickLook 没有 markdown 渲染器（`public.markdown` 只 conform 到 `public.plain-text`），
/// 直接预览会显示纯文本源码。这里用 WKWebView + 内置离线 marked/DOMPurify/highlight.js 渲染，
/// 全程不联网。
///
/// 编辑继续复用预览这一套 WebView/渲染资源：编辑时把渲染结果藏起来、换成原生 UITextView，
/// 点「预览」时只把当前未保存文本交给已有的 `MdViewer.render`，不会为了预览去写文件。
final class MarkdownPreviewController: UIViewController {
    private enum RenderMode {
        case rendered
        case raw
    }

    private let file: PreviewTemporaryFile
    private let fileName: String

    private var markdown: String?
    private var renderMode: RenderMode = .rendered
    /// 页面是否已经加载完成。未完成时不能调用 `MdViewer`，要等 `didFinish` 再渲染。
    private var isViewerPageLoaded = false

    private var webView: WKWebView?
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()
    private let fallbackButton = UIButton(type: .system)

    /// 「创建下载链接」。由 `PreviewCoordinator` 注入——这个控制器不认识
    /// `AppEnvironment`，也不该为了一个菜单项去认识它。
    var onCreateShareLink: ((UIViewController) -> Void)?

    // MARK: - 编辑状态

    private var editorTextView: UITextView?
    private var isEditingMarkdown = false
    private var isPreviewingUnsavedText = false
    private var isPreparingEditing = false

    /// 最近一次成功落盘（含自动保存）的文本；放弃未保存改动时用它还原预览。
    private var lastSavedText = ""
    private var editingLineEnding: MarkdownSource.LineEnding = .lf
    private var baseModificationDate: Date?

    private var autosaveTask: Task<Void, Never>?
    private var isSaving = false
    /// 保存进行中又来了新的保存请求（例如自动保存还没写完用户就点了「保存」）。
    private var saveRequestedWhileSaving = false
    /// 当前保存完成后要退出编辑。
    private var pendingExitAfterSave = false
    /// 保存进行中用户点了「取消」，等写完后继续走取消/未保存提示流程。
    private var pendingCancelCheck = false
    /// 自动保存失败或遇到外部修改后暂停，避免每 2 秒重复弹窗；手动保存仍可继续。
    private var autosaveSuspended = false
    private var isConflictAlertPending = false
    private var isUnsavedChangesAlertPending = false

    private var isDirty: Bool {
        guard isEditingMarkdown else { return false }
        return (editorTextView?.text ?? "") != lastSavedText
    }

    private var currentEditorText: String {
        editorTextView?.text ?? ""
    }

    init(file: PreviewTemporaryFile, title: String) {
        self.file = file
        self.fileName = title
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = AppColor.background
        navigationItem.largeTitleDisplayMode = .never
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (controller: MarkdownPreviewController, _) in
            // 亮暗切换由 WebView 的 prefers-color-scheme 自动跟随，不用重载；
            // 但正文字号是渲染时按 Dynamic Type 算死的，字号档位变了需要重新装配页面。
            controller.reloadPage()
        }
        setupStateViews()
        loadDocument()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard isEditingMarkdown else { return }
        // 编辑中临时关掉侧滑返回；被别的页面盖住再回来时也要重新关上。
        InteractivePopBlocker.shared.isBlocked = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // 编辑中被外部流程盖住或 pop 时把全局拦截放开，避免带坏别的页面的侧滑返回。
        guard isEditingMarkdown else { return }
        InteractivePopBlocker.shared.isBlocked = false
    }

    // MARK: - 加载

    private func loadDocument() {
        activityIndicator.startAnimating()
        let url = file.url
        Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await Task.detached(priority: .userInitiated) {
                    try MarkdownSource.load(from: url)
                }.value
                self.markdown = source
                self.installWebViewIfNeeded()
                self.reloadPage()
                self.updateNavigationItems()
            } catch {
                self.showFallback(message: error.localizedDescription)
            }
            self.activityIndicator.stopAnimating()
        }
    }

    private func installWebViewIfNeeded() {
        guard webView == nil else { return }

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.suppressesIncrementalRendering = true

        do {
            // 渲染库注入到 defaultClient 隔离世界：与页面 JS 全局隔离，且不受页面 CSP 约束。
            // 这样页面 CSP 才能收到 script-src 'none'——任何逃过 DOMPurify 的 <script> 都无法执行。
            for source in try MarkdownViewerAssets.userScriptSources() {
                configuration.userContentController.addUserScript(
                    WKUserScript(
                        source: source,
                        injectionTime: .atDocumentStart,
                        forMainFrameOnly: true,
                        in: .defaultClient
                    )
                )
            }
        } catch {
            AppLogger.error("Markdown 预览资源缺失", error: error)
            showFallback(message: error.localizedDescription)
            return
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .always
        webView.allowsBackForwardNavigationGestures = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(webView, at: 0)
        // 顶部与左右贴安全区：App 的导航栏是 configureWithTransparentBackground（无毛玻璃），
        // 正文若滚到栏下会直接糊在一起看不清。底部仍贴到 view 底，让内容自然滚过 home indicator。
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        self.webView = webView
    }

    /// 重新装配整页。
    private func reloadPage() {
        guard let webView, markdown != nil else { return }
        isViewerPageLoaded = false
        do {
            let html = try MarkdownViewerAssets.html(traitCollection: traitCollection)
            webView.loadHTMLString(html, baseURL: nil)
        } catch {
            AppLogger.error("Markdown 页面装配失败", error: error)
            handlePreviewFailure(error)
        }
    }

    private func renderContents() {
        guard isViewerPageLoaded, let webView, let markdown else { return }
        // 编辑中看预览时强制用渲染模式，避免用户原本停在源码模式、点预览却看到源码。
        let mode: RenderMode = isPreviewingUnsavedText ? .rendered : renderMode
        let viewer = webView
        let source = markdown
        Task { [weak self] in
            do {
                // 关键安全点：markdown 正文作为 argument 交给 WebKit 序列化，
                // 绝不插值进 HTML/JS 字符串——天然免疫引号、反斜杠、换行注入。
                _ = try await viewer.callAsyncJavaScript(
                    "return window.MdViewer.render(md);",
                    arguments: ["md": source],
                    in: nil,
                    contentWorld: .defaultClient
                )
                if mode == .raw {
                    _ = try await viewer.callAsyncJavaScript(
                        "return window.MdViewer.setMode('raw');",
                        arguments: [:],
                        in: nil,
                        contentWorld: .defaultClient
                    )
                }
            } catch {
                AppLogger.error("Markdown 渲染失败", error: error)
                self?.handlePreviewFailure(error)
            }
        }
    }

    /// 页面已加载且需要刷新内容时调用；页面还没加载完就等 `didFinish`。
    private func refreshPreviewIfReady() {
        if isViewerPageLoaded { renderContents() }
    }

    private func handlePreviewFailure(_ error: Error) {
        if isEditingMarkdown {
            // 编辑中渲染失败绝不能走降级页——那会把 markdown 清空、把编辑器状态弄乱。
            guard isPreviewingUnsavedText else { return }
            setUnsavedPreview(false)
            presentAlert(
                title: R.Strings.previewMarkdownRenderFailedTitle.localizedString(),
                message: error.localizedDescription,
                isStillValid: { [weak self] in self?.isEditingMarkdown == true }
            )
            return
        }
        showFallback(message: error.localizedDescription)
    }

    // MARK: - 菜单与导航项

    private func updateNavigationItems() {
        if isEditingMarkdown {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: R.Strings.commonCancel.localizedString(),
                style: .plain,
                target: self,
                action: #selector(cancelEditingTapped)
            )
            let save = UIBarButtonItem(
                title: R.Strings.commonSave.localizedString(),
                style: .done,
                target: self,
                action: #selector(saveTapped)
            )
            let toggleTitle = isPreviewingUnsavedText
                ? R.Strings.previewMarkdownEdit.localizedString()
                : R.Strings.previewMarkdownPreview.localizedString()
            let toggle = UIBarButtonItem(
                title: toggleTitle,
                style: .plain,
                target: self,
                action: #selector(toggleUnsavedPreviewTapped)
            )
            navigationItem.rightBarButtonItems = [save, toggle]
            return
        }

        navigationItem.leftBarButtonItem = nil
        guard markdown != nil else {
            navigationItem.rightBarButtonItem = nil
            navigationItem.rightBarButtonItems = nil
            return
        }

        let canEdit = MarkdownFileStore.isEditableFile(at: file.url)
        let edit = UIAction(
            title: R.Strings.previewMarkdownEdit.localizedString(),
            image: UIImage(systemName: "square.and.pencil"),
            attributes: canEdit ? [] : [.disabled]
        ) { [weak self] _ in
            self?.beginEditing()
        }

        let modeTitle = renderMode == .rendered
            ? R.Strings.previewMarkdownViewSource.localizedString()
            : R.Strings.previewMarkdownViewRendered.localizedString()
        let toggleMode = UIAction(
            title: modeTitle,
            image: UIImage(systemName: renderMode == .rendered ? "chevron.left.forwardslash.chevron.right" : "doc.richtext")
        ) { [weak self] _ in
            self?.toggleRenderMode()
        }

        let share = UIAction(
            title: R.Strings.previewMarkdownOpenWith.localizedString(),
            image: UIImage(systemName: "square.and.arrow.up")
        ) { [weak self] _ in
            self?.presentShareSheet()
        }

        var children = [edit, toggleMode, share]
        if let onCreateShareLink {
            children.append(UIAction(
                title: R.Strings.previewCreateShareLink.localizedString(),
                image: UIImage(systemName: "link")
            ) { [weak self] _ in
                guard let self else { return }
                onCreateShareLink(self)
            })
        }
        // Assign the array explicitly: setting only `rightBarButtonItem`
        // after edit mode can leave Save/Preview in the bar on some iOS
        // versions, which looked like an extra button.
        navigationItem.rightBarButtonItem = nil
        navigationItem.rightBarButtonItems = [UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: UIMenu(children: children)
        )]
    }

    private func toggleRenderMode() {
        renderMode = renderMode == .rendered ? .raw : .rendered
        updateNavigationItems()
        guard let webView, isViewerPageLoaded else { return }
        let mode = renderMode == .raw ? "raw" : "rendered"
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript(
                "return window.MdViewer.setMode(mode);",
                arguments: ["mode": mode],
                in: nil,
                contentWorld: .defaultClient
            )
        }
    }

    private func presentShareSheet() {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        controller.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?.first
        present(controller, animated: true)
    }

    // MARK: - 进入 / 退出编辑

    private func beginEditing() {
        guard !isEditingMarkdown, !isPreparingEditing else { return }
        guard MarkdownFileStore.isEditableFile(at: file.url) else {
            updateNavigationItems()
            return
        }
        isPreparingEditing = true
        let url = file.url
        Task { [weak self] in
            do {
                let snapshot = try await Task.detached(priority: .userInitiated) {
                    try MarkdownFileStore.loadSnapshot(from: url)
                }.value
                guard let self else { return }
                self.isPreparingEditing = false
                guard self.viewIfLoaded?.window != nil, !self.isEditingMarkdown else { return }
                self.startEditing(with: snapshot)
            } catch {
                guard let self else { return }
                self.isPreparingEditing = false
                self.presentAlert(
                    title: R.Strings.previewMarkdownCannotEditTitle.localizedString(),
                    message: error.localizedDescription
                )
            }
        }
    }

    private func startEditing(with snapshot: MarkdownFileStore.Snapshot) {
        installEditorIfNeeded()
        guard let textView = editorTextView else { return }

        cancelAutosave()
        lastSavedText = snapshot.text
        editingLineEnding = snapshot.lineEnding
        baseModificationDate = snapshot.modificationDate

        textView.text = snapshot.text
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.undoManager?.removeAllActions()
        textView.setContentOffset(.zero, animated: false)
        textView.isHidden = false
        webView?.isHidden = true

        isEditingMarkdown = true
        isPreviewingUnsavedText = false
        autosaveSuspended = false
        saveRequestedWhileSaving = false
        pendingExitAfterSave = false
        pendingCancelCheck = false
        isConflictAlertPending = false
        isUnsavedChangesAlertPending = false

        InteractivePopBlocker.shared.isBlocked = true

        updateNavigationItems()
        textView.becomeFirstResponder()
    }

    /// 退出编辑并让预览显示 `text`。保存后传当前文本，放弃时传最近一次保存成功的文本。
    private func finishEditing(showing text: String) {
        guard isEditingMarkdown else { return }
        cancelAutosave()
        isEditingMarkdown = false
        isPreviewingUnsavedText = false
        saveRequestedWhileSaving = false
        pendingExitAfterSave = false
        pendingCancelCheck = false
        autosaveSuspended = false
        isConflictAlertPending = false
        isUnsavedChangesAlertPending = false
        baseModificationDate = nil

        markdown = text
        editorTextView?.resignFirstResponder()
        editorTextView?.isHidden = true
        webView?.isHidden = false

        InteractivePopBlocker.shared.isBlocked = false

        updateNavigationItems()
        refreshPreviewIfReady()
    }

    private func attemptCancelEditing() {
        guard isEditingMarkdown, !isUnsavedChangesAlertPending else { return }
        if isSaving {
            pendingCancelCheck = true
            return
        }
        if isDirty {
            presentUnsavedChangesAlert()
        } else {
            finishEditing(showing: currentEditorText)
        }
    }

    private func presentUnsavedChangesAlert() {
        guard !isUnsavedChangesAlertPending else { return }
        isUnsavedChangesAlertPending = true
        // 提示期间不能再自动落盘：用户点「放弃」时文件必须保持原样。
        cancelAutosave()

        let alert = UIAlertController(
            title: R.Strings.previewMarkdownUnsavedTitle.localizedString(),
            message: R.Strings.previewMarkdownUnsavedMessage.formatted(fileName),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: R.Strings.commonCancel.localizedString(),
            style: .cancel
        ) { [weak self] _ in
            guard let self else { return }
            self.isUnsavedChangesAlertPending = false
            self.scheduleAutosave()
        })
        alert.addAction(UIAlertAction(
            title: R.Strings.previewMarkdownDiscard.localizedString(),
            style: .destructive
        ) { [weak self] _ in
            guard let self else { return }
            self.isUnsavedChangesAlertPending = false
            self.cancelAutosave()
            // 自动保存过的内容已经落盘，不能假装它也被丢弃了。这里只放弃最近一次
            // 保存之后的未保存改动，预览回到磁盘上的实际内容。
            self.finishEditing(showing: self.lastSavedText)
        })
        alert.addAction(UIAlertAction(
            title: R.Strings.commonSave.localizedString(),
            style: .default
        ) { [weak self] _ in
            guard let self else { return }
            self.isUnsavedChangesAlertPending = false
            self.requestSave(
                exitAfterSave: true,
                overwritingExternalChanges: false,
                isAutosave: false
            )
        })
        presentAlertController(alert, isStillValid: { [weak self] in
            self?.isUnsavedChangesAlertPending == true
        }) { [weak self] in
            guard let self else { return }
            self.isUnsavedChangesAlertPending = false
            self.scheduleAutosave()
        }
    }

    // MARK: - 编辑中的预览切换

    private func toggleUnsavedPreview() {
        guard isEditingMarkdown else { return }
        setUnsavedPreview(!isPreviewingUnsavedText)
    }

    private func setUnsavedPreview(_ previewing: Bool) {
        guard isEditingMarkdown else { return }
        isPreviewingUnsavedText = previewing
        if previewing {
            // 预览只读不写：把待执行的自动保存取消掉，避免「点开预览」顺手触发落盘。
            cancelAutosave()
            markdown = currentEditorText
            editorTextView?.resignFirstResponder()
            editorTextView?.isHidden = true
            webView?.isHidden = false
            updateNavigationItems()
            refreshPreviewIfReady()
        } else {
            editorTextView?.isHidden = false
            webView?.isHidden = true
            updateNavigationItems()
            editorTextView?.becomeFirstResponder()
            scheduleAutosave()
        }
    }

    // MARK: - 保存

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
        // 输入法组字中的 marked text 不落盘；等组字提交后 textViewDidChange 会再排一次。
        guard isEditingMarkdown, !isPreviewingUnsavedText, !autosaveSuspended,
              !isUnsavedChangesAlertPending, editorTextView?.markedTextRange == nil, isDirty
        else { return }
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.requestSave(
                exitAfterSave: false,
                overwritingExternalChanges: false,
                isAutosave: true
            )
        }
    }

    private func cancelAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
    }

    private func requestSave(
        exitAfterSave: Bool,
        overwritingExternalChanges: Bool,
        isAutosave: Bool
    ) {
        guard isEditingMarkdown else { return }
        // 预览未保存文本期间绝不因为自动保存去落盘。
        if isAutosave, isPreviewingUnsavedText || autosaveSuspended || isUnsavedChangesAlertPending {
            return
        }
        if !isAutosave { isUnsavedChangesAlertPending = false }
        guard !isConflictAlertPending else {
            if exitAfterSave { pendingExitAfterSave = true }
            return
        }
        cancelAutosave()

        if isSaving {
            // 正在写的这次保存不能被新请求打乱；等它结束再处理（可能还要写最新文本）。
            saveRequestedWhileSaving = true
            if exitAfterSave { pendingExitAfterSave = true }
            return
        }

        if !overwritingExternalChanges, !isDirty {
            if exitAfterSave { finishEditing(showing: currentEditorText) }
            return
        }

        let text = currentEditorText
        let url = file.url
        let lineEnding = editingLineEnding
        let expectedDate = baseModificationDate
        isSaving = true
        Task { [weak self] in
            do {
                let newDate = try await Task.detached(priority: .userInitiated) {
                    try MarkdownFileStore.save(
                        text,
                        to: url,
                        lineEnding: lineEnding,
                        expectedModificationDate: expectedDate,
                        overwritingExternalChanges: overwritingExternalChanges
                    )
                }.value
                self?.didSave(text: text, modificationDate: newDate, exitAfterSave: exitAfterSave)
            } catch {
                self?.didFailSave(error, exitAfterSave: exitAfterSave)
            }
        }
    }

    private func didSave(text: String, modificationDate: Date?, exitAfterSave: Bool) {
        guard isEditingMarkdown else { return }
        isSaving = false
        lastSavedText = text
        baseModificationDate = modificationDate
        autosaveSuspended = false

        if pendingCancelCheck {
            // 自动保存期间用户点了取消：保存已经落盘，按最新状态继续走取消/提示流程。
            pendingCancelCheck = false
            pendingExitAfterSave = false
            saveRequestedWhileSaving = false
            attemptCancelEditing()
            return
        }

        let hasNewerText = currentEditorText != text
        if exitAfterSave || pendingExitAfterSave {
            pendingExitAfterSave = false
            saveRequestedWhileSaving = false
            if hasNewerText {
                pendingExitAfterSave = true
                requestSave(
                    exitAfterSave: true,
                    overwritingExternalChanges: false,
                    isAutosave: false
                )
            } else {
                finishEditing(showing: text)
            }
            return
        }

        if saveRequestedWhileSaving {
            saveRequestedWhileSaving = false
            if hasNewerText {
                requestSave(
                    exitAfterSave: false,
                    overwritingExternalChanges: false,
                    isAutosave: true
                )
            }
        }
    }

    private func didFailSave(_ error: Error, exitAfterSave: Bool) {
        guard isEditingMarkdown else { return }
        isSaving = false
        autosaveSuspended = true
        cancelAutosave()
        pendingCancelCheck = false

        if let failure = error as? MarkdownFileStore.Failure {
            switch failure {
            case .externallyModified:
                pendingExitAfterSave = pendingExitAfterSave || exitAfterSave
                saveRequestedWhileSaving = false
                presentExternalModificationAlert()
                return
            case .fileMissing, .tooLarge:
                pendingExitAfterSave = false
                saveRequestedWhileSaving = false
                presentAlert(
                    title: R.Strings.previewMarkdownSaveFailedTitle.localizedString(),
                    message: error.localizedDescription,
                    isStillValid: { [weak self] in self?.isEditingMarkdown == true }
                )
                return
            }
        }

        pendingExitAfterSave = false
        saveRequestedWhileSaving = false
        presentAlert(
            title: R.Strings.previewMarkdownSaveFailedTitle.localizedString(),
            message: error.localizedDescription,
            isStillValid: { [weak self] in self?.isEditingMarkdown == true }
        )
    }

    private func presentExternalModificationAlert() {
        guard !isConflictAlertPending else { return }
        isConflictAlertPending = true

        let alert = UIAlertController(
            title: R.Strings.previewMarkdownExternalModifiedTitle.localizedString(),
            message: R.Strings.previewMarkdownExternalModifiedMessage.formatted(fileName),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: R.Strings.commonCancel.localizedString(),
            style: .cancel
        ) { [weak self] _ in
            guard let self else { return }
            self.isConflictAlertPending = false
            self.pendingExitAfterSave = false
        })
        alert.addAction(UIAlertAction(
            title: R.Strings.previewMarkdownOverwrite.localizedString(),
            style: .destructive
        ) { [weak self] _ in
            guard let self else { return }
            self.isConflictAlertPending = false
            let shouldExit = self.pendingExitAfterSave
            self.pendingExitAfterSave = false
            self.autosaveSuspended = false
            self.requestSave(
                exitAfterSave: shouldExit,
                overwritingExternalChanges: true,
                isAutosave: false
            )
        })
        presentAlertController(
            alert,
            isStillValid: { [weak self] in self?.isConflictAlertPending == true }
        ) { [weak self] in
            self?.isConflictAlertPending = false
        }
    }

    // MARK: - 提示

    /// 前一个 alert 可能还在消失动画中；直接 `present` 会被 UIKit 拒绝并丢提示。
    /// 这里短暂重试几次，仍然被别的页面占用就放弃（下次保存会再次触发提示）。
    private func presentAlertController(
        _ alert: UIAlertController,
        attemptsLeft: Int = 8,
        isStillValid: (() -> Bool)? = nil,
        onFailure: (() -> Void)? = nil
    ) {
        guard isStillValid?() ?? true else {
            onFailure?()
            return
        }
        guard isViewLoaded, view.window != nil else {
            onFailure?()
            return
        }
        if presentedViewController != nil, attemptsLeft > 0 {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                self?.presentAlertController(
                    alert,
                    attemptsLeft: attemptsLeft - 1,
                    isStillValid: isStillValid,
                    onFailure: onFailure
                )
            }
            return
        }
        guard presentedViewController == nil else {
            onFailure?()
            return
        }
        present(alert, animated: true)
    }

    private func presentAlert(
        title: String,
        message: String?,
        isStillValid: (() -> Bool)? = nil
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: R.Strings.commonOk.localizedString(),
            style: .default
        ))
        presentAlertController(alert, isStillValid: isStillValid)
    }

    // MARK: - 编辑器

    private func installEditorIfNeeded() {
        guard editorTextView == nil else { return }

        let textView = UITextView()
        textView.delegate = self
        textView.isEditable = true
        textView.isSelectable = true
        textView.backgroundColor = AppColor.background
        textView.textColor = AppColor.textPrimary
        textView.tintColor = AppColor.accent
        textView.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedSystemFont(ofSize: 15, weight: .regular)
        )
        textView.adjustsFontForContentSizeCategory = true
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 16, right: 12)
        textView.textContainer.lineFragmentPadding = 0
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.accessibilityIdentifier = "markdown.editor.textView"
        textView.isHidden = true
        textView.translatesAutoresizingMaskIntoConstraints = false

        let formattingBar = MarkdownFormattingBar()
        formattingBar.onAction = { [weak self] action in
            self?.applyFormatting(action)
        }
        textView.inputAccessoryView = formattingBar

        view.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            // 键盘（含 inputAccessoryView）出现时收在键盘上方；收起时贴到页面底部。
            textView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        ])
        editorTextView = textView
    }

    private func applyFormatting(_ action: MarkdownTextFormatter.Action) {
        guard isEditingMarkdown, !isPreviewingUnsavedText,
              let textView = editorTextView,
              textView.markedTextRange == nil
        else { return }

        let text = textView.text ?? ""
        let selection = textView.selectedRange
        guard let edit = MarkdownTextFormatter.edit(
            for: action,
            in: text,
            selectedRange: selection
        ) else { return }

        guard let start = textView.position(from: textView.beginningOfDocument, offset: edit.range.location),
              let end = textView.position(from: start, offset: edit.range.length),
              let range = textView.textRange(from: start, to: end)
        else { return }

        // 走 UITextInput 的 replace，而不是改 textStorage：这样格式化动作会进入系统 undo 栈。
        textView.replace(range, withText: edit.replacement)

        let newText = textView.text ?? ""
        let newLength = (newText as NSString).length
        let location = min(edit.selection.location, newLength)
        let length = max(0, min(edit.selection.length, newLength - location))
        textView.selectedRange = NSRange(location: location, length: length)
        textView.scrollRangeToVisible(textView.selectedRange)
        // 不同系统版本的 `replace` 不一定同步回调 textViewDidChange；这里补一次，
        // 保证工具栏改过的文本也会进入 2 秒自动保存。
        if isDirty {
            scheduleAutosave()
        } else {
            cancelAutosave()
        }
    }

    // MARK: - 状态视图

    private func setupStateViews() {
        activityIndicator.hidesWhenStopped = true
        activityIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(activityIndicator)

        errorLabel.numberOfLines = 0
        errorLabel.textAlignment = .center
        errorLabel.font = AppTypography.body
        errorLabel.textColor = AppColor.textSecondary
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)

        fallbackButton.setTitle(R.Strings.previewMarkdownOpenInQuickLook.localizedString(), for: .normal)
        fallbackButton.tintColor = AppColor.accent
        fallbackButton.isHidden = true
        fallbackButton.addTarget(self, action: #selector(openInQuickLook), for: .touchUpInside)
        fallbackButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(fallbackButton)

        NSLayoutConstraint.activate([
            activityIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: AppSpacing.large
            ),
            errorLabel.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -AppSpacing.large
            ),

            fallbackButton.topAnchor.constraint(
                equalTo: errorLabel.bottomAnchor,
                constant: AppSpacing.medium
            ),
            fallbackButton.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        ])
    }

    /// 解码失败、文件过大、内置资源缺失时的统一降级出口。
    private func showFallback(message: String) {
        markdown = nil
        webView?.isHidden = true
        errorLabel.text = message
        errorLabel.isHidden = false
        fallbackButton.isHidden = false
        updateNavigationItems()
    }

    @objc private func openInQuickLook() {
        // 复用同一个 PreviewTemporaryFile，临时目录仍由它统一回收。
        navigationController?.pushViewController(FilePreviewController(file: file), animated: true)
    }

    // MARK: - 导航动作

    @objc private func cancelEditingTapped() {
        attemptCancelEditing()
    }

    @objc private func saveTapped() {
        requestSave(exitAfterSave: true, overwritingExternalChanges: false, isAutosave: false)
    }

    @objc private func toggleUnsavedPreviewTapped() {
        toggleUnsavedPreview()
    }
}

// MARK: - UITextViewDelegate

extension MarkdownPreviewController: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) {
        guard isEditingMarkdown, !isPreviewingUnsavedText else { return }
        if isDirty {
            scheduleAutosave()
        } else {
            cancelAutosave()
        }
    }
}

// MARK: - WKNavigationDelegate

extension MarkdownPreviewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isViewerPageLoaded = true
        renderContents()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url

        // 只放行 loadHTMLString 自身那一次加载（baseURL 为 nil 时是 about:blank）。
        if navigationAction.navigationType == .other, url?.scheme == "about" || url == nil {
            decisionHandler(.allow)
            return
        }

        decisionHandler(.cancel)

        guard navigationAction.navigationType == .linkActivated, let url else { return }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            // javascript: / file: / 自定义 scheme 一律拒绝，不给 md 作者任何跳转能力。
            AppLogger.warning("拒绝 markdown 内的非 http(s) 链接：\(url.scheme ?? "nil")")
            return
        }
        confirmOpen(url)
    }

    /// md 来自其他用户上传，链接文案可能与真实地址不符，打开前把完整 URL 摊给用户看。
    private func confirmOpen(_ url: URL) {
        let alert = UIAlertController(
            title: R.Strings.previewMarkdownOpenLinkTitle.localizedString(),
            message: url.absoluteString,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: R.Strings.commonCancel.localizedString(),
            style: .cancel
        ))
        alert.addAction(UIAlertAction(
            title: R.Strings.previewMarkdownOpenLinkConfirm.localizedString(),
            style: .default
        ) { [weak self] _ in
            self?.present(SFSafariViewController(url: url), animated: true)
        })
        present(alert, animated: true)
    }
}
