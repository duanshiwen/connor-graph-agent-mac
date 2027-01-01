import SwiftUI
import Vision
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
import PhotosUI
#endif

@MainActor public protocol LedgerVoiceSource: AnyObject {
    func beginLedgerVoice(_ update:@escaping @MainActor @Sendable (String)->Void,
                          failure:@escaping @MainActor @Sendable (String)->Void)
    func stopLedgerVoice()
}

enum LedgerImageReader {
    static func recognize(_ data:Data) throws -> String {
        guard !data.isEmpty, data.count <= 25*1024*1024 else { throw AccountLedgerError.invalid("请使用 25 MB 以内的账单图片。") }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans","en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(data:data,options:[:]).perform([request])
        let text = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator:"\n") ?? ""
        guard !text.isEmpty else { throw AccountLedgerError.invalid("没能识别图片文字，请重新拍照或手填。") }
        return text
    }
}

#if os(iOS)
struct LedgerCamera: UIViewControllerRepresentable {
    let finish: (Data?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context:Context) -> UIImagePickerController {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.delegate = context.coordinator
        return camera
    }
    func updateUIViewController(_ controller:UIImagePickerController,context:Context) {}
    final class Coordinator:NSObject,UIImagePickerControllerDelegate,UINavigationControllerDelegate {
        let finish:(Data?) -> Void
        init(_ finish:@escaping (Data?) ->Void) { self.finish = finish }
        func imagePickerControllerDidCancel(_ picker:UIImagePickerController) { finish(nil) }
        func imagePickerController(_ picker:UIImagePickerController,didFinishPickingMediaWithInfo info:[UIImagePickerController.InfoKey:Any]) {
            let image = info[.originalImage] as? UIImage
            finish(image?.jpegData(compressionQuality:0.9))
        }
    }
}
#endif
