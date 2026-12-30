import AppKit
import Foundation
import GrammarModels
import Testing
@testable import GrammarOverlay

@MainActor
private final class RecordingDelegate: SuggestionPresenterDelegate {
    private(set) var events: [String] = []

    func presenter(didAccept replacement: String, for issue: TextIssue) { events.append("accept \(replacement)") }
    func presenter(didIgnore issue: TextIssue) { events.append("ignore") }
    func presenter(didRestore issue: TextIssue) { events.append("restore") }
    func presenter(didAddToDictionary issue: TextIssue) { events.append("learn \(issue.originalText)") }
    func presenterDidRequestFixAll() { events.append("fix all") }
    func presenter(didRequestRewriteWith tone: RewriteTone) { events.append("rewrite \(tone)") }
    func presenter(didRequestRephraseSentenceOf issue: TextIssue) { events.append("rephrase") }
    func presenter(didRequestRewriteOf scope: RewriteScope, tone: RewriteTone) { events.append("rewrite \(scope) \(tone)") }
    func presenter(didRequestRewriteWithInstruction instruction: String) { events.append("instruct \(instruction)") }
    func presenter(didAcceptRewrite text: String) { events.append("accept rewrite \(text)") }
    func presenterDidCancelRewrite() { events.append("cancel rewrite") }
    func presenterDidRequestDisableForCurrentApp() { events.append("disable app") }
    func presenterDidRequestSettings() { events.append("settings") }
    func presenter(didChooseBadgePlacement placement: BadgePlacement, for kind: FieldKind) { events.append("badge \(placement) \(kind)") }
    func presenter(didChooseBadgeSpacing spacing: Double) { events.append("spacing \(spacing)") }
    func presenterDidRequestBadgeSettings() { events.append("badge settings") }
    func presenterDidOpenPanel() { events.append("panel opened") }
    func presenter(didRequestCompose request: String, usesContext: Bool) { events.append("compose \(request) \(usesContext)") }
    func presenter(didAcceptCompose text: String) { events.append("accept compose \(text)") }
    func presenterDidCancelCompose() { events.append("cancel compose") }
}

/// Drives the controller with its real windows, on a screen far outside any real one so nothing shows.
@MainActor
private final class OverlayHarness {
    static let screen = ScreenLayout(frame: CGRect(x: -40000, y: -40000, width: 1440, height: 900))
    static let fieldFrame = CGRect(x: -39800, y: -39600, width: 400, height: 200)
    static let tehRect = CGRect(x: -39790, y: -39500, width: 24, height: 16)
    static let nowhere = CGPoint(x: -39000, y: -39900)

    let controller = OverlayController()
    let recorder = RecordingDelegate()
    let teh = makeIssue()
    var pointer = OverlayHarness.nowhere

    init() {
        _ = NSApplication.shared
        controller.delegate = recorder
        controller.screenTracker.provider = { [OverlayHarness.screen] }
        controller.pointerLocation = { [weak self] in self?.pointer ?? OverlayHarness.nowhere }
    }

    func state(issues: [PositionedIssue]? = nil, showBadge: Bool = true, fieldFrame: CGRect = OverlayHarness.fieldFrame) -> OverlayState {
        OverlayState(fieldFrame: fieldFrame, issues: issues ?? [positioned(teh, Self.tehRect)], status: .done, appName: "TextEdit", showBadge: showBadge)
    }

    var badgeShown: Bool { controller.badge.panel?.isPresented == true }
    var cardShown: Bool { controller.card.panel?.isPresented == true }
    var rewriteShown: Bool { controller.rewriteCard.isPresented }

    func rewrite() -> RewriteState {
        RewriteState(anchor: Self.tehRect, original: "teh", tone: .improve, result: .ready("the"))
    }

    func movePointer(to point: CGPoint) {
        pointer = point
        controller.pointerDidMove()
    }

    func click(at point: CGPoint) {
        pointer = point
        controller.mouseDidGoDown()
    }

    /// The hover delays run on the clock, so keep reporting the pointer until the card changes.
    func hover(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for the hover card")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
            controller.pointerDidMove()
        }
    }
}

@MainActor
// Not on CI: the test process dies with signal 5 when it opens a window on the GitHub runner, and the
// runner keeps no crash report to say why.
@Suite("Overlay windows", .serialized, .enabled(if: ProcessInfo.processInfo.environment["CI"] == nil), .timeLimit(.minutes(1)))
struct OverlayControllerTests {
    private typealias Harness = OverlayHarness

    @Test func theBadgeFollowsTheFieldAndTheSetting() throws {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        #expect(h.badgeShown)
        let badge = try #require(h.controller.badge.panel?.presentedFrame)
        #expect(Harness.fieldFrame.insetBy(dx: -40, dy: -40).contains(badge))

        h.controller.update(h.state(showBadge: false))
        #expect(!h.badgeShown)
        h.controller.update(h.state())
        #expect(h.badgeShown)
        h.controller.update(h.state(fieldFrame: .zero))
        #expect(!h.badgeShown)
    }

    @Test func theCaretOpensAndClosesAnIssuesCard() {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        h.controller.showCard(for: UUID())
        #expect(!h.cardShown, "no such issue")

        h.controller.showCard(for: h.teh.id)
        #expect(h.cardShown)
        h.controller.showCard(for: nil)
        #expect(!h.cardShown)
    }

    @Test func theCardClosesWhenItsIssueIsGone() {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        h.controller.showCard(for: h.teh.id)
        h.controller.update(h.state(issues: []))
        #expect(!h.cardShown)
    }

    @Test func restingOnAnUnderlineOpensItsCardAndLeavingClosesIt() async throws {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())

