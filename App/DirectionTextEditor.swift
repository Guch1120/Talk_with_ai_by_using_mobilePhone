import SwiftUI
import UIKit

/// Lightweight fixed-height `UITextView` wrapper that:
/// 1. Avoids SwiftUI `List` row-height relayout on every keystroke.
/// 2. Skips binding sync while Japanese IME composition (`markedTextRange`) is active, eliminating input lag.
/// 3. Exposes live `selectedRange` so inline TTS direction tags can wrap selected words/sentences or insert at the caret.
struct DirectionTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selectedRange: NSRange
    var placeholder: String = "読み上げるテキスト"

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.backgroundColor = .clear
        tv.isScrollEnabled = true
        tv.autocorrectionType = .default
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 2, bottom: 6, right: 2)
        tv.text = text
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Add a native keyboard accessory toolbar with a "完了" (Done) button so the keyboard can always be dismissed cleanly.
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
        context.coordinator.textView = tv
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        // Never overwrite text while IME composition is in progress.
        if uiView.markedTextRange == nil, uiView.text != text {
            uiView.text = text
            let maxLen = (text as NSString).length
            let clampedLoc = max(0, min(selectedRange.location, maxLen))
            let clampedLen = max(0, min(selectedRange.length, maxLen - clampedLoc))
            let targetRange = NSRange(location: clampedLoc, length: clampedLen)
            if uiView.selectedRange != targetRange {
                uiView.selectedRange = targetRange
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: DirectionTextEditor
        weak var textView: UITextView?

        init(_ parent: DirectionTextEditor) {
            self.parent = parent
        }

        @objc func dismissKeyboard() {
            textView?.resignFirstResponder()
        }

        func textViewDidChange(_ textView: UITextView) {
            // Defer syncing during Japanese IME conversion so typing stays instantaneous.
            guard textView.markedTextRange == nil else { return }
            let newText = textView.text ?? ""
            if parent.text != newText {
                parent.text = newText
            }
            let sel = textView.selectedRange
            if parent.selectedRange != sel {
                parent.selectedRange = sel
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard textView.markedTextRange == nil else { return }
            let sel = textView.selectedRange
            if parent.selectedRange != sel {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.selectedRange = sel
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            let newText = textView.text ?? ""
            if parent.text != newText {
                parent.text = newText
            }
            parent.selectedRange = textView.selectedRange
        }
    }
}
