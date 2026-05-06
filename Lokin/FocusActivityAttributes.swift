import ActivityKit
import Foundation

@available(iOS 16.1, *)
struct LokinFocusActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let sessionStartedAt: Date
        let sessionEndsAt: Date
        let pickupCountThisSession: Int
        let totalPickupCount: Int
        let statusText: String
        let pickupDetected: Bool
    }

    let sessionName: String
}
