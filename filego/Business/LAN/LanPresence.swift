import Foundation

/// 局域网中发现的同应用设备（由 `stolnk-core` 统一的 LanPresence 引擎发现）。
/// `name` 是对方设备的短子域名（不含 `.stolnk.com`），旧版本只广播 deviceID 时为 nil。
struct LanPeer: Identifiable, Hashable {
    let deviceID: String
    let name: String?

    var id: String { deviceID }
}
