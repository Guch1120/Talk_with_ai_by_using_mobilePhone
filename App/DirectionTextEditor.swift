import IrodoriTTSV5
import SwiftUI
import UIKit

/// Direct UIKit controller for `DirectionTextEditor`.
/// By mutating and reading `UITextView` directly without pushing every keystroke through SwiftUI `@State`,
/// typing and Japanese IME conversion run at native 120fps with zero SwiftUI `List` relayout lag.
@MainActor
final class DirectionTextEditorController {
    weak var textView: UITextView?
    private var cachedText: String

    init(initialText: String) {
        self.cachedText = initialText
    }

    var currentText: String {
        textView?.text ?? cachedText
    }

    func setText(_ newText: String) {
        cachedText = newText
        if let tv = textView, tv.text != newText {
            tv.text = newText
        }
    }

    func dismissKeyboard() {
        textView?.resignFirstResponder()
    }

    func clearTags() {
        let cleaned = SpeechTextPreprocessor.stripIrodoriMarkup(currentText)
        setText(cleaned)
    }

    /// Wraps the selected words/sentence (or the sentence containing the caret if nothing is selected)
    /// with `<scope>...</scope>`, or unwraps it if already wrapped.
    func toggleScope(_ scope: IrodoriV5Scope) {
        guard let tv = textView else {
            let text = cachedText
            setText("\(scope.open)\(text)\(scope.close)")
            return
        }
        let current = tv.text ?? ""
        let ns = current as NSString
        let range = targetSentenceOrSelection(in: ns, selection: tv.selectedRange)
        guard range.length > 0 else { return }
        let segment = ns.substring(with: range)
        let replacement: String
        if segment.hasPrefix(scope.open) && segment.hasSuffix(scope.close) {
            replacement = String(segment.dropFirst(scope.open.count).dropLast(scope.close.count))
        } else {
            replacement = "\(scope.open)\(segment)\(scope.close)"
        }
        let updated = ns.replacingCharacters(in: range, with: replacement)
        cachedText = updated
        tv.text = updated
        tv.selectedRange = NSRange(location: range.location + (replacement as NSString).length, length: 0)
    }

    /// Inserts `[tone]` at the start of the current selection or the start of the sentence at the caret (no extra space).
    func applyTone(_ value: String) {
        guard let tv = textView else {
            setText("[\(value)]\(cachedText)")
            return
        }
        let current = tv.text ?? ""
        let ns = current as NSString
        let len = ns.length
        let sel = tv.selectedRange
        let insertLoc: Int
        if sel.length > 0 {
            insertLoc = max(0, min(sel.location, len))
        } else {
            insertLoc = targetSentenceOrSelection(in: ns, selection: sel).location
        }
        let tag = "[\(value)]"
        let updated = ns.replacingCharacters(in: NSRange(location: insertLoc, length: 0), with: tag)
        cachedText = updated
        tv.text = updated
        tv.selectedRange = NSRange(location: insertLoc + (tag as NSString).length, length: 0)
    }

    /// Inserts `[event]` directly at the caret position (no extra space).
    func insertEvent(_ value: String) {
        guard let tv = textView else {
            setText("\(cachedText)[\(value)]")
            return
        }
        let current = tv.text ?? ""
        let ns = current as NSString
        let len = ns.length
        let sel = tv.selectedRange
        let insertLoc = max(0, min(sel.location + sel.length, len))
        let tag = "[\(value)]"
        let updated = ns.replacingCharacters(in: NSRange(location: insertLoc, length: 0), with: tag)
        cachedText = updated
        tv.text = updated
        tv.selectedRange = NSRange(location: insertLoc + (tag as NSString).length, length: 0)
    }

    private func targetSentenceOrSelection(in text: NSString, selection: NSRange) -> NSRange {
        let len = text.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let loc = max(0, min(selection.location, len))
        let selLen = max(0, min(selection.length, len - loc))
        if selLen > 0 {
            return NSRange(location: loc, length: selLen)
        }
        let delimiters = CharacterSet(charactersIn: "。！？!?\n")
        var start = loc
        if start == len && start > 0 { start -= 1 }
        while start > 0 {
            let ch = text.character(at: start - 1)
            if let scalar = UnicodeScalar(ch), delimiters.contains(scalar) {
                break
            }
            start -= 1
        }
        var end = loc
        while end < len {
            let ch = text.character(at: end)
            end += 1
            if let scalar = UnicodeScalar(ch), delimiters.contains(scalar) {
                break
            }
        }
        return NSRange(location: start, length: max(0, end - start))
    }
}

/// Zero-relayout `UITextView` wrapper backed by `DirectionTextEditorController`.
struct DirectionTextEditor: UIViewRepresentable {
    let controller: DirectionTextEditorController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.backgroundColor = .clear
        tv.isScrollEnabled = true
        tv.autocorrectionType = .default
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 2, bottom: 6, right: 2)
        tv.text = controller.currentText
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        toolbar.sizeToFit()
        let flex = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)
        let done = UIBarButtonItem(
            title: "完了",
            style: .done,
            target: context.coordinator,
            action: #selector(Coordinator.dismissKeyboard)
        )
        toolbar.items = [flex, done]
        tv.inputAccessoryView = toolbar

        controller.textView = tv
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        controller.textView = uiView
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let controller: DirectionTextEditorController

        init(controller: DirectionTextEditorController) {
            self.controller = controller
        }

        @objc func dismissKeyboard() {
            controller.dismissKeyboard()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            controller.setText(textView.text ?? "")
        }
    }
}
