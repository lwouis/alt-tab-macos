import Foundation

struct KeyRepeatTiming {
    let delay: TimeInterval
    let interval: TimeInterval

    init(initial: String?, repeatRate: String?) {
        // macOS stores sixtieths of a second even on 120 Hz displays. Zero disables the delay.
        func seconds(_ text: String?, fallback: Double) -> TimeInterval {
            guard let text, let ticks = Double(text), ticks >= 0,
                  ticks / 60 < Double(Int.max) / 1e9 else { return fallback / 60 }
            return ticks / 60
        }
        delay = seconds(initial, fallback: 25)
        interval = seconds(repeatRate, fallback: 6)
    }
}

enum KeyRepeatPolicy {
    static let missedVisibleSignalBudget: TimeInterval = 1

    static let minimumLateBudget: TimeInterval = 0.02

    static func lateBudget(_ repeatRate: TimeInterval) -> TimeInterval {
        max(repeatRate, minimumLateBudget)
    }

    // Carbon can lose key-up. The physical key still reads as held under Secure Input (#6075).
    static func shouldStop(shortcutIsUp: Bool, keyIsPhysicallyDown: Bool?, holdModifierIsReleased: Bool) -> Bool {
        shortcutIsUp || keyIsPhysicallyDown == false || holdModifierIsReleased
    }

    static func shouldApplyArtificialRepeat(now: TimeInterval, sampledAt: TimeInterval, armedAt: TimeInterval,
                                            panelBecameVisibleAt: TimeInterval?, panelShownAt: TimeInterval?,
                                            initialDelay: TimeInterval, repeatRate: TimeInterval) -> Bool {
        if now - sampledAt >= lateBudget(repeatRate) { return false }
        // WindowServer only sends ordered-in for subscribed windows. The switcher panel is outside that set.
        if let anchor = panelBecameVisibleAt ?? panelShownAt {
            return now - anchor >= initialDelay
        }
        return now - armedAt >= initialDelay + missedVisibleSignalBudget
    }
}
