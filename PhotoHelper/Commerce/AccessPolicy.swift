import Foundation

enum AccessStatus: Equatable {
    case unknown
    case unactivated
    case trial(expiresAt: Date)
    case expired
    case unlocked
    case deviceTesting

    var allowsOrganizing: Bool {
        switch self {
        case .trial, .unlocked, .deviceTesting: return true
        default: return false
        }
    }
}

/// Only the StoreKit adapter may turn a verified transaction into an entitlement.
struct AccessTransaction: Equatable {
    var productID: String
    var originalPurchaseDate: Date
    var revocationDate: Date? = nil
    var isFamilyShared = false
}

enum AccessPolicy {
    static let trialProductID = "com.qar.photohelper.trial.7days"
    static let fullProductID = "com.qar.photohelper.lifetime"
    static let trialDuration: TimeInterval = 7 * 24 * 60 * 60

    static func status(for transactions: [AccessTransaction], at now: Date) -> AccessStatus {
        let purchases = transactions.filter { $0.productID == fullProductID }
        if purchases.contains(where: { $0.revocationDate == nil }) { return .unlocked }

        let trials = transactions.filter { $0.productID == trialProductID && !$0.isFamilyShared }
        guard let start = trials.map(\.originalPurchaseDate).min() else {
            return purchases.isEmpty ? .unactivated : .expired
        }
        let end = start.addingTimeInterval(trialDuration)
        guard trials.contains(where: { $0.revocationDate == nil }), now < end else { return .expired }
        return .trial(expiresAt: end)
    }
}
