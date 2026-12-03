import UIKit

/// 横屏播放器方向锁（老板 12-03：官方那样切横屏界面，不是竖屏里放大画面）。
///
/// SwiftUI App 没有可 override 的 rootVC，改走 AppDelegate 的
/// `application(_:supportedInterfaceOrientationsFor:)` 回调读这里的可变 mask。
/// 点横屏按钮 → lock() 锁横屏 + 请求几何更新；退出 → unlock() 恢复跟随系统。
/// 复用当前播放器、不新建页面，退出后状态清空，不影响其他页面逻辑。
final class DYOrientationLock {
    static let shared = DYOrientationLock()

    /// 当前允许方向。nonisolated 便于 AppDelegate 回调直接读（只在主线程写）。
    private static var _mask: UIInterfaceOrientationMask = [.portrait, .landscapeLeft, .landscapeRight]
    nonisolated static var currentMask: UIInterfaceOrientationMask { _mask }
    private static var _locked = false
    nonisolated static var isLocked: Bool { _locked }

    private init() {}

    @MainActor
    func lockLandscape() {
        guard !Self._locked else { return }
        Self._locked = true
        Self._mask = .landscapeRight
        apply()
    }

    @MainActor
    func unlock() {
        guard Self._locked else { return }
        Self._locked = false
        Self._mask = [.portrait, .landscapeLeft, .landscapeRight]
        apply()
    }

    @MainActor
    private func apply() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        // 顺序不能反：先让 rootVC 重算支持方向，再请求几何更新
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: Self._mask)) { _ in }
    }
}
