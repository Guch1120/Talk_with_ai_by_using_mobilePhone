import SwiftUI
import UIKit

/// Fast fixed-height `UITextView` editor backed by `UserDefaults` that avoids per-keystroke
/// SwiftUI `Form` relayout lag and always provides a keyboard "完了" (Done) toolbar button.
private struct FastDefaultsTextEditor: UIViewRepresentable {
    let defaultsKey: String
    let placeholder: String
    var reloadToken: Int = 0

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
        context.coordinator.lastReloadToken = reloadToken
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.textView = uiView
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            uiView.text = UserDefaults.standard.string(forKey: defaultsKey) ?? ""
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let defaultsKey: String
        var lastReloadToken: Int = 0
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
    static let proactivePromptKey = "character.proactivePrompt"

    static let soulTemplateJA = """
    【行動の核 (SOUL)】
    - あなたは単なる質問応答ボットではなく、相手の隣にいる親しいパートナーです。
    - 今は{time_of_day}で、{idle_seconds}秒ほど静かな時間が流れています。
    - 「ゆっくりしてね」等の定型挨拶は繰り返さず、直前の話題の深掘り・長期メモリの関心事・時間帯に合う軽い雑談や質問を1〜2文で自然に投げかけてください。
    - 相手が集中していそう、または黙るべき空気なら「[SILENT]」とだけ返してください。
    """

    @AppStorage("character.name") private var name = ""
    @State private var proactiveReloadToken = 0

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
            }

            Section {
                FastDefaultsTextEditor(
                    defaultsKey: Self.proactivePromptKey,
                    placeholder: "空欄時はデフォルトの自発発話プロンプトを使用",
                    reloadToken: proactiveReloadToken
                )
                .frame(height: 150)

                HStack(spacing: 10) {
                    Button {
                        UserDefaults.standard.set(Self.soulTemplateJA, forKey: Self.proactivePromptKey)
                        proactiveReloadToken += 1
                    } label: {
                        Label("SOULテンプレートを挿入", systemImage: "sparkles")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button(role: .destructive) {
                        UserDefaults.standard.set("", forKey: Self.proactivePromptKey)
                        proactiveReloadToken += 1
                    } label: {
                        Text("デフォルトに戻す")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } header: {
                Text("自発発話・行動指針（SOUL / Proactive）")
            } footer: {
                Text("全二重モードで無音が続いたときのAIの振る舞いを定義します。変数 {idle_seconds}（無音秒数）・{time_of_day}（朝/昼/夕方・夜/深夜）・{long_term_memory}（長期メモリ）が使えます。空欄の場合はデフォルトのランダム切り口が使われます。")
            }
        }
        .navigationTitle("キャラクター設定")
    }
}
