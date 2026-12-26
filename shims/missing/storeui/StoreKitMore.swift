// StoreKit 2 members of iOS 17 and 18 on iOS 16's StoreKit (module StoreKit).
import StoreKit
import UIKit

// Period.s
@_silgen_name("encore_make_period")
private func makePeriod(_ unit: Product.SubscriptionPeriod.Unit, _ value: Int) -> Product.SubscriptionPeriod

extension Product.SubscriptionPeriod {
    public static var weekly: Product.SubscriptionPeriod { makePeriod(.week, 1) }
    public static var monthly: Product.SubscriptionPeriod { makePeriod(.month, 1) }
    public static var yearly: Product.SubscriptionPeriod { makePeriod(.year, 1) }
    public static var everyThreeDays: Product.SubscriptionPeriod { makePeriod(.day, 3) }
    public static var everyTwoWeeks: Product.SubscriptionPeriod { makePeriod(.week, 2) }
    public static var everyTwoMonths: Product.SubscriptionPeriod { makePeriod(.month, 2) }
    public static var everyThreeMonths: Product.SubscriptionPeriod { makePeriod(.month, 3) }
    public static var everySixMonths: Product.SubscriptionPeriod { makePeriod(.month, 6) }
}

extension Product {
    // iOS 16 finds the window to confirm in by itself.
    @MainActor public func purchase(confirmIn scene: some UIScene, options: Set<Product.PurchaseOption> = []) async throws -> Product.PurchaseResult { try await purchase(options: options) }
    @MainActor public func purchase(confirmIn viewController: UIViewController, options: Set<Product.PurchaseOption> = []) async throws -> Product.PurchaseResult { try await purchase(options: options) }
}

// MARK: Win-back offers: iOS 16 is never offered one

extension Product.SubscriptionInfo { public var winBackOffers: [Product.SubscriptionOffer] { [] } }
extension Product.SubscriptionOffer.OfferType { public static var winBack: Product.SubscriptionOffer.OfferType { .init(rawValue: "winBack") } }
extension StoreKit.Transaction.OfferType { public static var winBack: StoreKit.Transaction.OfferType { .init(rawValue: 4) } }
extension Message.Reason { public static var winBackOffer: Message.Reason { .init(rawValue: 3) } }
extension Product.PurchaseOption { public static func winBackOffer(_ offer: Product.SubscriptionOffer) -> Product.PurchaseOption { .quantity(1) } }

extension Product.SubscriptionInfo.Status {
    /// The status of every group the user has bought from.
    public static var all: AsyncStream<(groupID: String, statuses: [Product.SubscriptionInfo.Status])> {
        AsyncStream { continuation in
            let task = Task {
                var groups: [String] = []
                for await result in StoreKit.Transaction.all { if let id = result.unsafePayloadValue.subscriptionGroupID, !groups.contains(id) { groups.append(id) } }
                for id in groups { if let statuses = try? await Product.SubscriptionInfo.status(for: id) { continuation.yield((groupID: id, statuses: statuses)) } }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: Storefronts

@_silgen_name("swift_reflectionMirror_recursiveCount") private func fieldCount(_: Any.Type) -> Int
@_silgen_name("swift_reflectionMirror_recursiveChildOffset") private func fieldOffset(_: Any.Type, index: Int) -> Int

extension StoreKit.Transaction {
    /// iOS 16 keeps the storefront's country and number in the transaction, but has no Storefront for them.
    public var storefront: Storefront {
        var country = "USA", id = "143441"
        if let json = try? JSONSerialization.jsonObject(with: jsonRepresentation) as? [String: Any] {
            country = json["storefront"] as? String ?? country
            id = json["storefrontId"] as? String ?? (json["storefrontId"] as? NSNumber)?.stringValue ?? id
        }
        let place = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<Storefront>.size, alignment: MemoryLayout<Storefront>.alignment)
        defer { place.deallocate() }
        memset(place, 0, MemoryLayout<Storefront>.size)
        // Two strings, in the order StoreKit declares them: countryCode, id.
        for (index, text) in [country, id].enumerated() where index < fieldCount(Storefront.self) {
            (place + fieldOffset(Storefront.self, index: index)).bindMemory(to: String.self, capacity: 1).initialize(to: text)
        }
        return place.bindMemory(to: Storefront.self, capacity: 1).move()
    }
}

// Storefront.currency is StoreKit's own from iOS 18.4 on. Without it an app gets a stand-in that leaves the result unwritten,
// and takes what is in memory there for a currency (Meta AI ends after signing in). A storefront has its country as three
// letters here, so the currency is that of the region, which Locale knows by its two letters.
@_silgen_name("uloc_getISO3Country") private func iso3Country(_ locale: UnsafePointer<CChar>) -> UnsafePointer<CChar>

extension Storefront {
    @_silgen_name("$s8StoreKit10StorefrontV8currency10Foundation6LocaleV8CurrencyVSgvg")
    public func encoreCurrency() -> Locale.Currency? {
        let country = countryCode
        guard let region = NSLocale.isoCountryCodes.first(where: { String(cString: iso3Country("_" + $0)) == country }) else { return nil }
        return Locale(identifier: "en_" + region).currency
    }
}

extension ExternalPurchase { public static var canPresent: Bool { get async { false } } }
