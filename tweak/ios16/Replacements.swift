// What iOS 16 has itself but does wrong. The patcher lets apps use these instead: they have Apple's name with $E in place of $s.
import Foundation
import PhotosUI

extension AttributedSubstring {
    /// iOS 16's own looks for a "\r" before the "\n" that ends the range, and stops the app when that "\n" is the first
    /// character of the string. Replacing what the "\n" has comes to the same and does not look.
    @_silgen_name("$E10Foundation19AttributedSubstringV13setAttributesyyAA18AttributeContainerVF")
    public mutating func extra_setAttributes(_ attributes: AttributeContainer) {
        if startIndex == base.startIndex, characters.elementsEqual("\n"), let old = runs.first?.attributes {
            replaceAttributes(old, with: attributes)
        } else {
            setAttributes(attributes)
        }
    }
}

// iOS 16's URL.query(percentEncoded:) and the like stop the app where the URL has no such part, or one that cannot be decoded,
// instead of returning nil. So the part is looked for first, and decoded here.
extension URL {
    private func part(_ component: CFURLComponentType, _ percentEncoded: Bool, _ system: (Bool) -> String?) -> String? {
        guard CFURLCanBeDecomposed(self as CFURL), CFURLGetByteRangeForComponent(self as CFURL, component, nil).location != kCFNotFound else { return nil }
        let encoded = system(true)
        return percentEncoded ? encoded : encoded?.removingPercentEncoding
    }

    @_silgen_name("$E10Foundation3URLV4path14percentEncodedSSSb_tF")
    public func extra_path(percentEncoded: Bool) -> String { part(.path, percentEncoded) { path(percentEncoded: $0) } ?? "" }

    @_silgen_name("$E10Foundation3URLV5query14percentEncodedSSSgSb_tF")
    public func extra_query(percentEncoded: Bool) -> String? { part(.query, percentEncoded) { query(percentEncoded: $0) } }

    @_silgen_name("$E10Foundation3URLV4host14percentEncodedSSSgSb_tF")
    public func extra_host(percentEncoded: Bool) -> String? { part(.host, percentEncoded) { host(percentEncoded: $0) } }

    @_silgen_name("$E10Foundation3URLV4user14percentEncodedSSSgSb_tF")
    public func extra_user(percentEncoded: Bool) -> String? { part(.user, percentEncoded) { user(percentEncoded: $0) } }

    @_silgen_name("$E10Foundation3URLV8password14percentEncodedSSSgSb_tF")
    public func extra_password(percentEncoded: Bool) -> String? { part(.password, percentEncoded) { password(percentEncoded: $0) } }

    @_silgen_name("$E10Foundation3URLV8fragment14percentEncodedSSSgSb_tF")
    public func extra_fragment(percentEncoded: Bool) -> String? { part(.fragment, percentEncoded) { fragment(percentEncoded: $0) } }
}

@_silgen_name("extraEmbedPicker") private func extraEmbedPicker()       // Pictures.mm

extension PHPickerConfiguration {
    /// An app that takes the picker's Cancel and Add away wants to hear of each photo at once.
    @_silgen_name("$E8PhotosUI21PHPickerConfigurationV20disabledCapabilitiesSo0cF0Vvs")
    public mutating func extra_setDisabledCapabilities(_ capabilities: Int) {
        if capabilities & 8 != 0 { extraEmbedPicker() }                 // selectionActions
    }
}