        h.movePointer(to: CGPoint(x: Harness.tehRect.midX, y: Harness.tehRect.midY))
        #expect(!h.cardShown, "not before the pointer has rested there")
        try await h.hover { h.cardShown }

        h.movePointer(to: Harness.nowhere)
        try await h.hover { !h.cardShown }
    }

    @Test func aClickAwayFromAHoverCardClosesIt() async throws {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        h.movePointer(to: CGPoint(x: Harness.tehRect.midX, y: Harness.tehRect.midY))
        try await h.hover { h.cardShown }

        h.click(at: CGPoint(x: Harness.tehRect.midX, y: Harness.tehRect.midY))
        #expect(h.cardShown, "a click on the word itself keeps its card")
        h.click(at: Harness.nowhere)
        #expect(!h.cardShown)
    }

    @Test func thePanelOpensInPlaceOfTheCardAndClosesOnAClickOutside() throws {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        h.controller.showCard(for: h.teh.id)

        h.controller.togglePanel()
        #expect(h.controller.isShowingPanel)
        #expect(!h.cardShown)
        #expect(h.recorder.events == ["panel opened"])

        let panel = try #require(h.controller.suggestionsPanel.panel?.presentedFrame)
        h.click(at: CGPoint(x: panel.midX, y: panel.midY))
        #expect(h.controller.isShowingPanel)
        h.click(at: Harness.nowhere)
        #expect(!h.controller.isShowingPanel)

        h.controller.togglePanel()
        h.controller.togglePanel()
        #expect(!h.controller.isShowingPanel)
    }

    @Test func aRewriteCardReplacesTheCardAndThePanel() {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        h.controller.togglePanel()

        h.controller.showRewrite(h.rewrite())
        #expect(h.rewriteShown)
        #expect(!h.controller.isShowingPanel)
        #expect(h.controller.rewriteCard.state == h.rewrite())

        h.controller.showRewrite(nil)
        #expect(!h.rewriteShown)
    }

    @Test func aClickOutsideARewriteCardCancelsIt() throws {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        h.controller.showRewrite(h.rewrite())

        let card = try #require(h.controller.rewriteCard.panel?.presentedFrame)
        h.click(at: CGPoint(x: card.midX, y: card.midY))
        #expect(h.rewriteShown)
        #expect(h.recorder.events.isEmpty)

        h.click(at: Harness.nowhere)
        #expect(!h.rewriteShown)
        #expect(h.recorder.events == ["cancel rewrite"])
    }

    @Test func hidingEverythingLeavesNothingOnScreen() {
        let h = Harness()
        h.controller.update(h.state())
        h.controller.showCard(for: h.teh.id)
        h.controller.togglePanel()
        h.controller.showRewrite(h.rewrite())

        h.controller.hideAll()
        #expect(!h.badgeShown)
        #expect(!h.cardShown)
        #expect(!h.rewriteShown)
        #expect(!h.controller.isShowingPanel)

        h.controller.showCard(for: h.teh.id)
        #expect(!h.cardShown, "the issues went with the rest")
    }

    @Test func aScreenChangeLaysTheOverlayOutAgain() {
        let h = Harness()
        defer { h.controller.hideAll() }
        h.controller.update(h.state())
        #expect(h.controller.screenTracker.screens == [Harness.screen])

        let wider = ScreenLayout(frame: CGRect(x: -40000, y: -40000, width: 2560, height: 1440))
        h.controller.screenTracker.provider = { [wider] }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(h.controller.screenTracker.screens == [wider])
        #expect(h.badgeShown)
    }

    @Test func actingOnAnIssueClosesItsCardAndTellsTheDelegate() {
        let h = Harness()
        defer { h.controller.hideAll() }
        let actions = h.controller.actions
        h.controller.update(h.state())

        for act in [{ actions.accept("the", h.teh) }, { actions.ignore(h.teh) }, { actions.addToDictionary(h.teh) }, { actions.rephraseSentence(h.teh) }] {
            h.controller.showCard(for: h.teh.id)
            act()
            #expect(!h.cardShown)
        }
        actions.restore(h.teh)
        actions.fixAll()
        #expect(h.recorder.events == ["accept the", "ignore", "learn teh", "rephrase", "restore", "fix all"])
    }

    @Test func thePanelsMenuClosesThePanelAndTellsTheDelegate() {
        let h = Harness()
        defer { h.controller.hideAll() }
        let actions = h.controller.actions
        h.controller.update(h.state())

        for act in [actions.openSettings, actions.disableForCurrentApp, actions.openBadgeSettings] {
            actions.toggleSuggestions()
            #expect(h.controller.isShowingPanel)
            act()
            #expect(!h.controller.isShowingPanel)
        }
        actions.setBadgePlacement(.below, .input)
        actions.setBadgeSpacing(12)
        #expect(h.recorder.events == [
            "panel opened", "settings", "panel opened", "disable app", "panel opened", "badge settings",
            "badge below input", "spacing 12.0",
        ])
    }

    @Test func rewriteAndComposeActionsReachTheDelegate() {
        let h = Harness()
        defer { h.controller.hideAll() }
        let actions = h.controller.actions
        h.controller.update(h.state())
        h.controller.showRewrite(h.rewrite())

        actions.requestRewrite(.formal)
        actions.rewriteText(.wholeText, .concise)
        actions.requestInstructionRewrite("Shorter")
        actions.acceptRewrite("the")
        #expect(!h.rewriteShown)

        actions.requestCompose("Say thanks", true)
        actions.acceptCompose("Thanks.")
        actions.cancelCompose()
        #expect(h.recorder.events == [
            "rewrite formal", "rewrite wholeText concise", "instruct Shorter", "accept rewrite the",
            "compose Say thanks true", "accept compose Thanks.", "cancel compose",
        ])
    }
}
