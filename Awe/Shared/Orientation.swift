// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// 直板手机的方向：平时锁竖屏；正看着横屏视频时放开，转手机或点「全屏观看」就横过来。
/// Duo 和 iPad 宽着放有自己的布局，方向交给系统，这里一概不管
@MainActor
final class Orientation {
    static let shared = Orientation()
    private init() {}

    /// 正开着、允许横过来的页面。前后两页交接时谁先谁后都不会互相盖掉
    private var pages: Set<UUID> = []

    private var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
            ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
    }

    /// Duo 也算 phone，只能看屏幕形状：它内外两块屏长宽比都不到 1.5，直板机最矮的也有 1.77
    var isSlab: Bool {
        #if DEBUG
        if DebugFrame.size != nil { return true }
        #endif
        guard UIDevice.current.userInterfaceIdiom == .phone, let size = scene?.screen.nativeBounds.size, size.width > 0, size.height > 0 else { return false }
        return max(size.width, size.height) / min(size.width, size.height) > 1.7
    }

    var mask: UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad { return .all }
        return isSlab && pages.isEmpty ? .portrait : .allButUpsideDown
    }

    func allowLandscape(_ on: Bool, for page: UUID) {
        let was = mask
        if on { pages.insert(page) } else { pages.remove(page) }
        if mask != was { scene?.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
    }

    /// 点按钮进出全屏。系统开着竖屏锁定也照转，之后再转手机仍然跟着手机走
    func turn(landscape: Bool) {
        guard isSlab else { return }
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { _ in }
    }
}

/// 只为了把 supportedInterfaceOrientations 交给 Orientation
final class AweAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Orientation.shared.mask }
    }
}
