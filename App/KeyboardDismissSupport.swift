import SwiftUI
import UIKit

enum KeyboardHelper {
    @MainActor
    static func dismiss() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

/// Adds interactive scroll-to-dismiss and a keyboard "完了" (Done) toolbar button
/// to any Form/List/ScrollView containing SwiftUI `TextField`s.
struct KeyboardDismissToolbarModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完了") {
                        KeyboardHelper.dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
    }
}

extension View {
    func keyboardDismissToolbar() -> some View {
        modifier(KeyboardDismissToolbarModifier())
    }
}

/// Smooth, zero-relayout UIKit `UITextView` for multi-line inputs inside SwiftUI `Form`/`List`.
/// Avoids per-keystroke SwiftUI `Form` relayout lag (especially noticeable during Japanese IME composition)
/// while always providing a built-in keyboard "完了" (Done) toolbar button.
struct FastInlineTextView: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String = ""
    var minHeight: CGFloat = 68

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = UIFont.preferredFont(forTextStyle: .subheadline)
        tv.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.55)
        tv.layer.cornerRadius = 8
        tv.layer.borderWidth = 0.5
        tv.layer.borderColor = UIColor.separator.cgColor
        tv.isScrollEnabled = true
        tv.textContainerInset = UIEdgeInsets(top: 7, left: 6, bottom: 7, right: 6)
        tv.text = text

        let placeholderLabel = UILabel()
        placeholderLabel.text = placeholder
        placeholderLabel.font = UIFont.preferredFont(forTextStyle: .subheadline)
        placeholderLabel.textColor = UIColor.placeholderText
        placeholderLabel.numberOfLines = 0
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.isHidden = !text.isEmpty
        tv.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.topAnchor.constraint(equalTo: tv.topAnchor, constant: 7),
            placeholderLabel.leadingAnchor.constraint(equalTo: tv.leadingAnchor, constant: 10),
            placeholderLabel.trailingAnchor.constraint(equalTo: tv.trailingAnchor, constant: -10),
        ])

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
        context.coordinator.placeholderLabel = placeholderLabel
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.textView = uiView
        if !context.coordinator.isEditing && uiView.text != text {
            uiView.text = text
        }
        context.coordinator.placeholderLabel?.isHidden = !(uiView.text ?? "").isEmpty
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        @Binding var text: String
        var isEditing = false
        weak var textView: UITextView?
        weak var placeholderLabel: UILabel?

        init(text: Binding<String>) {
            _text = text
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            isEditing = true
        }

        func textViewDidChange(_ textView: UITextView) {
            placeholderLabel?.isHidden = !textView.text.isEmpty
            // Commit when IME composition is not active so saving a sheet without dismissing keyboard still captures text,
            // while skipping per-character relayout during active Japanese IME composition.
            if textView.markedTextRange == nil {
                text = textView.text
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            isEditing = false
            text = textView.text
            placeholderLabel?.isHidden = !textView.text.isEmpty
        }

        @objc func dismissKeyboard() {
            if let tv = textView {
                text = tv.text
                tv.resignFirstResponder()
            }
        }
    }
}
