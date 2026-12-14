import StolnkCore
import UIKit

/// One settings form for several files: TTL/downloads/password apply to every
/// link. A custom code is intentionally absent — each link needs its own path.
@MainActor
final class BatchShareViewController: UIViewController {
    struct File {
        let url: URL
        let filename: String
        let size: Int64
    }

    private let environment: AppEnvironment
    private let files: [File]
    private let onFinished: ([URL]) -> Void

    private let ttlControl = UISegmentedControl(items: ["1h", "24h", "7d", "30d"])
    private let downloadsField = UITextField()
    private let passwordField = UITextField()
    private let progressLabel = UILabel()
    private let createButton = UIButton(type: .system)
    private var isBusy = false

    private let ttlValues: [Double] = [1, 24, 168, 720]

    init(environment: AppEnvironment, files: [File], onFinished: @escaping ([URL]) -> Void) {
        self.environment = environment
        self.files = files
        self.onFinished = onFinished
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let isZh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        title = isZh ? "创建链接" : "Create Links"
        view.backgroundColor = AppColor.background
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: R.Strings.commonCancel.localizedString(), style: .plain,
            target: self, action: #selector(cancel))
        buildLayout(isZh: isZh)
    }

    private func buildLayout(isZh: Bool) {
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        let count = UILabel()
        count.font = .preferredFont(forTextStyle: .headline)
        count.numberOfLines = 0
        count.text = isZh ? "\(files.count) 个文件" : "\(files.count) files"
        stack.addArrangedSubview(count)

        ttlControl.selectedSegmentIndex = 1
        ttlControl.selectedSegmentTintColor = AppColor.ink
        stack.addArrangedSubview(labeled(isZh ? "有效期" : "Expires", ttlControl))

        downloadsField.placeholder = isZh ? "下载次数（留空不限）" : "Downloads (blank = unlimited)"
        downloadsField.keyboardType = .numberPad
        downloadsField.borderStyle = .roundedRect
        stack.addArrangedSubview(downloadsField)

        passwordField.placeholder = isZh ? "访问密码（可选）" : "Password (optional)"
        passwordField.isSecureTextEntry = true
        passwordField.borderStyle = .roundedRect
        stack.addArrangedSubview(passwordField)

        progressLabel.font = .preferredFont(forTextStyle: .footnote)
        progressLabel.textColor = AppColor.textSecondary
        progressLabel.text = isZh ? "设置会应用到所有链接" : "Settings apply to every link"
        stack.addArrangedSubview(progressLabel)

        createButton.setTitle(isZh ? "创建链接并复制" : "Create & Copy Links", for: .normal)
        createButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        createButton.backgroundColor = AppColor.ink
        createButton.setTitleColor(.white, for: .normal)
        createButton.layer.cornerRadius = AppRadius.control
        createButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        createButton.addTarget(self, action: #selector(create), for: .touchUpInside)
        stack.addArrangedSubview(createButton)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: scroll.bottomAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -40),
        ])
    }

    private func labeled(_ title: String, _ control: UIView) -> UIStackView {
        let label = UILabel()
        label.text = title
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = AppColor.textSecondary
        let stack = UIStackView(arrangedSubviews: [label, control])
        stack.axis = .vertical
        stack.spacing = 6
        return stack
    }

    @objc private func cancel() { dismiss(animated: true) }

    @objc private func create() {
        guard !isBusy else { return }
        isBusy = true
        createButton.isEnabled = false
        let ttl = ttlValues[max(0, min(ttlControl.selectedSegmentIndex, ttlValues.count - 1))]
        let maxDownloads = Int(downloadsField.text ?? "").flatMap { $0 > 0 ? $0 : nil }
        let password = (passwordField.text ?? "").isEmpty ? nil : passwordField.text

        Task {
            var urls: [URL] = []
            for (index, file) in files.enumerated() {
                progressLabel.text = "\(index + 1)/\(files.count)"
                do {
                    let handle = try await environment.stolnk.createShare(
                        file: file.url, ttlHours: ttl, maxDownloads: maxDownloads,
                        password: password, code: nil)
                    if let url = URL(string: handle.url) { urls.append(url) }
                } catch {
                    isBusy = false
                    createButton.isEnabled = true
                    progressLabel.text = error.localizedDescription
                    return
                }
            }
            UIPasteboard.general.string = urls.map(\.absoluteString).joined(separator: "\n")
            dismiss(animated: true) { [onFinished] in onFinished(urls) }
        }
    }
}
