import Foundation
import StolnkCore
import StolnkLAN
import UIKit
import UserNotifications

enum StolnkStatus: Equatable {
    case connecting
    case ready
    case receiving(progress: Double)
    case paused
    case offline
}

extension Notification.Name {
    static let stolnkStateDidChange = Notification.Name("stolnk.state-did-change")
    static let stolnkDidLandFiles = Notification.Name("stolnk.did-land-files")
    static let stolnkRegistrationDidChange = Notification.Name("stolnk.registration-did-change")
    static let stolnkIncomingDidChange = Notification.Name("stolnk.incoming-did-change")
    static let stolnkAddressDidExpire = Notification.Name("stolnk.address-did-expire")
    static let stolnkAccountDidChange = Notification.Name("stolnk.account-did-change")
    /// 文本记录（发出/收到）有变化。历史页与任何按方向筛选文本的地方监听它。
    static let stolnkTextRecordsDidChange = Notification.Name("stolnk.text-records-did-change")
    /// 收到一条文本。`userInfo["recordID"]` 是记录 UUID 字符串，用来打开查看页。
    static let stolnkDidReceiveText = Notification.Name("stolnk.did-receive-text")
    /// 同账号在线设备远程整理了工作目录（新建目录/重命名/移动），本地文件列表需立刻刷新。
    static let stolnkWorkspaceDidChange = Notification.Name("stolnk.workspace-did-change")
}

struct IncomingTransfer: Equatable, Sendable {
    let fileID: String
    let name: String
    let size: Int
    let folder: URL
    var uploadFraction: Double
    var downloadedBytes: Int?
    var isDirect = false
    var senderName: String = ""
    var senderVia: String = ""

    var overall: Double {
        if isDirect {
            return min(1, Double(downloadedBytes ?? 0) / Double(max(size, 1)))
        }
        if let downloadedBytes {
            if uploadFraction <= 0 {
                return min(1, Double(downloadedBytes) / Double(max(size, 1)))
            }
            return 0.5 + 0.5 * min(1, Double(downloadedBytes) / Double(max(size, 1)))
        }
        return 0.5 * min(1, uploadFraction)
    }

    var percent: Int { Int(overall * 100) }
}

/// iOS thin UIKit controller backed by C++20 `stolnk-core` (`StolnkEngineClient`).
/// Replaces the legacy 1,320-line Swift protocol/network/WebRTC controller.
@MainActor
final class StolnkController {
    static let productionOrigin = URL(string: "https://stolnk.com")!
    static let localOrigin = URL(string: "http://127.0.0.1:8787")!
    struct ShareUpload: Equatable {
        let shareID: String
        let filename: String
        var fraction: Double
    }

    struct SentRecordItem: Identifiable, Equatable, Sendable {
        let id: String
        let filename: String
        let size: Int
        let targetAddress: String
        let transport: String
        let sentAt: Date
        let path: String?
    }

    private(set) var status: StolnkStatus = .connecting
    private(set) var inboxes: [InboxSummary] = []
    private(set) var recent: [LandedFile] = []
    private(set) var recentSent: [SentRecordItem] = []
    private(set) var name: String?
    private(set) var plan: PlanState?
    private(set) var account: AccountInfo?
    private(set) var accountDevices: [AccountDevice] = []
    private(set) var isEnclaveBacked = false
    private(set) var lastError: String?
    private(set) var shares: [ShareSummary] = []
    private(set) var shareUpload: ShareUpload?
    private(set) var incoming: [String: IncomingTransfer] = [:]
    private(set) var treeSharingEnabled = true
    private(set) var allowRemoteManage = true
    private(set) var allowSubdirMkdir = true
    /// 文本记录，最新的在前。存储上限见 `TextTransferStore`。
    private(set) var textRecords: [TextRecord] = []
    private let lanPresence = LanPresence()
    private var lanDeviceID: String?
    private var lanDeviceName: String?

    /// 局域网里发现的设备（含只有 deviceID、没广播名字的旧版本）。
    /// 发送页只把有名字且不属于当前账号设备列表的 peer 显示成「局域网设备」。
    private(set) var lanPeers: [LanPeer] = []

    /// 同一局域网里的设备 ID。局域网任务是独立的一刀，先把钩子留在这里：
    /// LocalSend-style UDP presence fills this with device ids discovered on
    /// the LAN; `sendText` then passes `prefer_lan` for those devices.
    var sameLanDeviceIDs: Set<String> { Set(lanPeers.map(\.deviceID)) }

