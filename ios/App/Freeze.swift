#if DEBUG
import Foundation

/// Reports when the screen stops responding, for the tests to look into while it lasts.
enum Freeze {
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var isIn = false
        var hasCome: Bool {
            get { lock.withLock { isIn } }
            set { lock.withLock { isIn = newValue } }
        }
    }

    /// On a thread of its own, since everything else may be stuck too.
    static func watch() {
        let thread = Thread {
            while true {
                let answer = Answer(), asked = Date.now
                DispatchQueue.main.async { answer.hasCome = true }
                var isFrozen = false, longest = 0.0
                while !answer.hasCome {
                    let slept = Date.now
                    Thread.sleep(forTimeInterval: 0.1)
                    longest = max(longest, Date.now.timeIntervalSince(slept))
                    if !isFrozen, Date.now.timeIntervalSince(asked) > 4 {
                        isFrozen = true
                        log.notice("frozen")
                    }
                }
                if isFrozen { log.notice("thawed after \(Date.now.timeIntervalSince(asked)) s, at most \(longest) s between looks") }
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }
}
#endif
