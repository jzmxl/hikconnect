import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// Tells when nobody has touched the screen for a while. It only looks on.
struct TouchWatch: UIViewRepresentable {
    let after: TimeInterval
    let onRest: () -> Void

    func makeUIView(context _: Context) -> Watcher { Watcher() }

    func updateUIView(_ view: Watcher, context _: Context) { (view.after, view.onRest) = (after, onRest) }

    static func dismantleUIView(_ view: Watcher, coordinator _: ()) { view.end() }

    final class Watcher: UIView {
        var after = 5.0
        var onRest = {}
        private let onlooker = Onlooker()
        private var timer: Timer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            end()
            guard let window else { return }
            onlooker.last = CACurrentMediaTime()
            window.addGestureRecognizer(onlooker)
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        }

        func end() {
            timer?.invalidate()
            timer = nil
            onlooker.view?.removeGestureRecognizer(onlooker)
        }

        private func look() {
            guard onlooker.touches == 0, CACurrentMediaTime() - onlooker.last > after, !isCovered else { return }
            onlooker.last = CACurrentMediaTime()
            onRest()
        }

        /// A sheet or an open menu belongs to the controls, and would go with them.
        private var isCovered: Bool {
            var next: UIResponder? = self, passed: [UIViewController] = []
            while let now = next {
                if let controller = now as? UIViewController {
                    // This screen is itself over another.
                    if let over = controller.presentedViewController, !passed.contains(where: { $0 === over }) { return true }
                    passed.append(controller)
                }
                next = now.next
            }
            return false
        }
    }

    private final class Onlooker: UIGestureRecognizer {
        var last = 0.0
        var touches = 0

        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesEnded = false
        }

        override func canPrevent(_: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by _: UIGestureRecognizer) -> Bool { false }
        override func touchesBegan(_ new: Set<UITouch>, with _: UIEvent) { note(new.count) }
        override func touchesMoved(_: Set<UITouch>, with _: UIEvent) { note(0) }
        override func touchesEnded(_ old: Set<UITouch>, with _: UIEvent) { note(-old.count) }
        override func touchesCancelled(_ old: Set<UITouch>, with _: UIEvent) { note(-old.count) }

        override func reset() {
            super.reset()
            touches = 0
        }

        private func note(_ change: Int) {
            touches = max(0, touches + change)
            last = CACurrentMediaTime()
            // Until it has failed, it would be given no more touches than these.
            if touches == 0 { state = .failed }
        }
    }
}
