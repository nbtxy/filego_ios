import CryptoKit
import Foundation
import StolnkCore

/// 确定性 UUID 派生，兼容 `stolnk-core` 服务端生成的非 UUID `messageId`。
nonisolated func deterministicTextUUID(from raw: String) -> UUID {
    if let parsed = UUID(uuidString: raw) {
        return parsed
    }
    let digest = Array(SHA256.hash(data: Data(raw.utf8)))
    return UUID(uuid: (
        digest[0], digest[1], digest[2], digest[3],
        digest[4], digest[5], digest[6], digest[7],
        digest[8], digest[9], digest[10], digest[11],
        digest[12], digest[13], digest[14], digest[15]
    ))
}

/**
 一条文本记录：发出去的一段文本，或收到的一段文本。
 权威持久化已统一收拢至 `stolnk-core` 的 SQLite WAL `text_messages` 表。
 */
nonisolated struct TextRecord: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let storageID: String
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
        storageID: String? = nil,
        text: String,
        sent: Bool,
        counterpart: String?,
        senderVia: String? = nil,
        date: Date,
        isRead: Bool? = nil
    ) {
        self.id = id
        self.storageID = storageID ?? id.uuidString
        self.text = text
        self.sent = sent
        self.counterpart = counterpart
        self.senderVia = senderVia
        self.date = date
        self.isRead = isRead ?? sent
    }

    private enum CodingKeys: String, CodingKey {
        case id, storageID, text, sent, counterpart, senderVia, date, isRead
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(UUID.self, forKey: .id)
        id = decodedID
        storageID = try c.decodeIfPresent(String.self, forKey: .storageID) ?? decodedID.uuidString
        text = try c.decode(String.self, forKey: .text)
        sent = try c.decode(Bool.self, forKey: .sent)
        counterpart = try c.decodeIfPresent(String.self, forKey: .counterpart)
        senderVia = try c.decodeIfPresent(String.self, forKey: .senderVia)
        date = try c.decode(Date.self, forKey: .date)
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

/// 常量与一次性旧 `UserDefaults` 数据迁移辅助；不再向 `UserDefaults` 写入大体积文本历史。
nonisolated enum TextTransferStore {
    static let maxTextBytes = 128 * 1024
    static let maxRecords = 100

    private static let legacyDefaultsKey = "com.nbtxy.stolnk.textRecords.v1"

    static func drainLegacyRecords(defaults: UserDefaults = .standard) -> [TextRecord] {
        guard let data = defaults.data(forKey: legacyDefaultsKey),
              let decoded = try? JSONDecoder().decode([TextRecord].self, from: data) else {
            return []
        }
        defaults.removeObject(forKey: legacyDefaultsKey)
        return decoded
    }
}
