import Foundation
import GrammarAppUI
import GrammarModels
import Testing
@testable import GrammarReviewApp

@MainActor
private struct RewriteHarness {
    let field: FakeField
    let overlay = FakeOverlay()
    let writer: FakeWriter
    let flow: RewriteFlow

    init(_ text: String?, settings: SettingsStore, respond: @escaping @Sendable (String) async throws -> String = { "[\($0)]" }) {
        field = FakeField(text)
        writer = FakeWriter(respond: respond)
        flow = RewriteFlow(rewriter: writer, overlay: overlay, settingsStore: settings)
    }

    var results: [RewriteResult?] { overlay.rewrites.map { $0?.result } }

    func select(_ words: String) -> NSRange {
        let range = ((field.text ?? "") as NSString).range(of: words)
        field.selection = range
        return range
    }

    func answer() async throws {
        try await waitUntil { overlay.rewrites.last.flatMap(\.self).map { $0.result != .loading } ?? false }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct RewriteFlowTests {
    private let text = "I has teh cat. It sleeps."

    @Test func aSelectionIsImproved() async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            var starts = 0
            h.flow.willStart = { starts += 1 }
            let selection = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)

            var card = RewriteState(anchor: FakeField.rect(for: selection), original: "has teh", scope: .selection, tone: .improve, result: .loading)
            #expect(h.overlay.rewrites == [card])
            #expect(h.flow.isOpen)
            #expect(starts == 1)

            try await h.answer()
            card.result = .ready("[improve: has teh]")
            #expect(h.overlay.rewrites.last == card)
            #expect(h.writer.requests == ["improve: has teh"])
        }
    }

    @Test func aCaretRephrasesTheSentenceItIsIn() async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            h.field.selection = NSRange(location: 20, length: 0)
            h.flow.rewriteSelection(in: h.field)
            try await h.answer()

            let sentence = (text as NSString).range(of: "It sleeps.")
            let card = RewriteState(anchor: FakeField.rect(for: sentence), original: "It sleeps.", scope: .sentence, tone: .rephrase,
                                    result: .ready("[rephrase: It sleeps.]"))
            #expect(h.overlay.rewrites.last == card)
        }
    }

    @Test func aFieldThatCannotBeRewrittenShowsNoCard() async {
        await withSettings { store in
            let secure = RewriteHarness(text, settings: store)
            secure.field.isSecure = true
            let unreadable = RewriteHarness(nil, settings: store)
            let noSelection = RewriteHarness(text, settings: store)
            noSelection.field.selection = nil
            let staleSelection = RewriteHarness(text, settings: store)
            staleSelection.field.selection = NSRange(location: 20, length: 30)

            for h in [secure, unreadable, noSelection, staleSelection] {
                h.flow.willStart = { Issue.record("Started a rewrite") }
                h.flow.rewriteSelection(in: h.field)
                if h.field.isSecure || h.field.text == nil {
                    h.flow.rewrite(.wholeText, tone: .formal, in: h.field)
                    h.flow.rewrite(.sentence, tone: .formal, in: h.field)
                }
                #expect(h.overlay.rewrites.isEmpty)
                #expect(!h.flow.isOpen)
                #expect(h.writer.requests.isEmpty)
            }
        }
    }

    @Test func theWholeTextIsRewrittenWithoutItsSurroundingSpace() async throws {
        try await withSettings { store in
            let h = RewriteHarness("  Hello there.\n", settings: store)
            h.flow.rewrite(.wholeText, tone: .formal, in: h.field)
            try await h.answer()

            let state = try #require(h.overlay.rewrites.last.flatMap { $0 })
            #expect(state.original == "Hello there.")
            #expect(state.scope == .wholeText)
            #expect(state.tone == .formal)

            h.flow.accept("Good day.")
            #expect(h.field.text == "  Good day.\n")
        }
    }

    @Test func textThatIsOnlySpaceIsNotRewritten() async {
        await withSettings { store in
            let h = RewriteHarness("  \n ", settings: store)
            h.flow.rewrite(.wholeText, tone: .formal, in: h.field)
            #expect(h.overlay.rewrites.isEmpty)
            #expect(!h.flow.isOpen)
        }
    }

    @Test func aToneForTheSentenceUsesTheCaretOrTheEndOfTheText() async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            h.field.selection = NSRange(location: 3, length: 0)
            h.flow.rewrite(.sentence, tone: .concise, in: h.field)
            try await h.answer()
            #expect(h.overlay.rewrites.last??.original == "I has teh cat.")
            #expect(h.overlay.rewrites.last??.tone == .concise)

            h.field.selection = nil
            h.flow.rewrite(.sentence, tone: .concise, in: h.field)
            try await h.answer()
            #expect(h.overlay.rewrites.last??.original == "It sleeps.")
        }
    }

    @Test func acceptingReplacesTheOriginalAndClosesTheCard() async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            _ = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            try await h.answer()

            h.flow.accept("have the")
            #expect(h.field.text == "I have the cat. It sleeps.")
            #expect(h.field.replacements == ["2+7→have the"])
            #expect(h.overlay.rewrites.last == .some(nil))
            #expect(!h.flow.isOpen)

            h.flow.accept("again")
            #expect(h.field.replacements.count == 1)
        }
    }

    // The rewrite was made for text that has since moved or changed; writing it would overwrite something else.
    @Test(arguments: ["So I has teh cat. It sleeps.", "I has the cat. It sleeps.", "I has"])
    func acceptingAfterTheTextChangedReplacesNothing(edited: String) async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            _ = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            try await h.answer()

            h.field.text = edited
            h.flow.accept("have the")
            #expect(h.field.text == edited)
            #expect(h.field.replacements.isEmpty)
            #expect(h.overlay.rewrites.last == .some(nil))
            #expect(!h.flow.isOpen)
        }
    }

    @Test func aFieldThatRefusesTheReplacementStillClosesTheCard() async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            _ = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            try await h.answer()

            h.field.acceptsReplacements = false
            h.flow.accept("have the")
            #expect(h.field.text == text)
            #expect(!h.flow.isOpen)
        }
    }

    @Test(arguments: [
        (RewriteError.missingAPIKey, "Add an Anthropic API key in Settings to use rewrites."),
        (.invalidAPIKey, "Your Anthropic API key was rejected. Check it in Settings."),
        (.textTooLong, "The selection is too long to rewrite."),
        (.failed("You're offline"), "You're offline"),
    ])
    func aFailedRewriteShowsWhy(error: RewriteError, message: String) async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store) { _ in throw error }
            _ = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            try await h.answer()
            #expect(h.results == [.loading, .failed(message)])
            #expect(h.flow.isOpen)
        }
    }

    @Test func anInstructionRewritesTheSameText() async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            let selection = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            try await h.answer()

            h.flow.request(.instruction("Shorter"))
            var card = RewriteState(anchor: FakeField.rect(for: selection), original: "has teh", scope: .selection, tone: nil,
                                    instruction: "Shorter", result: .loading)
            #expect(h.overlay.rewrites.last == card)
            try await h.answer()
            card.result = .ready("[instruction Shorter: has teh]")
            #expect(h.overlay.rewrites.last == card)
        }
    }

    @Test func aNewerRequestReplacesOneStillWaiting() async throws {
        try await withSettings { store in
            let h = RewriteHarness(text, settings: store) { request in
                if request.hasPrefix("improve") { try await Task.sleep(for: .seconds(30)) }
                return "[\(request)]"
            }
            _ = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            h.flow.request(.tone(.formal))
            try await h.answer()
            #expect(h.results == [.loading, .loading, .ready("[formal: has teh]")])
        }
    }

    @Test func anAnswerThatArrivesAfterTheCardClosedIsDropped() async throws {
        try await withSettings { store in
            // Ignores cancellation, like a request that was already on its way back.
            let h = RewriteHarness(text, settings: store) { request in
                try? await Task.sleep(for: .milliseconds(30))
                return "[\(request)]"
            }
            _ = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            h.flow.close()
            #expect(h.results == [.loading, nil])

            _ = h.select("It sleeps.")
            h.flow.rewriteSelection(in: h.field)
            try await h.answer()
            try await Task.sleep(for: .milliseconds(100))
            #expect(h.results == [.loading, nil, .loading, .ready("[improve: It sleeps.]")])
        }
    }

    @Test func closingAndStopping() async {
        await withSettings { store in
            let h = RewriteHarness(text, settings: store)
            h.flow.close()
            h.flow.request(.tone(.formal))
            #expect(h.overlay.rewrites.isEmpty)

            _ = h.select("has teh")
            h.flow.rewriteSelection(in: h.field)
            h.flow.cancel()
            #expect(h.results == [.loading, nil])
            #expect(!h.flow.isOpen)

            h.flow.rewriteSelection(in: h.field)
            h.flow.stop()
            #expect(h.results == [.loading, nil, .loading])
            #expect(!h.flow.isOpen)
        }
    }
}
