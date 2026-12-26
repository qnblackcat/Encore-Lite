import PhotosUI
import SwiftUI

// .continuousAndOrdered is iOS 17's: without it an app calls nothing and ends as its picker opens (Meta AI). iOS 16's picker
// reports once, at the end, so it is .ordered here, as in PhotosPickerCases.s. A file of its own, as PhotosPicker.h, which
// PhotosPickerStyle.swift is compiled with, cannot be read together with PhotosUI. Module _PhotosUI_SwiftUI.
extension PhotosPickerSelectionBehavior {
    @_silgen_name("$s015_PhotosUI_SwiftB00A23PickerSelectionBehaviorV20continuousAndOrderedACvgZ")
    public static func encoreContinuousAndOrdered() -> PhotosPickerSelectionBehavior { .ordered }
}
