// The rest of ImagePlayground. The package's EncoreGaps (tweak/helpers) has it too, in a module of the same name. Apps that need iOS 18.1 ask
// ImagePlaygroundViewController.isAvailable, without asking for iOS 18.1 first. There is no image generation here, so that is false, and
// a controller that is shown nevertheless is cancelled.
import CoreGraphics
import Foundation
import PencilKit
import SwiftUI
import UIKit

public struct ImagePlaygroundConcept {
    let text: String
    public static func text(_ text: String) -> ImagePlaygroundConcept { Self(text: text) }
    public static func extracted(from text: String, title: String? = nil) -> ImagePlaygroundConcept { Self(text: title ?? text) }
    public static func drawing(_ drawing: PKDrawing) -> ImagePlaygroundConcept { Self(text: "") }
    public static func image(_ image: CGImage) -> ImagePlaygroundConcept { Self(text: "") }
    public static func image(_ url: URL) -> ImagePlaygroundConcept? { Self(text: "") }
}

@objc @MainActor @preconcurrency public class ImagePlaygroundViewController: UIViewController {
    @objc(ImageGenerationViewControllerDelegate) public protocol Delegate: NSObjectProtocol {
        @objc @MainActor func imagePlaygroundViewController(_ imagePlaygroundViewController: ImagePlaygroundViewController, didCreateImageAt imageURL: URL)
        @MainActor @objc optional func imagePlaygroundViewControllerDidCancel(_ imagePlaygroundViewController: ImagePlaygroundViewController)
    }
    @objc public var sourceImage: UIImage?
    @objc weak public var delegate: (any ImagePlaygroundViewController.Delegate)?
    public var concepts: [ImagePlaygroundConcept] = []
    @objc public convenience dynamic init() { self.init(nibName: nil, bundle: nil) }
    override init(nibName: String?, bundle: Bundle?) { super.init(nibName: nibName, bundle: bundle) }
    required init?(coder: NSCoder) { super.init(coder: coder) }
    @objc override dynamic public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let cancel = delegate?.imagePlaygroundViewControllerDidCancel { cancel(self) } else { dismiss(animated: true) }
    }
}
extension ImagePlaygroundViewController {
    @objc(available) nonisolated dynamic public class var isAvailable: Bool { @objc get { false } }
}

extension View {
    @MainActor @preconcurrency public func imagePlaygroundSheet(isPresented: Binding<Bool>, concepts: [ImagePlaygroundConcept] = [], sourceImage: Image? = nil,
        onCompletion: @escaping (URL) -> Void, onCancellation: (() -> Void)? = nil) -> some View { modifier(NoSheet(isPresented: isPresented, onCancellation: onCancellation)) }
    @MainActor @preconcurrency public func imagePlaygroundSheet(isPresented: Binding<Bool>, concepts: [ImagePlaygroundConcept] = [], sourceImageURL: URL,
        onCompletion: @escaping (_ url: URL) -> Void, onCancellation: (() -> Void)? = nil) -> some View { modifier(NoSheet(isPresented: isPresented, onCancellation: onCancellation)) }
    @MainActor @preconcurrency public func imagePlaygroundSheet(isPresented: Binding<Bool>, concept: String, sourceImageURL: URL,
        onCompletion: @escaping (_ url: URL) -> Void, onCancellation: (() -> Void)? = nil) -> some View { modifier(NoSheet(isPresented: isPresented, onCancellation: onCancellation)) }
}
struct NoSheet: ViewModifier {
    let isPresented: Binding<Bool>, onCancellation: (() -> Void)?
    func body(content: Content) -> some View {
        content.onAppear(perform: cancel).onChange(of: isPresented.wrappedValue) { if $0 { cancel() } }
    }
    func cancel() { if isPresented.wrappedValue { isPresented.wrappedValue = false; onCancellation?() } }
}
