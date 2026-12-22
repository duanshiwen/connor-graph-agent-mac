import Foundation
import CoreGraphics

struct ComposerTextInputConfiguration {
    var sendShortcut: String
    var isPersonMentionPickerPresented: Bool = false
    var onSubmit: () -> Void
    var onImportFiles: ([URL]) -> Void
    var onPersonMentionPickerKeyCommand: ((PersonMentionKeyCommand) -> Void)? = nil
    var onAttachmentImportError: ((String) -> Void)?
    var onTextFileDropped: ((String) -> Void)?
    var isNoteMode: Bool = false

    static func empty() -> ComposerTextInputConfiguration {
        ComposerTextInputConfiguration(
            sendShortcut: "return",
            isPersonMentionPickerPresented: false,
            onSubmit: {},
            onImportFiles: { _ in },
            onPersonMentionPickerKeyCommand: nil,
            onAttachmentImportError: nil,
            onTextFileDropped: nil,
            isNoteMode: false
        )
    }
}