    var receiveFolder: URL?
    var inbox: InboxSummary? { inboxes.first }
    var isRegistered: Bool { name != nil || !inboxes.isEmpty }
    var isLoggedIn: Bool { account != nil }
    var otherAccountDevices: [AccountDevice] {
        accountDevices.filter { !$0.isCurrent && $0.addressActive && $0.name != nil }
    }

    var sendBaseHost: String { "stolnk.com" }
    var sendScheme: String { "https" }
    var currentDeviceToken: String? { nil }
    var nameSuffix: String { SiteAddress.suffix(baseHost: sendBaseHost) }
    var isDefaultOrigin: Bool { true }
    var origin: URL { URL(string: "\(sendScheme)://\(sendBaseHost)")! }

    var addressPrefix: String? {
        guard let name, !name.isEmpty else { return nil }
        return SiteAddress.prefix(name: name, baseHost: sendBaseHost)
    }

    var linksPageURL: String? {
        guard let name, !name.isEmpty else { return nil }
        return "\(sendScheme)://\(name).\(sendBaseHost)/links"
    }

    private var engine: StolnkEngineClient?
    private let textStore = TextTransferStore()
    private var sendProgressHandler: (@Sendable (Double, Double, TransferTransport) -> Void)?
    private var pendingPushToken: String?
    private var resolvedReceiveFolder: URL
    private var lastIncomingBroadcastAt: CFTimeInterval = 0
    private var cancelledIncomingIDs: Set<String> = []

