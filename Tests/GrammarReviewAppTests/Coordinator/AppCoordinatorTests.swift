import Foundation
import GrammarAppUI
import GrammarModels
import Testing
@testable import GrammarReviewApp

@MainActor
private final class CoordinatorHarness {
    static let text = "I has teh cat."
    static let has = issue(2, "has", .grammar, source: .ai, replacements: ["have"])
    static let teh = issue(6, "teh", replacements: ["the"])

    let store: SettingsStore
    let engine: FakeEngine
    let writer = FakeWriter()
    let tracker = FakeTracker()
    let overlay = FakeOverlay()
    let field: FakeField
    let coordinator: AppCoordinator
    private(set) var statuses: [MenuBarStatus] = []
    private(set) var settingsRequests: [SettingsTab?] = []

    init(
        _ text: String = CoordinatorHarness.text,
        settings: SettingsStore,
        respond: @escaping @Sendable (CheckRequest) -> [CheckResult]? = answering([CoordinatorHarness.has, CoordinatorHarness.teh])
    ) {
        store = settings
        engine = FakeEngine(respond: respond)
        field = FakeField(text)
        coordinator = AppCoordinator(settingsStore: settings, engine: engine, rewriter: writer, composer: writer,
                                     toneDetector: FakeToneDetector(), tracker: tracker, overlay: overlay)
        coordinator.onStatusChange = { [weak self] in self?.statuses.append($0) }
        coordinator.onOpenSettings = { [weak self] in self?.settingsRequests.append($0) }
        coordinator.start()
    }

    var shownIssues: [String] { overlay.states.last?.issues.map(\.issue.originalText) ?? [] }

    func focus(_ field: FakeField?) {
        tracker.focusedField = field
        coordinator.focusTracker(tracker, didFocus: field)
    }

    /// Focuses the field and waits for its first check to be drawn.
    func open() async throws {
        focus(field)
        try await checked(1)
    }

    func checked(_ count: Int) async throws {
        try await waitUntil { engine.requests.count >= count && overlay.states.last.map { $0.status != .checking } ?? false }
    }

    func type(_ text: String) {
        field.text = text
        coordinator.focusTracker(tracker, textDidChangeIn: field)
    }

    func moveCaret(to location: Int, length: Int = 0) {
        field.selection = NSRange(location: location, length: length)
        coordinator.focusTracker(tracker, selectionDidChangeIn: field)
    }

    func rewriteAnswered() async throws {
        try await waitUntil { overlay.rewrites.last.flatMap(\.self).map { $0.result != .loading } ?? false }
    }

    /// Long enough for a debounced check to have run, had one been scheduled.
    func pastTheCheckDebounce() async throws {
        try await Task.sleep(for: FieldSession.checkDebounce + .milliseconds(150))
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct AppCoordinatorTests {
    private typealias Harness = CoordinatorHarness

    @Test func startingListensToTheTrackerAndTheOverlay() async {
        await withSettings { store in
            let h = Harness(settings: store)
            #expect(h.tracker.delegate === h.coordinator)
            #expect(h.overlay.delegate === h.coordinator)
            #expect(h.tracker.starts == 1)
            #expect(!h.statuses.isEmpty)
        }
    }

    @Test func aFocusedFieldIsCheckedAndItsIssuesAreShown() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            #expect(h.engine.requests.map(\.text) == [Harness.text])
            #expect(h.shownIssues == ["has", "teh"])
            #expect(h.overlay.states.last?.status == .done)
            #expect(h.overlay.states.last?.fieldFrame == FakeField.defaultFrame)
        }
    }

