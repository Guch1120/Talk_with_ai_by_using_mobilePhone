import SwiftUI
import UIKit

/// Fast fixed-height `UITextView` editor backed by `UserDefaults` that avoids per-keystroke
/// SwiftUI `Form` relayout lag and always provides a keyboard "完了" (Done) toolbar button.
private struct FastDefaultsTextEditor: UIViewRepresentable {
    let defaultsKey: String
    let placeholder: String

    func makeCoordinator() -> Coordinator {
        Coordinator(defaultsKey: defaultsKey)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.backgroundColor = .clear
        tv.isScrollEnabled = true
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 2, bottom: 6, right: 2)
        tv.text = UserDefaults.standard.string(forKey: defaultsKey) ?? ""
        tv.accessibilityLabel = placeholder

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
        context.coordinator.textView = uiView
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let defaultsKey: String
        weak var textView: UITextView?

        init(defaultsKey: String) {
            self.defaultsKey = defaultsKey
        }

        @objc func dismissKeyboard() {
            saveCurrent()
            textView?.resignFirstResponder()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            saveCurrent()
        }

        private func saveCurrent() {
            guard let text = textView?.text else { return }
            UserDefaults.standard.set(text, forKey: defaultsKey)
        }
    }
}

struct CharacterSettingsView: View {
    @AppStorage("character.name") private var name = ""

    var body: some View {
        Form {
            Section("名前") {
                TextField("キャラクター名", text: $name)
                    .submitLabel(.done)
            }

            Section {
                FastDefaultsTextEditor(
                    defaultsKey: "character.systemPrompt",
                    placeholder: "役割、口調、応答方針"
                )
                .frame(height: 150)
            } header: {
                Text("システムプロンプト")
            }

            Section {
                FastDefaultsTextEditor(
                    defaultsKey: "character.longTermMemory",
                    placeholder: "覚えておく情報や好み"
                )
                .frame(height: 120)
            } header: {
                Text("長期メモリ")
            } footer: {
                Text("入力内容は「完了」または画面を閉じたタイミングで端末に保存され、次の応答から反映されます。")
            }
        }
        .navigationTitle("キャラクター設定")
    }
}
