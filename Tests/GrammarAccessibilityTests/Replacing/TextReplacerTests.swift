import ApplicationServices
import Foundation
import Testing
@testable import GrammarAccessibility

/// A text field and the clipboard of the app that owns it. Each switch is a way real apps misbehave.
@MainActor
private final class FakeApp: ReplacementTarget, ClipboardPasting {
    enum Write {
        case applies
        case ignored
        case garbles
        case unsupported
    }

    var text: String?
    var selectionError = AXError.success
    var honoursSelection = true
    var reportsSelection = true
    var write = Write.applies
    var canPaste = true
    var pasteLands = true

    private(set) var selection = NSRange(location: 0, length: 0)
    private(set) var writes: [String] = []
    private(set) var pastes: [String] = []
    private(set) var restores = 0
    private(set) var geometryInvalidations = 0

    let processID: pid_t = 42
    let logName = "AXTextArea in com.example.app"

    init(_ text: String?) {
        self.text = text
    }

    func readText() -> String? { text }
    func selectedRange() -> NSRange? { reportsSelection ? selection : nil }
    func invalidateGeometry() { geometryInvalidations += 1 }

    func setSelectedRange(_ range: NSRange) -> AXError {
        guard selectionError == .success else { return selectionError }
        if honoursSelection { selection = range }
        return .success
    }

    func setSelectedText(_ text: String) -> AXError {
        writes.append(text)
        switch write {
        case .applies: type(text)
        case .ignored: break
        case .garbles: type(text + "?")
        case .unsupported: return .attributeUnsupported
        }
        return .success
    }

    func paste(_ string: String, intoProcess pid: pid_t) -> Bool {
        guard canPaste else { return false }
        pastes.append(string)
        if pasteLands { type(string) }
        return true
    }

    func scheduleRestore() { restores += 1 }

    private func type(_ string: String) {
        guard let current = text else { return }
        text = (current as NSString).replacingCharacters(in: selection, with: string)
    }
}

@Suite("Replacing text in another app")
@MainActor
struct TextReplacerTests {
    private let has = NSRange(location: 2, length: 3)

    private func replaceHas(in app: FakeApp, using replacer: AXTextReplacer? = nil) -> Bool {
        (replacer ?? AXTextReplacer(paster: app)).replace(has, with: "have", in: app)
    }

    @Test func aWriteTheAppAcceptsReplacesTheRange() {
        let app = FakeApp("I has a cat.")
        #expect(replaceHas(in: app))
        #expect(app.text == "I have a cat.")
        #expect(app.selection == NSRange(location: 6, length: 0))
        #expect(app.geometryInvalidations == 1)
        #expect(app.pastes.isEmpty)
    }

    @Test func anUnreadableFieldIsLeftAlone() {
        let app = FakeApp(nil)
        #expect(!replaceHas(in: app))
        #expect(app.writes.isEmpty)
        #expect(app.pastes.isEmpty)
    }

    @Test func aRangeOutsideTheTextIsRefused() {
        let app = FakeApp("I")
        #expect(!replaceHas(in: app))
        #expect(app.text == "I")
        #expect(app.writes.isEmpty)
        #expect(app.pastes.isEmpty)
    }

    @Test(arguments: [AXError.attributeUnsupported, .invalidUIElement, .illegalArgument])
    func nothingIsWrittenWhenTheAppRefusesTheSelection(error: AXError) {
        let app = FakeApp("I has a cat.")
        app.selectionError = error
        #expect(!replaceHas(in: app))
        #expect(app.text == "I has a cat.")
        #expect(app.writes.isEmpty)
        #expect(app.pastes.isEmpty)
    }

    // Writing now would replace whatever the app has selected instead of the mistake.
    @Test func nothingIsWrittenWhenTheSelectionDoesNotMove() {
        let app = FakeApp("I has a cat.")
        app.honoursSelection = false
        #expect(!replaceHas(in: app))
        #expect(app.text == "I has a cat.")
        #expect(app.writes.isEmpty)
        #expect(app.pastes.isEmpty)
    }

    @Test func anAppThatDoesNotReportItsSelectionIsTrustedWhenItAcceptsTheRange() {
        let app = FakeApp("I has a cat.")
        app.reportsSelection = false
        #expect(replaceHas(in: app))
        #expect(app.text == "I have a cat.")
    }

    @Test(arguments: [FakeApp.Write.ignored, .unsupported])
    private func aWriteTheAppIgnoresIsPastedInstead(write: FakeApp.Write) {
        let app = FakeApp("I has a cat.")
        app.write = write
        #expect(replaceHas(in: app))
        #expect(app.text == "I have a cat.")
        #expect(app.selection == NSRange(location: 6, length: 0))
        #expect(app.pastes == ["have"])
        #expect(app.restores == 1)
    }

    @Test func afterAnIgnoredWriteLaterFixesGoStraightToPaste() {
        let app = FakeApp("I has a cat.")
        app.write = .ignored
        let replacer = AXTextReplacer(paster: app)
        #expect(replaceHas(in: app, using: replacer))
        #expect(replacer.replace(NSRange(location: 9, length: 3), with: "dog", in: app))
        #expect(app.text == "I have a dog.")
        #expect(app.writes == ["have"])
        #expect(app.pastes == ["have", "dog"])
    }

    // The text is no longer what the fix was made for, so a second attempt could damage it further.
    @Test func aWriteThatLeavesUnexpectedTextIsNotRetried() {
        let app = FakeApp("I has a cat.")
        app.write = .garbles
        #expect(!replaceHas(in: app))
        #expect(app.text == "I have? a cat.")
        #expect(app.pastes.isEmpty)
        #expect(app.geometryInvalidations == 0)
    }

    @Test func aPasteThatCannotBeSentFails() {
        let app = FakeApp("I has a cat.")
        app.write = .ignored
        app.canPaste = false
        #expect(!replaceHas(in: app))
        #expect(app.text == "I has a cat.")
        #expect(app.restores == 0)
    }

    @Test func aPasteThatDoesNotLandFailsAndTheClipboardIsStillRestored() {
        let app = FakeApp("I has a cat.")
        app.write = .ignored
        app.pasteLands = false
        #expect(!replaceHas(in: app))
        #expect(app.text == "I has a cat.")
        #expect(app.pastes == ["have"])
        #expect(app.restores == 1)
    }
}