    @Test(arguments: ["secure field", "own process", "app turned off", "checking turned off"])
    func aFieldThatMustNotBeCheckedIsIgnored(reason: String) async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            switch reason {
            case "secure field": h.field.isSecure = true
            case "own process": h.field.processID = ProcessInfo.processInfo.processIdentifier
            case "app turned off": store.setApp("com.apple.TextEdit", disabled: true)
            default: store.update { $0.isEnabled = false }
            }
            h.focus(h.field)
            h.type("I has teh cat. More.")
            try await h.pastTheCheckDebounce()
            #expect(h.engine.requests.isEmpty)
            #expect(h.overlay.states.isEmpty)
        }
    }

    @Test func losingFocusHidesTheOverlayAndStopsChecking() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let hides = h.overlay.hides
            h.focus(nil)
            #expect(h.overlay.hides == hides + 1)

            h.type("I has teh cat. More.")
            h.coordinator.toggleSuggestions()
            try await h.pastTheCheckDebounce()
            #expect(h.engine.requests.count == 1)
            #expect(h.overlay.panelToggles == 0)
        }
    }

    @Test func focusingTheSameFieldAgainDoesNotStartOver() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let states = h.overlay.states.count
            h.focus(h.field)
            try await h.pastTheCheckDebounce()
            #expect(h.engine.requests.count == 1)
            #expect(h.overlay.states.count == states)
        }
    }

    @Test func movingToAnotherFieldChecksThatOne() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            h.focus(FakeField("Another teh field."))
            try await h.checked(2)
            #expect(h.engine.requests.map(\.text) == [Harness.text, "Another teh field."])
        }
    }

    @Test func typingChecksTheNewText() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()

            h.field.text = "I have teh cat."
            h.coordinator.focusTracker(h.tracker, textDidChangeIn: FakeField("Not the field being checked."))
            try await h.pastTheCheckDebounce()
            #expect(h.engine.requests.count == 1, "a change in another field is not ours to check")

            h.type("I have teh cat.")
            #expect(h.overlay.states.last?.status == .checking)
            try await h.checked(2)
            #expect(h.engine.requests.last?.text == "I have teh cat.")
        }
    }

    @Test func theCaretInsideAnIssueOpensItsCard() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let teh = try #require(h.overlay.states.last?.issues.last?.issue.id)

            h.moveCaret(to: 6)
            h.moveCaret(to: 6, length: 3)
            #expect(h.overlay.cards.isEmpty, "the start of the word and a selection are not inside it")
            h.moveCaret(to: 7)
            #expect(h.overlay.cards == [teh])
            h.moveCaret(to: 0)
            h.moveCaret(to: 1)
            #expect(h.overlay.cards == [teh, nil])
        }
    }

    @Test func typingClosesTheCardTheCaretOpened() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            h.moveCaret(to: 7)
            h.type("I has tehh cat.")
            #expect(h.overlay.cards.last == .some(nil))

            h.moveCaret(to: 8)
            #expect(h.overlay.cards.count == 2, "the caret follows the typing, so it opens no card just after a keystroke")
        }
    }

    @Test func acceptingAFixReplacesTheTextAndChecksAgain() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let teh = try #require(h.overlay.states.last?.issues.last?.issue)

            h.coordinator.presenter(didAccept: "the", for: teh)
            #expect(h.field.text == "I has the cat.")
            #expect(h.shownIssues == ["has"])
            try await h.checked(2)
            #expect(h.engine.requests.last?.text == "I has the cat.")
        }
    }

    @Test func fixAllAppliesEveryCorrectnessFixAndLeavesStyleAlone() async throws {
        try await withSettings { store in
            let cat = issue(10, "cat", .style, source: .ai, replacements: ["feline"])
            let h = Harness(settings: store, respond: answering([Harness.has, Harness.teh, cat]))
            try await h.open()

            h.coordinator.presenterDidRequestFixAll()
            #expect(h.field.text == "I have the cat.")
            #expect(h.shownIssues == ["cat"])
        }
    }

    @Test func ignoringAndRestoringAnIssue() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let teh = try #require(h.overlay.states.last?.issues.last?.issue)

            h.coordinator.presenter(didIgnore: teh)
            #expect(h.shownIssues == ["has"])
            #expect(h.overlay.states.last?.ignoredIssues.map(\.originalText) == ["teh"])

            h.coordinator.presenter(didRestore: teh)
            #expect(h.shownIssues == ["has", "teh"])
            #expect(h.overlay.states.last?.ignoredIssues.isEmpty == true)
        }
    }

    @Test func addingAWordToTheDictionaryTeachesTheEngineAndDropsTheIssue() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let teh = try #require(h.overlay.states.last?.issues.last?.issue)

            h.coordinator.presenter(didAddToDictionary: teh)
            #expect(h.engine.learned == ["teh"])
            #expect(store.settings.isInPersonalDictionary("teh"))
            #expect(h.shownIssues == ["has"])
        }
    }

    @Test func rewritingAndWritingNeedAField() async {
        await withSettings { store in
            let h = Harness(settings: store)
            h.coordinator.rewriteSelection()
            h.coordinator.writeWithAI()
            h.coordinator.presenter(didRequestRewriteOf: .wholeText, tone: .formal)
            #expect(h.overlay.rewrites.isEmpty)
            #expect(h.overlay.composes.isEmpty)
        }
    }

    @Test func aFieldInAnAppThatIsNotCheckedCanStillBeRewritten() async {
        await withSettings { store in
            store.setApp("com.apple.TextEdit", disabled: true)
            let h = Harness(settings: store)
            h.focus(h.field)
            h.coordinator.rewriteSelection()
            #expect(h.overlay.rewrites.count == 1)
        }
    }

    @Test func openingOneCardClosesTheOther() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            h.field.selection = NSRange(location: 2, length: 7)

            h.coordinator.rewriteSelection()
            #expect(h.overlay.rewrites.count == 1)
            h.coordinator.writeWithAI()
            #expect(h.overlay.rewrites.last == .some(nil))
            #expect(h.overlay.composes.count == 1)
            h.coordinator.rewriteSelection()
            #expect(h.overlay.composes.last == .some(nil))
            #expect(h.overlay.rewrites.last??.original == "has teh")
        }
    }

    @Test func aRewriteIsRequestedChangedAndAccepted() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            h.coordinator.presenter(didAcceptRewrite: "nothing is open")
            #expect(h.field.replacements.isEmpty)

            h.field.selection = NSRange(location: 2, length: 7)
            h.coordinator.rewriteSelection()
            try await h.rewriteAnswered()
            h.coordinator.presenter(didRequestRewriteWith: .formal)
            try await h.rewriteAnswered()
            #expect(h.overlay.rewrites.last??.result == .ready("[formal: has teh]"))
            h.coordinator.presenter(didRequestRewriteWithInstruction: "Shorter")
            try await h.rewriteAnswered()
            #expect(h.overlay.rewrites.last??.result == .ready("[instruction Shorter: has teh]"))

            h.coordinator.presenter(didAcceptRewrite: "have the")
            #expect(h.field.text == "I have the cat.")
            #expect(h.overlay.rewrites.last == .some(nil))
        }
    }

    @Test func thePanelRewritesASentenceOrTheWholeText() async throws {
        try await withSettings { store in
            let h = Harness("I has teh cat. It sleeps.", settings: store)
            try await h.open()
            let teh = try #require(h.overlay.states.last?.issues.last?.issue)

            h.coordinator.presenter(didRequestRephraseSentenceOf: teh)
            #expect(h.overlay.rewrites.last??.original == "I has teh cat.")
            #expect(h.overlay.rewrites.last??.scope == .sentence)

            h.coordinator.presenterDidCancelRewrite()
            #expect(h.overlay.rewrites.last == .some(nil))

            h.coordinator.presenter(didRequestRewriteOf: .wholeText, tone: .concise)
            #expect(h.overlay.rewrites.last??.original == "I has teh cat. It sleeps.")
            #expect(h.overlay.rewrites.last??.tone == .concise)
        }
    }

    @Test func aDraftIsRequestedAndInserted() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            h.coordinator.presenter(didAcceptCompose: "nothing is open")
            #expect(h.field.replacements.isEmpty)

            h.coordinator.writeWithAI()
            h.coordinator.presenter(didRequestCompose: "Say thanks", usesContext: false)
            try await waitUntil { h.overlay.composes.last??.result == .ready("[compose Say thanks | no context]") }

            h.coordinator.presenter(didAcceptCompose: "Thanks.")
            #expect(h.field.text == "I has teh cat. Thanks.")
            #expect(h.overlay.composes.last == .some(nil))

            h.coordinator.writeWithAI()
            h.coordinator.presenterDidCancelCompose()
            #expect(h.overlay.composes.last == .some(nil))
        }
    }

    // While a card is open the coordinator may keep its field although focus moved; closing the card catches up.
    @Test func closingACardCatchesUpWithWhereFocusWent() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            h.field.selection = NSRange(location: 2, length: 7)
            h.coordinator.rewriteSelection()

            h.tracker.focusedField = FakeField("Another teh field.")
            h.coordinator.presenterDidCancelRewrite()
            try await h.checked(2)
            #expect(h.engine.requests.last?.text == "Another teh field.")
        }
    }

    @Test func aBadgeSettingRedrawsWithoutCheckingAgain() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()

            store.update { $0.badgeSpacing = 20 }
            h.coordinator.settingsDidChange(store.settings)
            #expect(h.overlay.states.last?.badgeSpacing == 20)
            try await h.pastTheCheckDebounce()
            #expect(h.engine.requests.count == 1)
        }
    }

    @Test func anyOtherSettingChecksAgain() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()

            store.update { $0.aiEnabled = false }
            h.coordinator.settingsDidChange(store.settings)
            try await h.checked(2)
            #expect(h.engine.requests.last?.settings.aiEnabled == false)
            #expect(h.overlay.states.last?.offersRewrite == false)
        }
    }

    @Test func turningTheAppOffHidesTheOverlayAndTurningItOnBringsItBack() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let hides = h.overlay.hides

            h.coordinator.presenterDidRequestDisableForCurrentApp()
            #expect(!store.settings.allowsApp("com.apple.TextEdit"))
            h.coordinator.settingsDidChange(store.settings)
            #expect(h.overlay.hides == hides + 1)

            store.setApp("com.apple.TextEdit", disabled: false)
            h.coordinator.settingsDidChange(store.settings)
            try await h.checked(2)
            #expect(h.shownIssues == ["has", "teh"])
        }
    }

    @Test func theShortcutsNeedSomethingOnScreen() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            h.coordinator.toggleSuggestions()
            h.coordinator.keyboardLayoutDidChange()
            #expect(h.overlay.panelToggles == 0)

            try await h.open()
            h.coordinator.toggleSuggestions()
            #expect(h.overlay.panelToggles == 1)
            h.coordinator.keyboardLayoutDidChange()
            try await h.checked(2)
        }
    }

    @Test func theOverlayMenuOpensSettingsAndChangesTheBadge() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            h.coordinator.presenterDidRequestSettings()
            h.coordinator.presenterDidRequestBadgeSettings()
            #expect(h.settingsRequests == [nil, .general])

            h.coordinator.presenter(didChooseBadgePlacement: .below, for: .input)
            h.coordinator.presenter(didChooseBadgeSpacing: 12)
            #expect(store.settings.badgePlacement(for: .input) == .below)
            #expect(store.settings.badgeSpacing == 12)
        }
    }

    @Test func settingsOpenOnTheAITabWhenAIIsUnavailable() async throws {
        try await withSettings { store in
            let h = Harness(settings: store, respond: answering([], .failed("You're offline")))
            try await h.open()
            h.coordinator.presenterDidRequestSettings()
            #expect(h.settingsRequests == [.ai])
        }
    }

    @Test func openingThePanelDetectsTheTone() async throws {
        try await withSettings { store in
            let h = Harness("I has teh cat and it sleeps all day.", settings: store, respond: answering([]))
            try await h.open()
            #expect(h.overlay.states.last?.tone == nil)

            h.coordinator.presenterDidOpenPanel()
            try await waitUntil { h.overlay.states.last?.tone == FakeToneDetector.report }
            #expect(h.overlay.states.last?.isDetectingTone == false)
        }
    }

    @Test func aFieldThatMovedIsDrawnInItsNewPlace() async throws {
        try await withSettings { store in
            let h = Harness(settings: store)
            try await h.open()
            let moved = FakeField.defaultFrame.offsetBy(dx: 0, dy: 60)
            h.field.fieldFrame = moved
            h.coordinator.focusTracker(h.tracker, geometryDidChangeFor: h.field)
            #expect(h.overlay.states.last?.fieldFrame == moved)

            h.tracker.windowsAreHidden = true
            let statuses = h.statuses.count
            h.coordinator.focusTrackerWindowsHiddenDidChange(h.tracker)
            #expect(h.statuses.count == statuses + 1)
        }
    }
}
