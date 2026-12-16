import Foundation
import StolnkCore

/**
 一条文本记录：发出去的一段文本，或收到的一段文本。

 文本本身就是记录——不像文件还有磁盘上的路径可以事后去找，所以正文必须落在
 记录里。`sent` 而不是方向枚举，是为了让历史筛选能直接 `entry.sent == ...`。

 `nonisolated`：纯数据，默认的 MainActor 隔离会让 diffable 的条目类型不可用，
 也让后台解码多绕一层。见 `BusinessCommon/Models/Node.swift` 同样的理由。
 */
nonisolated struct TextRecord: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let text: String
    /// `true` 是发出去的；`false` 是收到的。
    let sent: Bool
    /// 发出时为目标短地址（如 `maya`）；收到时为发送者设备名（如 `macbook`），匿名来源为 nil。
    let counterpart: String?
    /// 收到时的发送来源类型：`device` / `web` / `curl`，发出或旧记录为 nil。
    let senderVia: String?
    let date: Date
    /// 收到的消息默认未读（`false`），点开查看后变为 `true`；发出的记录默认 `true`。
    var isRead: Bool

    init(
        id: UUID,
        text: String,
        sent: Bool,
        counterpart: String?,
        senderVia: String? = nil,
        date: Date,
        isRead: Bool? = nil
    ) {
        self.id = id
        self.text = text
        self.sent = sent
        self.counterpart = counterpart
        self.senderVia = senderVia
        self.date = date
        self.isRead = isRead ?? sent
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, sent, counterpart, senderVia, date, isRead
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        sent = try c.decode(Bool.self, forKey: .sent)
        counterpart = try c.decodeIfPresent(String.self, forKey: .counterpart)
        senderVia = try c.decodeIfPresent(String.self, forKey: .senderVia)
        date = try c.decode(Date.self, forKey: .date)
        // 旧版本落盘的数据没有 isRead 字段，默认按已读处理，避免升级后历史消息全部变未读。
        isRead = try c.decodeIfPresent(Bool.self, forKey: .isRead) ?? true
    }

    func senderLabel() -> String? {
        guard !sent else { return nil }
        return SenderSource(senderName: counterpart, senderVia: senderVia)?.localizedLabel
    }

    func fromSenderPhrase() -> String? {
        guard !sent else { return nil }
        return SenderSource(senderName: counterpart, senderVia: senderVia)?.localizedFromPhrase
    }
}

/// 文本发送的错误。文案与服务端无关的都在本地，服务端错误原样透出。
nonisolated enum TextSendError: LocalizedError {
    case empty
    case tooLong
    case invalidTarget
    case engineUnavailable
    case server(String)

    var errorDescription: String? {
        switch self {
        case .empty: return R.Strings.textEmpty.localizedString()
        case .tooLong: return R.Strings.textTooLong.localizedString()
        case .invalidTarget: return R.Strings.textInvalidTarget.localizedString()
        case .engineUnavailable: return R.Strings.textSendFailure.localizedString()
        case .server(let message): return message
        }
    }
}

/**
 本地通知与通知点击共用的负载键。

 控制器写、AppDelegate / SceneDelegate 读——两边各写一份字符串键迟早会拼错。
 只放不可变的常量与纯函数，所以 `nonisolated`。
 */
nonisolated enum TextNotificationPayload {
    static let kindKey = "stolnkKind"
    static let kindText = "text"
    static let recordIDKey = "recordID"

    static func recordID(from userInfo: [AnyHashable: Any]) -> UUID? {
        guard (userInfo[kindKey] as? String) == kindText,
              let raw = userInfo[recordIDKey] as? String else { return nil }
        return UUID(uuidString: raw)
    }
}

/**
 文本记录在 `UserDefaults` 里的存储，对齐 macOS 端 `TextTransferStore`。

 文本走专用的文本通道（`send_text` / `receive.text`），从不写进收件文件夹，
 所以也没有文件系统可以依赖，只能自己持久化。
 */
@MainActor
final class TextTransferStore {
    /// 单条文本的上限。与 macOS 端一致。
    static let maxTextBytes = 128 * 1024
    /// 最多保留多少条。历史页只读这里，超出就丢最旧的。
    static let maxRecords = 100

    private static let defaultsKey = "com.nbtxy.stolnk.textRecords.v1"

    private let defaults: UserDefaults
    private(set) var records: [TextRecord]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([TextRecord].self, from: data) {
            records = decoded
        } else {
            records = []
        }
    }

    func add(_ record: TextRecord) {
        records.insert(record, at: 0)
        if records.count > Self.maxRecords {
            records.removeLast(records.count - Self.maxRecords)
        }
        save()
    }

    var unreadCount: Int {
        records.reduce(0) { $0 + ((!$1.sent && !$1.isRead) ? 1 : 0) }
    }

    func record(id: UUID) -> TextRecord? {
        records.first { $0.id == id }
    }

    @discardableResult
    func markRead(id: UUID) -> Bool {
        guard let index = records.firstIndex(where: { $0.id == id }),
              !records[index].isRead else { return false }
        records[index].isRead = true
        save()
        return true
    }

    func delete(id: UUID) {
        let before = records.count
        records.removeAll { $0.id == id }
        guard records.count != before else { return }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
