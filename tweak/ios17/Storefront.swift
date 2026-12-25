import Foundation
import StoreKit

// Storefront.currency, which StoreKit itself has from iOS 18.4 on. Without it an app gets a stand-in that leaves the result unwritten,
// and takes what is in memory there for a currency. As Apple's own version for older systems, this asks the locale iOS 17 keeps.
extension Storefront {
    @_silgen_name("$s8StoreKit10StorefrontV13localeStorage10Foundation6LocaleVvg")
    func storedLocale() -> Locale

    @_silgen_name("$s8StoreKit10StorefrontV8currency10Foundation6LocaleV8CurrencyVSgvg")
    public func encoreCurrency() -> Locale.Currency? { storedLocale().currency }
}
