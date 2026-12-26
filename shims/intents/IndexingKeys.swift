import AppIntents
import CoreSpotlight
import CoreLocation
import Foundation

// EntityProperty's initializers with a Spotlight key are from iOS 18.4, which an app that needs that version calls without asking. Without
// them the property is an address of 0, and the app stops when it makes such an entity. iOS 16 has no search over entities, so the key is left out.

extension EntityProperty where Value.ValueType: AppEntity {
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0aC09ValueTypeRpzrlE11indexingKeyACyxGs07PartialH4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0aC09ValueTypeRpzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialI4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0aC09ValueTypeRpzrlE17customIndexingKeyACyxGSo017CSCustomAttributeI0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0aC09ValueTypeRpzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeJ0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType: AppEnum {
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0A4Enum9ValueTypeRpzrlE11indexingKeyACyxGs07PartialI4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0A4Enum9ValueTypeRpzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialJ4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0A4Enum9ValueTypeRpzrlE17customIndexingKeyACyxGSo017CSCustomAttributeJ0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A0A4Enum9ValueTypeRpzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeK0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == AttributedString {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation16AttributedStringV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialK4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation16AttributedStringV9ValueTypeRtzrlE5title11indexingKeyACyxGAD09LocalizedG8ResourceV_s07PartialL4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation16AttributedStringV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeL0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation16AttributedStringV9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD09LocalizedG8ResourceV_So017CSCustomAttributeM0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Bool {
    @_silgen_name("$s10AppIntents14EntityPropertyCAASb9ValueTypeRtzrlE11indexingKeyACyxGs07PartialH4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASb9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialI4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASb9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeI0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASb9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeJ0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == CLPlacemark {
    @_silgen_name("$s10AppIntents14EntityPropertyCAASo11CLPlacemarkC9ValueTypeRtzrlE11indexingKeyACyxGs07PartialI4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASo11CLPlacemarkC9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialJ4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASo11CLPlacemarkC9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeJ0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASo11CLPlacemarkC9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeK0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Date {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation4DateV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialJ4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation4DateV9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialK4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation4DateV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeK0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation4DateV9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeL0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == DateComponents {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation14DateComponentsV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialK4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation14DateComponentsV9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialL4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation14DateComponentsV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeL0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation14DateComponentsV9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeM0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Double {
    @_silgen_name("$s10AppIntents14EntityPropertyCAASd9ValueTypeRtzrlE11indexingKeyACyxGs07PartialH4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASd9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialI4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASd9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeI0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASd9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeJ0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Int {
    @_silgen_name("$s10AppIntents14EntityPropertyCAASi9ValueTypeRtzrlE11indexingKeyACyxGs07PartialH4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASi9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialI4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASi9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeI0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASi9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeJ0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Measurement<UnitDuration> {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo14NSUnitDurationCG9ValueTypeRtzrlE11indexingKeyACyxGs07PartialL4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo14NSUnitDurationCG9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialM4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo14NSUnitDurationCG9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeM0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo14NSUnitDurationCG9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeN0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Measurement<UnitEnergy> {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitEnergyCG9ValueTypeRtzrlE11indexingKeyACyxGs07PartialL4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitEnergyCG9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialM4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitEnergyCG9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeM0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitEnergyCG9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeN0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Measurement<UnitLength> {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitLengthCG9ValueTypeRtzrlE11indexingKeyACyxGs07PartialL4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitLengthCG9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialM4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitLengthCG9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeM0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitLengthCG9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeN0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Measurement<UnitMass> {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo10NSUnitMassCG9ValueTypeRtzrlE11indexingKeyACyxGs07PartialL4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo10NSUnitMassCG9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialM4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo10NSUnitMassCG9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeM0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo10NSUnitMassCG9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeN0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Measurement<UnitSpeed> {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo11NSUnitSpeedCG9ValueTypeRtzrlE11indexingKeyACyxGs07PartialL4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo11NSUnitSpeedCG9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialM4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo11NSUnitSpeedCG9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeM0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo11NSUnitSpeedCG9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeN0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Measurement<UnitTemperature> {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo17NSUnitTemperatureCG9ValueTypeRtzrlE11indexingKeyACyxGs07PartialL4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo17NSUnitTemperatureCG9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialM4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo17NSUnitTemperatureCG9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeM0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo17NSUnitTemperatureCG9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeN0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == Measurement<UnitVolume> {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitVolumeCG9ValueTypeRtzrlE11indexingKeyACyxGs07PartialL4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitVolumeCG9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialM4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitVolumeCG9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeM0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation11MeasurementVySo12NSUnitVolumeCG9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeN0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == String {
    @_silgen_name("$s10AppIntents14EntityPropertyCAASS9ValueTypeRtzrlE11indexingKeyACyxGs07PartialH4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASS9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialI4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASS9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeI0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAASS9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeJ0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == URL {
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation3URLV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialJ4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation3URLV9ValueTypeRtzrlE5title11indexingKeyACyxGAD23LocalizedStringResourceV_s07PartialK4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation3URLV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeK0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCAA10Foundation3URLV9ValueTypeRtzrlE5title17customIndexingKeyACyxGAD23LocalizedStringResourceV_So017CSCustomAttributeL0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == IntentCurrencyAmount {
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A20IntentCurrencyAmountV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialK4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A20IntentCurrencyAmountV9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialL4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A20IntentCurrencyAmountV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeL0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A20IntentCurrencyAmountV9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeM0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == IntentFile {
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A10IntentFileV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialJ4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A10IntentFileV9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialK4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A10IntentFileV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeK0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A10IntentFileV9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeL0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == IntentPaymentMethod {
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A19IntentPaymentMethodV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialK4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A19IntentPaymentMethodV9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialL4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A19IntentPaymentMethodV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeL0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A19IntentPaymentMethodV9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeM0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}
extension EntityProperty where Value.ValueType == IntentPerson {
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A12IntentPersonV9ValueTypeRtzrlE11indexingKeyACyxGs07PartialJ4PathCySo28CSSearchableItemAttributeSetCG_tcfC")
    public convenience init(indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A12IntentPersonV9ValueTypeRtzrlE5title11indexingKeyACyxG10Foundation23LocalizedStringResourceV_s07PartialK4PathCySo28CSSearchableItemAttributeSetCGtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, indexingKey _: PartialKeyPath<CSSearchableItemAttributeSet>) { self.init(title: title) }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A12IntentPersonV9ValueTypeRtzrlE17customIndexingKeyACyxGSo017CSCustomAttributeK0C_tcfC")
    public convenience init(customIndexingKey _: CSCustomAttributeKey) { self.init(title: "") }
    @_silgen_name("$s10AppIntents14EntityPropertyCA2A12IntentPersonV9ValueTypeRtzrlE5title17customIndexingKeyACyxG10Foundation23LocalizedStringResourceV_So017CSCustomAttributeL0CtcfC")
    public convenience init(encoreTitle title: LocalizedStringResource, customIndexingKey _: CSCustomAttributeKey) { self.init(title: title) }
}

// A parameter without a title is from iOS 18.
extension IntentParameter where Value.ValueType: AppEntity {
    @_silgen_name("$s10AppIntents15IntentParameterCA2A0A6Entity9ValueTypeRpzrlE5title11description7default07requestF6Dialog0k14DisambiguationL023inputConnectionBehaviorACyxG10Foundation23LocalizedStringResourceV_APSg09UnwrappedG0QzSgYtAA0cL0VSgAwA05InputoP0OYttcfC")
    private convenience init(ios16Title title: LocalizedStringResource, description: LocalizedStringResource?, default defaultValue: Value.UnwrappedType?,
                             requestValueDialog: IntentDialog?, requestDisambiguationDialog: IntentDialog?, inputConnectionBehavior: InputConnectionBehavior)
    @_silgen_name("$s10AppIntents15IntentParameterCA2A0A6Entity9ValueTypeRpzrlE11description7default07requestF6Dialog0j14DisambiguationK023inputConnectionBehaviorACyxG10Foundation23LocalizedStringResourceVSg_09UnwrappedG0QzSgAA0cK0VSgAvA05InputnO0OYttcfC")
    public convenience init(encoreDescription description: LocalizedStringResource?, defaultValue: Value.UnwrappedType?,
                            requestValueDialog: IntentDialog?, requestDisambiguationDialog: IntentDialog?, inputConnectionBehavior: InputConnectionBehavior) {
        self.init(ios16Title: "", description: description, default: defaultValue, requestValueDialog: requestValueDialog,
                  requestDisambiguationDialog: requestDisambiguationDialog, inputConnectionBehavior: inputConnectionBehavior)
    }
}
extension IntentParameter where Value.ValueType == Bool {
    @_silgen_name("$s10AppIntents15IntentParameterCAASb9ValueTypeRtzrlE5title11description7default11displayName07requestE6Dialog23inputConnectionBehaviorACyxG10Foundation23LocalizedStringResourceV_AOSg09UnwrappedF0QzSgYtSbAAE0c7DisplayK0VSgAA0cM0VSgAA05InputoP0OYttcfC")
    private convenience init(ios16Title title: LocalizedStringResource, description: LocalizedStringResource?, default defaultValue: Value.UnwrappedType?,
                             displayName: Bool.IntentDisplayName?, requestValueDialog: IntentDialog?, inputConnectionBehavior: InputConnectionBehavior)
    @_silgen_name("$s10AppIntents15IntentParameterCAASb9ValueTypeRtzrlE11description7default11displayName07requestE6Dialog23inputConnectionBehaviorACyxG10Foundation23LocalizedStringResourceVSg_09UnwrappedF0QzSgYtSbAAE0c7DisplayJ0VSgAA0cL0VSgAA05InputnO0OYttcfC")
    public convenience init(encoreDescription description: LocalizedStringResource?, defaultValue: Value.UnwrappedType?,
                            displayName: Bool.IntentDisplayName?, requestValueDialog: IntentDialog?, inputConnectionBehavior: InputConnectionBehavior) {
        self.init(ios16Title: "", description: description, default: defaultValue, displayName: displayName,
                  requestValueDialog: requestValueDialog, inputConnectionBehavior: inputConnectionBehavior)
    }
}
