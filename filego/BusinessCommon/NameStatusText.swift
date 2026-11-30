import Foundation
import StolnkCore

/**
 子域名（`ryan.stolnk.com` 的 `ryan`）现在的状态，给侧栏「我的」、收件设置、改名页共用。

 子域名归属不再区分是否会员，也不会过期释放，可随时修改。
 */
@MainActor
enum NameStatusText {
    struct Text {
        /// 一行里放得下的状态短语（正常状态下为空，侧栏只展示地址本身）。
        let short: String
        /// 一两句解释说明。
        let detail: String
        /// 是否会过期（目前已不再过期，恒为 false）。
        let expires: Bool
        /// 现在没有可用地址，需要设置（或重新设置）子域名。
        let needsName: Bool
    }

    static func make(environment: AppEnvironment) -> Text {
        let plan = environment.stolnk.plan
        let address = (environment.stolnk.inbox?.url ?? "")
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        let fallback = address.isEmpty
            ? (environment.stolnk.name ?? "") + environment.stolnk.nameSuffix
            : address
        guard let plan else {
            return Text(
                short: "", detail: R.Strings.nameStatusUnknown.localizedString(),
                expires: false, needsName: false)
        }
        // 兼容历史上已被旧逻辑释放过子域名的设备：提示重新设置一个新名字即可永久保留。
        if plan.addressActive == false {
            return Text(
                short: R.Strings.nameStatusExpired.localizedString(),
                detail: R.Strings.nameStatusExpiredDetail.localizedString(),
                expires: false, needsName: true)
        }
        return Text(
            short: "",
            detail: R.Strings.nameStatusLockedDetail.formatted(fallback),
            expires: false, needsName: false)
    }
}