    private static var apnsEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    init(receiveFolder: URL?) {
        self.receiveFolder = receiveFolder
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dataDir = appSupport.appendingPathComponent("Stolnk", isDirectory: true)
        let recv = receiveFolder ?? dataDir.appendingPathComponent("received", isDirectory: true)
        self.resolvedReceiveFolder = recv
        self.textRecords = textStore.records
        lanPresence.onChange = { [weak self] peers in
            guard let self else { return }
            self.lanPeers = peers
            NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
        }

        self.engine = StolnkEngineClient(
            dataDir: dataDir,
            receiveFolder: recv,
            baseHost: sendBaseHost,
            platform: "ios",
            excludedTopDirs: [LocalDriveStore.systemInboxID]
        ) { [weak self] raw in
            Task { @MainActor [weak self] in
                self?.handleEngineEvent(raw)
            }
        }

        if let snap = engine?.snapshotJSON() {
            applySnapshotJSON(snap)
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.endBackgroundGraceTask()
                self?.engine?.setForeground(true)
                self?.clearPushBadge()
                // Restart the presence socket after returning from background.
                self?.lanDeviceID = nil
                self?.lanDeviceName = nil
                self?.updateLanPresence()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidEnterBackground()
            }
        }
    }

    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundGraceWorkItem: DispatchWorkItem?

    private func handleDidEnterBackground() {
        lanPresence.stop()
        lanDeviceID = nil
        lanDeviceName = nil
        engine?.setForeground(false)

        endBackgroundGraceTask()
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "com.stolnk.background-flush") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundGraceTask()
            }
        }
        guard taskID != .invalid else { return }
        backgroundTaskID = taskID
        let work = DispatchWorkItem { [weak self] in
            self?.endBackgroundGraceTask()
        }
        backgroundGraceWorkItem = work
        // Give in-flight SQLite writes / socket closes a brief grace window before suspension.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private func endBackgroundGraceTask() {
        backgroundGraceWorkItem?.cancel()
        backgroundGraceWorkItem = nil
        if backgroundTaskID != .invalid {
            let id = backgroundTaskID
            backgroundTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    func start() async {
        engine?.start()
        if isRegistered {
            requestPushPermissionIfNeeded()
            await uploadPendingPushToken()
            clearPushBadge()
        }
    }

    private func handleEngineEvent(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "state.changed":
            if let snapObj = obj["snapshot"],
               let d = try? JSONSerialization.data(withJSONObject: snapObj),
               let s = String(data: d, encoding: .utf8) {
                applySnapshotJSON(s)
            }
        case "send.progress":
            let frac = (obj["progress"] as? Double) ?? 0
            let bps = (obj["bytesPerSecond"] as? Double) ?? 0
            let tr = TransferTransport(wire: (obj["transport"] as? String) ?? "relay")
            sendProgressHandler?(frac, bps, tr)
        case "receive.started":
            if let fid = obj["fileId"] as? String {
                guard !cancelledIncomingIDs.contains(fid) else { break }
                let fname = (obj["name"] as? String) ?? fid
                let fsize = (obj["size"] as? Int) ?? (obj["size"] as? NSNumber)?.intValue ?? 0
                let senderName = (obj["senderName"] as? String) ?? ""
                let senderVia = (obj["senderVia"] as? String) ?? ""
                let folder = receiveFolder ?? resolvedReceiveFolder
                incoming[fid] = IncomingTransfer(
                    fileID: fid,
                    name: fname,
                    size: fsize,
                    folder: folder,
                    uploadFraction: 0,
                    downloadedBytes: 0,
                    isDirect: false,
                    senderName: senderName,
                    senderVia: senderVia
                )
                status = .receiving(progress: 0)
                lastIncomingBroadcastAt = CACurrentMediaTime()
                NotificationCenter.default.post(name: .stolnkIncomingDidChange, object: self)
                NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
            }
        case "receive.progress":
            if let fid = obj["fileId"] as? String {
                guard !cancelledIncomingIDs.contains(fid) else { break }
                let written = (obj["written"] as? Int) ?? (obj["written"] as? NSNumber)?.intValue ?? 0
                let total = (obj["total"] as? Int) ?? (obj["total"] as? NSNumber)?.intValue ?? 0
                if var item = incoming[fid] {
                    item.downloadedBytes = written
                    incoming[fid] = item
                } else {
                    incoming[fid] = IncomingTransfer(
                        fileID: fid,
                        name: fid,
                        size: total,
                        folder: receiveFolder ?? resolvedReceiveFolder,
                        uploadFraction: 0,
                        downloadedBytes: written,
                        isDirect: false
                    )
                }
            }
            let p = (obj["progress"] as? Double) ?? 0
            status = .receiving(progress: p)
            let now = CACurrentMediaTime()
            if now - lastIncomingBroadcastAt >= 0.065 || p >= 1.0 {
                lastIncomingBroadcastAt = now
                NotificationCenter.default.post(name: .stolnkIncomingDidChange, object: self)
                NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
            }
        case "receive.text":
            guard let text = obj["text"] as? String, !text.isEmpty else { break }
            let receivedAtMs = (obj["receivedAt"] as? Double)
                ?? Double((obj["receivedAt"] as? Int64) ?? 0)
            let receivedAt = receivedAtMs > 0
                ? Date(timeIntervalSince1970: receivedAtMs / 1000.0)
                : Date()
            let rawSenderName = (obj["senderName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawSenderVia = (obj["senderVia"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let record = TextRecord(
                id: UUID(),
                text: text,
                sent: false,
                counterpart: rawSenderName.isEmpty ? nil : rawSenderName,
                senderVia: rawSenderVia.isEmpty ? nil : rawSenderVia,
                date: receivedAt
            )
            appendTextRecord(record)
            NotificationCenter.default.post(
                name: .stolnkDidReceiveText,
                object: self,
                userInfo: ["recordID": record.id.uuidString]
            )
            // 前台由 `RootViewController` 弹应用内提示；后台/锁屏才发本地通知，
            // 和落地文件的分工一致，避免同一件事提示两遍。
            if UIApplication.shared.applicationState != .active {
                postTextReceivedNotification(for: record)
            }
        case "receive.landed":
            if let f = obj["file"] as? [String: Any],
               let fid = f["fileId"] as? String,
               let fname = f["name"] as? String,
               let path = f["path"] as? String {
                cancelledIncomingIDs.remove(fid)
                incoming.removeValue(forKey: fid)
                if incoming.isEmpty { status = .ready }
                let landed = LandedFile(
                    id: fid,
                    name: fname,
                    size: (f["size"] as? Int) ?? 0,
                    inboxName: (f["inboxName"] as? String) ?? "",
                    url: URL(fileURLWithPath: path),
                    receivedAt: Date(),
                    isExecutableLike: FileNameSanitizer.isExecutableLike(fname),
                    senderName: (f["senderName"] as? String) ?? "",
                    senderVia: (f["senderVia"] as? String) ?? ""
                )
                recent.insert(landed, at: 0)
                NotificationCenter.default.post(name: .stolnkIncomingDidChange, object: self)
                NotificationCenter.default.post(name: .stolnkDidLandFiles, object: self, userInfo: ["files": [landed]])
                NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
            }
        case "receive.failed":
            let fid = obj["fileId"] as? String
            if let fid {
                incoming.removeValue(forKey: fid)
            }
            if incoming.isEmpty { status = .ready }
            if let err = obj["error"] as? String, !err.isEmpty {
                let isUserCancel = err == "cancelled" || (fid.map { cancelledIncomingIDs.contains($0) } ?? false)
                if !isUserCancel {
                    lastError = err
                }
            }
            NotificationCenter.default.post(name: .stolnkIncomingDidChange, object: self)
            NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
        case "workspace.changed":
            NotificationCenter.default.post(name: .stolnkWorkspaceDidChange, object: self)
        default:
            break
        }
    }

    private func applySnapshotJSON(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        let wasRegistered = isRegistered
        let hadAccount = isLoggedIn

        name = obj["deviceName"] as? String
        lastError = obj["receiveError"] as? String
        if let wp = obj["workspacePrefs"] as? [String: Any] {
            if let v = wp["treeSharingEnabled"] as? Bool { treeSharingEnabled = v }
            if let v = wp["allowRemoteManage"] as? Bool { allowRemoteManage = v }
            if let v = wp["allowSubdirMkdir"] as? Bool { allowSubdirMkdir = v }
        }

        if let st = obj["receiveStatus"] as? [String: Any], let kind = st["kind"] as? String {
            switch kind {
            case "ready": status = .ready
            case "receiving": status = .receiving(progress: (st["progress"] as? Double) ?? 0)
            case "paused": status = .paused
            case "offline": status = .offline
            default: status = .connecting
            }
        }

        let decoder = JSONDecoder()
        if let v = obj["inboxes"], let d = try? JSONSerialization.data(withJSONObject: v),
           let parsed = try? decoder.decode([InboxSummary].self, from: d) { inboxes = parsed }
        if let v = obj["shares"], let d = try? JSONSerialization.data(withJSONObject: v),
           let parsed = try? decoder.decode([ShareSummary].self, from: d) { shares = parsed }
        if let v = obj["plan"], !(v is NSNull), let d = try? JSONSerialization.data(withJSONObject: v),
           let parsed = try? decoder.decode(PlanState.self, from: d) { plan = parsed }
        if let v = obj["account"], !(v is NSNull), let d = try? JSONSerialization.data(withJSONObject: v),
           let parsed = try? decoder.decode(AccountInfo.self, from: d) { account = parsed }
        else if obj["account"] is NSNull { account = nil }
        if let v = obj["accountDevices"], let d = try? JSONSerialization.data(withJSONObject: v),
           let parsed = try? decoder.decode([AccountDevice].self, from: d) { accountDevices = parsed }
        updateLanPresence()
        if let recvArr = obj["receivedFiles"] as? [[String: Any]] {
            recent = recvArr.compactMap { item -> LandedFile? in
                guard let fid = item["fileId"] as? String,
                      let fname = item["name"] as? String else { return nil }
                let path = (item["path"] as? String) ?? ""
                let size = (item["size"] as? Int) ?? Int((item["size"] as? Double) ?? 0)
                let inboxName = (item["inboxName"] as? String) ?? ""
                let senderName = (item["senderName"] as? String) ?? ""
                let senderVia = (item["senderVia"] as? String) ?? ""
                let landedAtMs = (item["landedAt"] as? Double) ?? Double((item["landedAt"] as? Int64) ?? 0)
                let receivedAt = landedAtMs > 0 ? Date(timeIntervalSince1970: landedAtMs / 1000.0) : Date()
                return LandedFile(
                    id: fid,
                    name: fname,
                    size: size,
                    inboxName: inboxName,
                    url: URL(fileURLWithPath: path),
                    receivedAt: receivedAt,
                    isExecutableLike: FileNameSanitizer.isExecutableLike(fname),
                    senderName: senderName,
                    senderVia: senderVia
                )
            }
        }
        if let sentArr = obj["recentSent"] as? [[String: Any]] {
            recentSent = sentArr.compactMap { item -> SentRecordItem? in
                guard let sid = item["id"] as? String,
                      let fname = item["filename"] as? String else { return nil }
                let size = (item["size"] as? Int) ?? Int((item["size"] as? Double) ?? 0)
                let target = (item["targetAddress"] as? String) ?? ""
                let transport = (item["transport"] as? String) ?? ""
                let sentAtMs = (item["sentAt"] as? Double) ?? Double((item["sentAt"] as? Int64) ?? 0)
                let sentAt = sentAtMs > 0 ? Date(timeIntervalSince1970: sentAtMs / 1000.0) : Date()
                let path = (item["path"] as? String) ?? ""
                return SentRecordItem(
                    id: sid,
                    filename: fname,
                    size: size,
                    targetAddress: target,
                    transport: transport,
                    sentAt: sentAt,
                    path: path.isEmpty ? nil : path
                )
            }
        }

        NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
        if wasRegistered != isRegistered {
            NotificationCenter.default.post(name: .stolnkRegistrationDidChange, object: self)
            if isRegistered {
                requestPushPermissionIfNeeded()
                Task { @MainActor [weak self] in
                    await self?.uploadPendingPushToken()
                }
            }
        }
        if hadAccount != isLoggedIn {
            NotificationCenter.default.post(name: .stolnkAccountDidChange, object: self)
        }
    }

    // MARK: - Commands routed to C++20 StolnkEngine

    func register(name chosen: String) async -> Bool {
        do {
            _ = try await engine?.dispatchAsync("register_device", params: ["name": NameRules.normalise(chosen)])
            requestPushPermissionIfNeeded()
            await uploadPendingPushToken()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func isNameAvailable(_ candidate: String) async -> Bool? {
        let normalised = NameRules.normalise(candidate)
        guard NameRules.problem(with: normalised) == nil else { return false }
        do {
            let data = try await engine?.dispatchAsync("name_available", params: ["name": normalised])
            return data?["available"] as? Bool
        } catch {
            // 问不出来时返回 nil（.unknown），不阻断提交，也绝不误报「已被占用」。
            return nil
        }
    }

    func clearSentHistory() async -> Bool {
        do {
            _ = try await engine?.dispatchAsync("clear_sent_records")
            recentSent = []
            NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func clearReceivedHistory() async -> Bool {
        do {
            _ = try await engine?.dispatchAsync("clear_received_files")
            recent = []
            NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func rename(to chosen: String) async throws {
        _ = try await engine?.dispatchAsync("rename_device", params: ["name": NameRules.normalise(chosen)])
    }

    func deleteAccount() async throws {
        _ = try await engine?.dispatchAsync("delete_device")
    }

    func sendFiles(
        target: String,
        paths: [String],
        password: String?,
        onProgress: @escaping @Sendable (Double, Double, TransferTransport) -> Void
    ) async throws {
        sendProgressHandler = onProgress
        defer { sendProgressHandler = nil }
        var params: [String: Any] = ["target": target, "paths": paths]
        if let password { params["password"] = password }
        let data = try await engine?.dispatchAsync("send_files", params: params) ?? [:]
        if let results = data["results"] as? [[String: Any]],
           let failed = results.first(where: { ($0["ok"] as? Bool) == false }) {
            let msg = (failed["errorMessage"] as? String) ?? "Send failed"
            throw NSError(domain: "StolnkEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    // MARK: - 文本

    /// 发一段文本到收件箱。走专用的文本通道：一次加密 HTTP 请求，没有传输记录、
    /// 没有 RTP/ICE 协商。发给本机时不走网络，只用本地记录模拟一来一回。
    func sendText(_ rawText: String, to rawTarget: String) async throws {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TextSendError.empty }
        guard text.utf8.count <= TextTransferStore.maxTextBytes else { throw TextSendError.tooLong }
        guard let parsed = parseTarget(rawTarget) else { throw TextSendError.invalidTarget }

        let shortTarget = shortAddress(parsed.label)
        let now = Date()

        // 发给自己：本机就是目标，别绕一圈网络。两条记录（发出 + 收到）都落本地，
        // 历史页因此和真实收到的一模一样。
        if isSelfTarget(shortTarget) {
            appendTextRecord(TextRecord(
                id: UUID(),
                text: text,
                sent: true,
                counterpart: shortTarget,
                date: now
            ))
            let received = TextRecord(
                id: UUID(),
                text: text,
                sent: false,
                counterpart: shortTarget,
                senderVia: "device",
                date: now
            )
            appendTextRecord(received)
            return
        }

        guard let engine else { throw TextSendError.engineUnavailable }
        let params: [String: Any] = [
            "target": parsed.label,
            "text": text,
            "prefer_lan": isOnSameLAN(name: shortTarget),
        ]
        do {
            _ = try await engine.dispatchAsync("send_text", params: params)
        } catch {
            throw TextSendError.server(error.localizedDescription)
        }

        appendTextRecord(TextRecord(
            id: UUID(),
            text: text,
            sent: true,
            counterpart: shortTarget,
            date: Date()
        ))
        // 发送成功不发通知——macOS 端已经去掉了发送提示。历史页自己会刷新。
    }

    var unreadMessageCount: Int {
        textStore.unreadCount
    }

    func textRecord(id: UUID) -> TextRecord? {
        textRecords.first { $0.id == id }
    }

    func markTextRecordRead(id: UUID) {
        guard textStore.markRead(id: id) else { return }
        textRecords = textStore.records
        NotificationCenter.default.post(
            name: .stolnkTextRecordsDidChange,
            object: self,
            userInfo: ["recordID": id.uuidString]
        )
        NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
    }

    func deleteTextRecord(id: UUID) {
        textStore.delete(id: id)
        textRecords = textStore.records
        NotificationCenter.default.post(
            name: .stolnkTextRecordsDidChange,
            object: self,
            userInfo: ["recordID": id.uuidString]
        )
        NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
    }

    private func appendTextRecord(_ record: TextRecord) {
        textStore.add(record)
        textRecords = textStore.records
        NotificationCenter.default.post(
            name: .stolnkTextRecordsDidChange,
            object: self,
            userInfo: ["recordID": record.id.uuidString]
        )
        // 文本不参与 `applySnapshotJSON`，但历史页和「我的」都挂在 state 通知上；
        // 补一发，文本一到这些界面就会重画。
        NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
    }

    private func postTextReceivedNotification(for record: TextRecord) {
        let content = UNMutableNotificationContent()
        if let sender = record.senderLabel() {
            content.title = R.Strings.receiveTextTitleFrom.formatted(sender)
        } else {
            content.title = R.Strings.textReceivedNotificationTitle.localizedString()
        }
        content.body = Self.textPreview(record.text)
        content.sound = .default
        content.userInfo = [
            TextNotificationPayload.kindKey: TextNotificationPayload.kindText,
            TextNotificationPayload.recordIDKey: record.id.uuidString,
        ]
        let request = UNNotificationRequest(
            identifier: "stolnk.text.\(record.id.uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    /// 通知里的正文预览：取第一行、去掉首尾空白，太长就截断。
    private static func textPreview(_ text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return String(text.prefix(120)) }
        return trimmed.count > 120 ? String(trimmed.prefix(120)) + "…" : trimmed
    }

    // MARK: - 目标解析

    func parseTarget(_ raw: String) -> (label: String, origin: URL)? {
        TargetAddress.parse(
            raw,
            defaultBaseHost: sendBaseHost,
            defaultScheme: sendScheme
        )
    }

    func shortAddress(_ address: String) -> String {
        TargetAddress.shortSubdomain(address, defaultBaseHost: sendBaseHost)
    }

    /// Stable local id so an iPhone that has an address but no email account
    /// can still announce itself on the LAN.
    private lazy var localLanDeviceID: String = {
        let key = "lan.localDeviceID"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let value = "ios-" + (UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString)
        UserDefaults.standard.set(value, forKey: key)
        return value
    }()

    private func updateLanPresence() {
        let currentDevice = accountDevices.first(where: { $0.isCurrent })
        let current = currentDevice?.deviceID ?? localLanDeviceID
        // 只广播短子域名，绝不能是完整收件箱 URL。没有账号时从收件地址
        // 反推名字，避免因为 `name` 为空而完全不公告。
        let advertisedName = name ?? currentDevice?.name ?? inbox?.url ?? inboxes.first?.url ?? ""
        let deviceShortName = shortAddress(advertisedName)
        guard !deviceShortName.isEmpty else {
            if lanDeviceID != nil {
                lanPresence.stop()
                lanDeviceID = nil
                lanDeviceName = nil
            }
            return
        }
        guard current != lanDeviceID || deviceShortName != lanDeviceName else { return }
        lanDeviceID = current
        lanDeviceName = deviceShortName
        if UIApplication.shared.applicationState != .background {
            lanPresence.start(deviceID: current, name: deviceShortName)
        } else {
            lanPresence.stop()
            // Forget the id/name so foregrounding starts the socket again.
            lanDeviceID = nil
            lanDeviceName = nil
        }
    }

    func isSelfTarget(_ target: String) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return name.caseInsensitiveCompare(target) == .orderedSame
    }

    /// 局域网直传的钩子。设备列表里找得到同名设备、且它被局域网探测标记过，
    /// 才让引擎优先直连；发给自己永远不算（见 `sendText` 的本机分支）。
    func isOnSameLAN(name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        guard let device = accountDevices.first(where: {
            $0.name?.caseInsensitiveCompare(name) == .orderedSame
        }) else { return false }
        guard !device.isCurrent else { return false }
        return sameLanDeviceIDs.contains(device.deviceID)
    }

    func incoming(in folder: URL) -> [IncomingTransfer] {
        let target = folder.standardizedFileURL.resolvingSymlinksInPath()
        return incoming.values.filter {
            $0.folder.standardizedFileURL.resolvingSymlinksInPath() == target
        }
    }

    func refreshIncoming() async { await poll() }
    func cancelIncoming(_ fileID: String) async {
        if cancelledIncomingIDs.count > 256 {
            cancelledIncomingIDs.removeAll()
        }
        cancelledIncomingIDs.insert(fileID)
        incoming.removeValue(forKey: fileID)
        if incoming.isEmpty { status = .ready }
        NotificationCenter.default.post(name: .stolnkIncomingDidChange, object: self)
        NotificationCenter.default.post(name: .stolnkStateDidChange, object: self)
        engine?.dispatch(command: ["type": "cancel_job", "job_id": fileID])
    }

    func requestPushPermissionIfNeeded() {
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            guard granted else { return }
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func updatePushToken(_ token: String) async {
        pendingPushToken = token
        await uploadPendingPushToken()
    }

    private func uploadPendingPushToken() async {
        guard isRegistered, let token = pendingPushToken else { return }
        do {
            _ = try await engine?.dispatchAsync(
                "register_push_token",
                params: ["token": token, "environment": Self.apnsEnvironment]
            )
        } catch {
            AppLogger.warning("上报 APNs token 失败：\(error.localizedDescription)")
        }
    }

    private func clearPushBadge() {
        Task {
            try? await UNUserNotificationCenter.current().setBadgeCount(0)
        }
    }

    func poll() async { _ = try? await engine?.dispatchAsync("poll_now") }
    func refreshInboxes() async { _ = try? await engine?.dispatchAsync("refresh_all") }
    func refreshPlan() async { _ = try? await engine?.dispatchAsync("refresh_all") }
    func refreshShares() async { _ = try? await engine?.dispatchAsync("refresh_all") }

    func sendEmailCode(email: String) async throws -> Int {
        let d = try await engine?.dispatchAsync("send_email_code", params: ["email": email]) ?? [:]
        return (d["expires_in"] as? Int) ?? (d["cooldown"] as? Int) ?? 60
    }

    func verifyEmailCode(email: String, code: String) async throws -> EmailVerifyResult {
        let d = try await engine?.dispatchAsync("verify_email_code", params: ["email": email, "code": code]) ?? [:]
        let raw = try JSONSerialization.data(withJSONObject: d)
        return try JSONDecoder().decode(EmailVerifyResult.self, from: raw)
    }

    func logoutAccount() async throws { _ = try await engine?.dispatchAsync("logout_account") }

    func refreshAccountOverview() async throws -> AccountOverview {
        _ = try await engine?.dispatchAsync("refresh_all")
        return AccountOverview(account: account, devices: accountDevices)
    }

    func verifyLifetime(transactionID: UInt64) async throws -> PlanState {
        let d = try await engine?.dispatchAsync("verify_lifetime", params: ["transaction_id": transactionID]) ?? [:]
        return try JSONDecoder().decode(PlanState.self, from: JSONSerialization.data(withJSONObject: d))
    }

    func verifyLegacyLifetime(transactionID: UInt64) async throws -> PlanState {
        try await verifyLifetime(transactionID: transactionID)
    }

    func verifySubscription(transactionID: UInt64) async throws -> PlanState {
        let d = try await engine?.dispatchAsync("verify_subscription", params: ["transaction_id": transactionID]) ?? [:]
        return try JSONDecoder().decode(PlanState.self, from: JSONSerialization.data(withJSONObject: d))
    }

    func createShare(
        file: URL,
        ttlHours: Double,
        maxDownloads: Int?,
        password: String?,
        code: String?
    ) async throws -> ShareHandle {
        var params: [String: Any] = ["path": file.path, "ttl_hours": ttlHours]
        if let maxDownloads { params["max_downloads"] = maxDownloads }
        if let password { params["password"] = password }
        if let code { params["code"] = code }
        let d = try await engine?.dispatchAsync("create_share", params: params) ?? [:]
        let raw = try JSONSerialization.data(withJSONObject: d)
        return try JSONDecoder().decode(ShareHandle.self, from: raw)
    }

    func restoreShare(_ share: ShareSummary, from file: URL) async throws {
        _ = try await engine?.dispatchAsync("restore_share", params: ["share_id": share.shareID, "path": file.path])
    }

    func isShareCodeAvailable(_ candidate: String, forShare shareID: String? = nil) async -> Bool? {
        ShareCodeRules.problem(with: candidate) == nil ? true : false
    }

    func setShareCode(_ share: ShareSummary, code: String) async throws {
        _ = try await engine?.dispatchAsync("update_share_code", params: ["share_id": share.shareID, "code": code])
    }

    func setSharePaused(_ share: ShareSummary, paused: Bool) async -> Bool {
        (try? await engine?.dispatchAsync("set_share_paused", params: ["share_id": share.shareID, "paused": paused])) != nil
    }

    func revokeShare(_ share: ShareSummary) async -> Bool {
        (try? await engine?.dispatchAsync("revoke_share", params: ["share_id": share.shareID])) != nil
    }

    func deleteShare(_ share: ShareSummary) async -> Bool {
        (try? await engine?.dispatchAsync("delete_share", params: ["share_id": share.shareID])) != nil
    }

    func shareSource(for share: ShareSummary) -> URL? { nil }
    func resume(_ inbox: InboxSummary) async -> Bool { await setPaused(inbox, paused: false) }

    func setPaused(_ inbox: InboxSummary, paused: Bool) async -> Bool {
        (try? await engine?.dispatchAsync("toggle_pause_inbox", params: ["inbox_id": inbox.inboxID, "paused": paused])) != nil
    }

    func setDisplayName(_ inbox: InboxSummary, to value: String) async throws {
        _ = try await engine?.dispatchAsync("update_inbox", params: ["inbox_id": inbox.inboxID, "display_name": value])
    }

    /// Server-enforced receive policies. nil clears a custom ceiling and falls
    /// back to the plan's.
    func updateInboxSettings(
        _ inbox: InboxSummary,
        senderScope: String? = nil,
        maxFileSize: Int64?? = nil,
        dailyBytes: Int64?? = nil
    ) async throws {
        var params: [String: Any] = ["inbox_id": inbox.inboxID]
        if let senderScope { params["sender_scope"] = senderScope }
        if let maxFileSize {
            params["max_file_size"] = maxFileSize.map { $0 as Any } ?? NSNull()
        }
        if let dailyBytes {
            params["daily_bytes"] = dailyBytes.map { $0 as Any } ?? NSNull()
        }
        _ = try await engine?.dispatchAsync("update_inbox", params: params)
        await refreshInboxes()
    }

    func clearTransfers(_ inbox: InboxSummary) async throws -> Int {
        _ = try await engine?.dispatchAsync("clear_inbox_transfers", params: ["inbox_id": inbox.inboxID])
        return 0
    }

    func folder(for inboxID: String) -> URL? { receiveFolder }
    func syncWorkspaceTree(force: Bool = false) {
        engine?.dispatch(command: ["type": "sync_workspace_tree", "force": force])
    }
    func setWorkspacePrefs(
        treeSharingEnabled: Bool? = nil,
        allowRemoteManage: Bool? = nil,
        allowSubdirMkdir: Bool? = nil
    ) async throws {
        var params: [String: Any] = [:]
        if let treeSharingEnabled { params["tree_sharing_enabled"] = treeSharingEnabled }
        if let allowRemoteManage { params["allow_remote_manage"] = allowRemoteManage }
        if let allowSubdirMkdir { params["allow_subdir_mkdir"] = allowSubdirMkdir }
        _ = try await engine?.dispatchAsync("set_workspace_prefs", params: params)
    }
    func setOrigin(_ url: URL) {}
    func resetOrigin() {}
    func handle(_ error: Error) { lastError = error.localizedDescription }
    func forgetDevice() {
        Task { _ = try? await engine?.dispatchAsync("delete_device") }
    }
}
