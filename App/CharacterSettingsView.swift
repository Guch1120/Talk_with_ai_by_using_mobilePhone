import SwiftUI

struct CharacterSettingsView: View {
    @AppStorage("character.name") private var name = ""
    @AppStorage("character.systemPrompt") private var systemPrompt = ""
    @AppStorage("character.longTermMemory") private var longTermMemory = ""

    var body: some View {
        Form {
            Section("名前") {
                TextField("キャラクター名", text: $name)
            }

            Section {
                TextField("役割、口調、応答方針", text: $systemPrompt, axis: .vertical)
                    .lineLimit(4...12)
                    .accessibilityLabel("システムプロンプト")
            } header: {
                Text("システムプロンプト")
            }

            Section {
                TextField("覚えておく情報や好み", text: $longTermMemory, axis: .vertical)
                    .lineLimit(4...12)
                    .accessibilityLabel("長期メモリ")
            } header: {
                Text("長期メモリ")
            } footer: {
                Text("入力内容はこの端末に保存され、次の応答から反映されます。")
            }
        }
        .navigationTitle("キャラクター設定")
    }
}
