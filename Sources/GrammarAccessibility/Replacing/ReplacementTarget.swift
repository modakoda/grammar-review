import ApplicationServices
import Foundation

/// What AXTextReplacer needs from a text field, so tests can stand in for an app that ignores or garbles a write.
protocol ReplacementTarget: AnyObject {
    var processID: pid_t { get }
    var logName: String { get }

    func readText() -> String?
    func selectedRange() -> NSRange?
    func setSelectedRange(_ range: NSRange) -> AXError
    func setSelectedText(_ text: String) -> AXError
    func invalidateGeometry()
}

extension AXTextFieldHandle: ReplacementTarget {
    func setSelectedRange(_ range: NSRange) -> AXError {
        element.setRange(kAXSelectedTextRangeAttribute, range)
    }

    func setSelectedText(_ text: String) -> AXError {
        element.setString(kAXSelectedTextAttribute, text)
    }
}

protocol ClipboardPasting: AnyObject {
    func paste(_ string: String, intoProcess pid: pid_t) -> Bool
    func scheduleRestore()
}

extension PasteController: ClipboardPasting {}
