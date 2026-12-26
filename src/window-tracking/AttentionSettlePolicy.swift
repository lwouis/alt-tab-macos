import Foundation

enum AttentionSettlePolicy {
    // Consecutive raises were observed 150 ms apart. A document handing focus to a sibling produced replies 310 ms apart.
    static let userSettle: TimeInterval = 0.06
    static let programmaticSettle: TimeInterval = 0.4
    static let recentInputHorizon: TimeInterval = 0.5

    static func settle(recentInputAge: TimeInterval) -> TimeInterval {
        recentInputAge <= recentInputHorizon ? userSettle : programmaticSettle
    }

    struct Scheduled {
        let offer: SemanticAttentionOffer
        let deadline: DispatchTime

        init(_ offer: SemanticAttentionOffer, delay: TimeInterval, now: DispatchTime = .now()) {
            self.offer = offer
            deadline = now + delay
        }
    }
}
