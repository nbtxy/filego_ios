import Foundation
import StolnkCore

/// App 级依赖容器。基础服务集中创建，业务模块通过这里获取依赖。
@MainActor
final class AppEnvironment {
    let services: ServiceContainer
    let keyValueStore: KeyValueStore
    let stolnk: StolnkController
    let drive: LocalDriveStore
    let membership: MembershipService

    convenience init() {
        self.init(services: ServiceContainer.shared, keyValueStore: KeyValueStore.shared)
    }

    init(services: ServiceContainer, keyValueStore: KeyValueStore) {
        self.services = services
        self.keyValueStore = keyValueStore
        self.drive = LocalDriveStore()
        self.stolnk = StolnkController(receiveFolder: drive.root)
        self.membership = MembershipService(stolnk: stolnk)
        self.drive.onDirectoriesChanged = { [weak stolnk = self.stolnk] in
            stolnk?.syncWorkspaceTree()
        }

        services.register(stolnk, as: StolnkController.self)
    }
}
