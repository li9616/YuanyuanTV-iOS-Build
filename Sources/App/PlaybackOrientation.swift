import SwiftUI
import UIKit

@MainActor
final class PlaybackOrientation: NSObject, UIApplicationDelegate, ObservableObject {
    private weak var playbackScene: UIWindowScene?
    private var allowed: UIInterfaceOrientationMask?
    private var original: UIInterfaceOrientationMask?

    func application(
        _ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        if let allowed, let playbackScene, window?.windowScene === playbackScene { return allowed }
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    func update(_ layout: PlaybackLayout) {
        guard layout.forcedWide != nil || layout.isLocked else {
            restore()
            return
        }
        guard
            let scene = playbackScene
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        else { return }
        let current = scene.interfaceOrientation
        let currentMask = mask(current)
        if playbackScene == nil { original = currentMask }
        playbackScene = scene
        let target: UIInterfaceOrientationMask
        if let wide = layout.lockedWide {
            target = wide == current.isLandscape ? currentMask : (wide ? .landscapeRight : .portrait)
        } else {
            target = layout.forcedWide == true ? .landscape : .portrait
        }
        allowed = target
        apply(target, to: scene)
    }

    func restore() {
        let scene = playbackScene
        playbackScene = nil
        allowed = nil
        if let scene, let original { apply(original, to: scene) }
        original = nil
    }

    private func mask(_ direction: UIInterfaceOrientation) -> UIInterfaceOrientationMask {
        switch direction {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .portraitUpsideDown: return .portraitUpsideDown
        default: return .portrait
        }
    }

    private func apply(_ mask: UIInterfaceOrientationMask, to scene: UIWindowScene) {
        var controller = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
        // The player's geometry handles windows where UIKit declines rotation.
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
    }
}
