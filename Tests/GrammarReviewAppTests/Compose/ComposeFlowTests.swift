import Foundation
import GrammarAppUI
import GrammarModels
import Testing
@testable import GrammarReviewApp

@MainActor
private struct ComposeHarness {
    let field: FakeField
    let overlay = FakeOverlay()
    let writer: FakeWriter
    let flow: ComposeFlow

    init(_ text: String?, settings: SettingsStore, respond: @escaping @Sendable (String) async throws -> String = { "[\($0)]" }) {
        field = FakeField(text)
        writer = FakeWriter(respond: respond)
        flow = ComposeFlow(composer: writer, overlay: overlay, settingsStore: settings)
    }

    var results: [RewriteResult?] { overlay.composes.map { $0?.result } }

    func answer() async throws {
        try await waitUntil { overlay.composes.last.flatMap(\.self)?.result.map { $0 != .loading } ?? false }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ComposeFlowTests {
    @Test func startingAtTheCaretOpensAnEmptyCardBesideIt() async {
        await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store)
            var starts = 0
            h.flow.willStart = { starts += 1 }
            h.flow.start(in: h.field)

            let lastCharacter = NSRange(location: 5, length: 1)
            #expect(h.overlay.composes == [ComposeState(anchor: FakeField.rect(for: lastCharacter), replacesSelection: false, hasContext: true)])
            #expect(h.flow.isOpen)
            #expect(starts == 1)
            #expect(h.writer.requests.isEmpty)
        }
    }

    @Test func aSelectionIsReplacedAndLeftOutOfTheContext() async throws {
        try await withSettings { store in
            let h = ComposeHarness("Hello world", settings: store)
            let selection = NSRange(location: 0, length: 5)
            h.field.selection = selection
            h.flow.start(in: h.field)
            #expect(h.overlay.composes == [ComposeState(anchor: FakeField.rect(for: selection), replacesSelection: true, hasContext: true)])

            h.flow.request("Greet", usesContext: true)
            try await h.answer()
            #expect(h.writer.requests == ["compose Greet |  world"])

            h.flow.accept("Goodbye")
            #expect(h.field.text == "Goodbye world")
        }
    }

    @Test func anEmptyFieldHasNoContext() async {
        await withSettings { store in
            let h = ComposeHarness("", settings: store)
            h.flow.start(in: h.field)
            #expect(h.overlay.composes.last??.hasContext == false)
            #expect(h.overlay.composes.last??.replacesSelection == false)
        }
    }

    @Test func aSelectionPastTheEndOfTheTextCountsAsTheEnd() async {
        await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store)
            h.field.selection = NSRange(location: 40, length: 2)
            h.flow.start(in: h.field)
            #expect(h.overlay.composes.last??.replacesSelection == false)

            h.flow.accept("Thanks")
            #expect(h.field.text == "Hello. Thanks")
        }
    }

    @Test func aFieldThatCannotBeWrittenInShowsNoCard() async {
        await withSettings { store in
            let secure = ComposeHarness("Hello.", settings: store)
            secure.field.isSecure = true
            for h in [secure, ComposeHarness(nil, settings: store)] {
                h.flow.willStart = { Issue.record("Started writing") }
                h.flow.start(in: h.field)
                h.flow.request("Greet", usesContext: true)
                #expect(h.overlay.composes.isEmpty)
                #expect(!h.flow.isOpen)
                #expect(h.writer.requests.isEmpty)
            }
        }
    }

    @Test func aRequestShowsItsDraft() async throws {
        try await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store)
            h.flow.start(in: h.field)
            h.flow.request("Say thanks", usesContext: false)

            var card = ComposeState(anchor: FakeField.rect(for: NSRange(location: 5, length: 1)), request: "Say thanks",
                                    replacesSelection: false, hasContext: true, result: .loading)
            #expect(h.overlay.composes.last == card)
            try await h.answer()
            card.result = .ready("[compose Say thanks | no context]")
            #expect(h.overlay.composes.last == card)
        }
    }

    @Test func aFailedRequestShowsWhy() async throws {
        try await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store) { _ in throw RewriteError.missingAPIKey }
            h.flow.start(in: h.field)
            h.flow.request("Say thanks", usesContext: true)
            try await h.answer()
            #expect(h.results == [nil, .loading, .failed("Add an Anthropic API key in Settings to write with AI.")])
            #expect(h.flow.isOpen)
        }
    }

    @Test func acceptingInsertsTheDraftAtTheCaretAndClosesTheCard() async throws {
        try await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store)
            h.flow.start(in: h.field)
            h.flow.request("Say thanks", usesContext: true)
            try await h.answer()

            h.flow.accept("Thanks\nall")
            #expect(h.field.text == "Hello. Thanks all")
            #expect(h.overlay.composes.last == .some(nil))
            #expect(!h.flow.isOpen)

            h.flow.accept("again")
            #expect(h.field.replacements.count == 1)
        }
    }

    // The draft was written for text that has since changed; inserting it could overwrite something else.
    @Test(arguments: ["Goodbye world", "Hell"])
    func acceptingAfterTheTextChangedInsertsNothing(edited: String) async {
        await withSettings { store in
            let h = ComposeHarness("Hello world", settings: store)
            h.field.selection = NSRange(location: 0, length: 5)
            h.flow.start(in: h.field)

            h.field.text = edited
            h.flow.accept("Hi")
            #expect(h.field.text == edited)
            #expect(h.field.replacements.isEmpty)
            #expect(h.overlay.composes.last == .some(nil))
            #expect(!h.flow.isOpen)
        }
    }

    @Test func aFieldThatRefusesTheDraftStillClosesTheCard() async {
        await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store)
            h.flow.start(in: h.field)
            h.field.acceptsReplacements = false
            h.flow.accept("Thanks")
            #expect(h.field.text == "Hello.")
            #expect(!h.flow.isOpen)
        }
    }

    @Test func aNewerRequestReplacesOneStillWaiting() async throws {
        try await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store) { request in
                if request.contains("Slow") { try await Task.sleep(for: .seconds(30)) }
                return "[\(request)]"
            }
            h.flow.start(in: h.field)
            h.flow.request("Slow", usesContext: false)
            h.flow.request("Fast", usesContext: false)
            try await h.answer()
            #expect(h.results == [nil, .loading, .loading, .ready("[compose Fast | no context]")])
        }
    }

    @Test func anAnswerThatArrivesAfterTheCardClosedIsDropped() async throws {
        try await withSettings { store in
            // Ignores cancellation, like a request that was already on its way back.
            let h = ComposeHarness("Hello.", settings: store) { request in
                try? await Task.sleep(for: .milliseconds(30))
                return "[\(request)]"
            }
            h.flow.start(in: h.field)
            h.flow.request("First", usesContext: false)
            h.flow.close()
            #expect(h.results == [nil, .loading, nil])

            h.flow.start(in: h.field)
            h.flow.request("Second", usesContext: false)
            try await h.answer()
            try await Task.sleep(for: .milliseconds(100))
            #expect(h.results == [nil, .loading, nil, nil, .loading, .ready("[compose Second | no context]")])
        }
    }

    @Test func closingAndStopping() async {
        await withSettings { store in
            let h = ComposeHarness("Hello.", settings: store)
            h.flow.close()
            h.flow.request("Greet", usesContext: true)
            h.flow.accept("Hi")
            #expect(h.overlay.composes.isEmpty)
            #expect(h.field.text == "Hello.")

            h.flow.start(in: h.field)
            h.flow.stop()
            #expect(h.overlay.composes.count == 1)
            #expect(!h.flow.isOpen)
        }
    }
}
