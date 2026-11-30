import CoreGraphics
import SwiftUI
import UIKit

/// Full-stage UIKit gesture surface active during Focus Touch Mode.
/// Coordinates single-tap (focus & expose) and long-press (AE/AF lock) using
/// `tap.require(toFail: longPress)` so lifting a finger after locking AE/AF
/// never fires a trailing tap that immediately unlocks it.
struct CameraFocusGestureView: UIViewRepresentable {
    let onWindowTap: (CGPoint) -> Void
    let onWindowLongPress: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = false

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.5
        longPress.allowableMovement = 12
        longPress.cancelsTouchesInView = true

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = true
        tap.require(toFail: longPress)

        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject {
        var parent: CameraFocusGestureView

        init(parent: CameraFocusGestureView) {
            self.parent = parent
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let window = recognizer.view?.window else { return }
            let location = recognizer.location(in: window)
            let generator = UIImpactFeedbackGenerator(style: .light)
            generator.impactOccurred()
            parent.onWindowTap(location)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began,
                  let window = recognizer.view?.window else { return }
            let location = recognizer.location(in: window)
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.impactOccurred()
            parent.onWindowLongPress(location)
        }
    }
}
