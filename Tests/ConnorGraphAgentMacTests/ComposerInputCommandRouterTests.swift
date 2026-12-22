import AppKit
import Testing
@testable import ConnorGraphAgentMac

@MainActor
@Suite("Composer Input Command Router Tests")
struct ComposerInputCommandRouterTests {
    @Test func returnConfirmsPersonMentionPickerInsteadOfSubmitting() {
        var didSubmit = false
        var receivedCommand: PersonMentionKeyCommand?

        let router = ComposerInputCommandRouter()
        router.configuration = ComposerTextInputConfiguration(
            sendShortcut: "return",
            isPersonMentionPickerPresented: true,
            onSubmit: { didSubmit = true },
            onImportFiles: { _ in },
            onPersonMentionPickerKeyCommand: { receivedCommand = $0 },
            onAttachmentImportError: nil
        )

        let handled = router.handleInsertNewline(currentEvent: nil)

        #expect(handled == true)
        #expect(didSubmit == false)
        #expect(receivedCommand == .confirm)
    }

    @Test func arrowAndEscapeRouteToPersonMentionPickerWhenPresented() throws {
        var didSubmit = false
        var receivedCommands: [PersonMentionKeyCommand] = []

        let router = ComposerInputCommandRouter()
        router.configuration = ComposerTextInputConfiguration(
            sendShortcut: "return",
            isPersonMentionPickerPresented: true,
            onSubmit: { didSubmit = true },
            onImportFiles: { _ in },
            onPersonMentionPickerKeyCommand: { receivedCommands.append($0) },
            onAttachmentImportError: nil
        )

        let up = try #require(Self.keyEvent(keyCode: 126))
        let down = try #require(Self.keyEvent(keyCode: 125))
        let escape = try #require(Self.keyEvent(keyCode: 53))

        #expect(router.handleKeyDown(up) == true)
        #expect(router.handleKeyDown(down) == true)
        #expect(router.handleKeyDown(escape) == true)
        #expect(didSubmit == false)
        #expect(receivedCommands == [.moveUp, .moveDown, .cancel])
    }


    @Test func shiftReturnDoesNotConfirmPersonMentionPickerOrSubmit() throws {
        var personCommands: [PersonMentionKeyCommand] = []
        var didSubmit = false

        let router = ComposerInputCommandRouter()
        router.configuration = ComposerTextInputConfiguration(
            sendShortcut: "return",
            isPersonMentionPickerPresented: true,
            onSubmit: { didSubmit = true },
            onImportFiles: { _ in },
            onPersonMentionPickerKeyCommand: { personCommands.append($0) },
            onAttachmentImportError: nil
        )

        let event = try #require(Self.keyEvent(keyCode: 36, modifierFlags: .shift))
        let handled = router.handleInsertNewline(currentEvent: event)

        #expect(handled == false)
        #expect(didSubmit == false)
        #expect(personCommands.isEmpty)
    }

    @Test func noteModeReturnInsertsNewlineInsteadOfSubmitting() {
        var didSubmit = false
        let router = ComposerInputCommandRouter()
        router.configuration = ComposerTextInputConfiguration(
            sendShortcut: "return",
            onSubmit: { didSubmit = true },
            onImportFiles: { _ in },
            isNoteMode: true
        )

        let handled = router.handleInsertNewline(currentEvent: nil)

        #expect(handled == false)
        #expect(didSubmit == false)
    }

    @Test func noteModeCommandReturnDoesNotSubmitEither() throws {
        var didSubmit = false
        let router = ComposerInputCommandRouter()
        router.configuration = ComposerTextInputConfiguration(
            sendShortcut: "cmd-return",
            onSubmit: { didSubmit = true },
            onImportFiles: { _ in },
            isNoteMode: true
        )

        let event = try #require(Self.keyEvent(keyCode: 36, modifierFlags: .command))
        let handled = router.handleInsertNewline(currentEvent: event)

        #expect(handled == false)
        #expect(didSubmit == false)
    }

    @Test func noteModeStillConfirmsPickerWithReturn() {
        var didSubmit = false
        var receivedCommand: PersonMentionKeyCommand?
        let router = ComposerInputCommandRouter()
        router.configuration = ComposerTextInputConfiguration(
            sendShortcut: "return",
            isPersonMentionPickerPresented: true,
            onSubmit: { didSubmit = true },
            onImportFiles: { _ in },
            onPersonMentionPickerKeyCommand: { receivedCommand = $0 },
            isNoteMode: true
        )

        let handled = router.handleInsertNewline(currentEvent: nil)

        #expect(handled == true)
        #expect(didSubmit == false)
        #expect(receivedCommand == .confirm)
    }





    private static func keyEvent(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        )
    }
}
