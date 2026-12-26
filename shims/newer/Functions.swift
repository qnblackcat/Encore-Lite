// Single functions of iOS 17 to 18.4 that apps which need those versions call without asking.
import CoreML
import Foundation

extension MLShapedArray {                   // iOS 18's own version of what the protocol had since iOS 15
    @_silgen_name("$s6CoreML13MLShapedArrayVyACyxGSo07MLMultiD0CcfC")
    public init(encore multiArray: MLMultiArray) { self.init(converting: multiArray) }
}
// StoreKit: no links to other shops, and no offers to win back. Neither function looks at what it is asked about.
@_silgen_name("$s8StoreKit26ExternalPurchaseCustomLinkO10isEligibleSbvgZ")
public func encoreCustomLinkIsEligible() async -> Bool { false }
@_silgen_name("$s8StoreKit7ProductV16SubscriptionInfoV07RenewalE0V23eligibleWinBackOfferIDsSaySSGvg")
public func encoreWinBackOffers() -> [String] { [] }
// AppIntents: IndexedEntity.hideInSpotlight
@_silgen_name("$s10AppIntents13IndexedEntityPAAE15hideInSpotlightSbvg")
public func encoreHideInSpotlight() -> Bool { false }
