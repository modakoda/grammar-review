import ApplicationServices
import Foundation
import Testing
@testable import GrammarAccessibility

/// A field whose answers the test sets, in a process that does not exist, so no real app is asked anything.
@MainActor
private final class FakeHandle: AXTextFieldHandle {
    var text: String? = "Hello"
    var selection: NSRange? = NSRange(location: 5, length: 0)
    var trackedFrame: CGRect? = CGRect(x: 10, y: 10, width: 200, height: 40)
    var knownLength: Int?
    var alive = true
    var unresponsive = false
    var secure = false
    private(set) var textReads = 0
    private(set) var geometryInvalidations = 0

    init(pid: pid_t = 999_999_001) {
        super.init(element: AXElement.application(pid), processID: pid, bundleID: "com.example.app", appName: "Example", role: "AXTextArea")
        Self.kept.append(self)
    }

    // Never freed: Swift Testing drops the suite off the main thread, and with Swift 6.3 a handle freed there
    // stops the whole test run.
    private static var kept: [FakeHandle] = []

    override func readText() -> String? {
        textReads += 1
        return text
    }

    override func selectedRange() -> NSRange? { selection }
    override func frameForChangeTracking() -> CGRect? { trackedFrame }
    override func invalidateGeometry() { geometryInvalidations += 1 }
    override var lastKnownTextLength: Int? { knownLength }
    override var isAlive: Bool { alive }
    override var isUnresponsive: Bool { unresponsive }
    override var isSecure: Bool { secure }
}

@MainActor
private final class WatcherDelegate: FocusedFieldWatcherDelegate {
    private(set) var events: [String] = []

    func fieldWatcher(_ watcher: FocusedFieldWatcher, didChange changes: FieldStateTracker.Changes, in field: AXTextFieldHandle) {
        let names = [(FieldStateTracker.Changes.text, "text"), (.selection, "selection"), (.geometry, "geometry")]
        events.append(names.filter { changes.contains($0.0) }.map(\.1).joined(separator: "+"))
    }

    func fieldWatcherFieldDidGoAway(_ watcher: FocusedFieldWatcher) { events.append("went away") }
    func fieldWatcherFieldDidBecomeSecure(_ watcher: FocusedFieldWatcher) { events.append("became secure") }
}

@Suite("Watching the focused field")
@MainActor
struct FocusedFieldWatcherTests {
    private let watcher = FocusedFieldWatcher()
    private let delegate = WatcherDelegate()
    private let field = FakeHandle()

    init() {
        watcher.delegate = delegate
    }

    private func notify(_ name: String, from pid: pid_t? = nil, for element: AXElement? = nil) {
        watcher.handle(name, for: element ?? field.element, from: pid ?? field.processID)
    }

    @Test func aFieldIsReportedOnlyWhenItChanges() {
        defer { watcher.stop() }
        #expect(!watcher.watch(nil, in: nil))
        #expect(watcher.watch(field, in: nil))
        #expect(watcher.field === field)
        #expect(!watcher.watch(field, in: nil))

        #expect(watcher.watch(FakeHandle(pid: 999_999_002), in: nil))
        #expect(watcher.watch(nil, in: nil))
        #expect(watcher.field == nil)
    }

    @Test func aValueChangeReportsWhatActuallyChanged() {
        defer { watcher.stop() }
        watcher.watch(field, in: nil)
        notify(kAXValueChangedNotification)
        #expect(delegate.events.isEmpty, "what it already had when it was focused is not a change")

        field.text = "Hello!"
        field.selection = NSRange(location: 6, length: 0)
        notify(kAXValueChangedNotification)
        field.trackedFrame = CGRect(x: 10, y: 60, width: 200, height: 40)
        notify(kAXValueChangedNotification)
        notify(kAXValueChangedNotification)
        #expect(delegate.events == ["text+selection", "geometry"])
        #expect(field.geometryInvalidations == 4)
    }

    @Test func notificationsFromAnotherProcessAreIgnored() {
        defer { watcher.stop() }
        watcher.watch(field, in: nil)
        field.text = "Hello!"
        field.trackedFrame = CGRect(x: 10, y: 60, width: 200, height: 40)
        for name in [kAXValueChangedNotification, kAXSelectedTextChangedNotification, kAXWindowMovedNotification] {
            notify(name, from: 999_999_002)
        }
        #expect(delegate.events.isEmpty)
    }

    @Test func aSelectionChangeAlsoChecksTheTextUnlessItIsHuge() {
        defer { watcher.stop() }
        watcher.watch(field, in: nil)
        field.text = "Hello!"
        field.selection = NSRange(location: 6, length: 0)
        notify(kAXSelectedTextChangedNotification)
        #expect(delegate.events == ["text+selection"])

        field.knownLength = FocusedFieldWatcher.textCheckOnSelectionLimit + 1
        let reads = field.textReads
        field.text = "Hello!!"
        field.selection = NSRange(location: 7, length: 0)
        notify(kAXSelectedTextChangedNotification)
        #expect(delegate.events == ["text+selection", "selection"])
        #expect(field.textReads == reads)
    }

    @Test(arguments: [kAXWindowMovedNotification, kAXWindowResizedNotification])
    func aWindowThatMovedReportsOnlyGeometry(notification: String) {
        defer { watcher.stop() }
        watcher.watch(field, in: nil)
        field.text = "Hello!"
        field.trackedFrame = CGRect(x: 10, y: 60, width: 200, height: 40)
        notify(notification)
        #expect(delegate.events == ["geometry"])
        #expect(field.geometryInvalidations == 1)
    }

    @Test func theFieldGoingAwayIsReportedOnlyForThatElement() {
        defer { watcher.stop() }
        watcher.watch(field, in: nil)
        notify(kAXUIElementDestroyedNotification, for: AXElement.application(999_999_002))
        #expect(delegate.events.isEmpty)
        notify(kAXUIElementDestroyedNotification)
        #expect(delegate.events == ["went away"])
    }

    @Test func aFieldThatCanNoLongerBeReadIsSortedByWhy() {
        defer { watcher.stop() }
        watcher.watch(field, in: nil)
        field.text = nil

        field.unresponsive = true
        notify(kAXValueChangedNotification)
        #expect(delegate.events.isEmpty, "a busy app is asked again later")

        field.unresponsive = false
        field.secure = true
        notify(kAXValueChangedNotification)
        field.alive = false
        notify(kAXValueChangedNotification)
        #expect(delegate.events == ["became secure", "went away"])
    }

    @Test func stoppingForgetsTheField() {
        watcher.watch(field, in: nil)
        watcher.stop()
        #expect(watcher.field == nil)
        field.text = "Hello!"
        notify(kAXValueChangedNotification)
        #expect(delegate.events.isEmpty)
    }
}
