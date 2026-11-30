# 開発・検証状況

2026-12-01時点。主端末はiPhone 11、開発と先行検証はiPhone 16（8GB RAM）。通常運用ではUbuntu 22.04のPCにマイク・スピーカー・iPhoneをUSB接続し、DockerコンテナがPC側の音声を扱う。

- [実機チェック表](DeviceTest-6.1.md)
- [初期設計](Architecture.md) · [TestFlight設定](TestFlight.md) · [ボイスクローニング](VoiceCloning.md)
- 開発セッション履歴: [Codexセッション (〜2026-11-30)](codex-session-01a22b99-3792-74c2-bbb4-c17effde1661.md) · [Antigravityセッション (2026-11-30〜12-01)](antigravity-session-ad66932e-d97e-45f6-a1d1-3461b4608f46.md)

## ビルドと検証

| ビルド / コミット | 収録内容と確認結果 |
| --- | --- |
| 0.1.0 (4.1) | iPhone 16でUSBのPCMエコー、および日本語テスト音声を入力してASR・LLM・TTSを通した応答WAVをPCへ返す処理を確認。初回の会話リクエストは約9.8秒。物理スピーカーからの出音は未確認。 |
| 0.1.0 (5.1) | 会話・モデル・接続・設定のタブ、ダウンロード進捗・予測、許可表示を追加。同一の短い日本語入力をモデル読み込み後に3回送信し、WAV受信まで約0.55〜0.67秒。 |
| 0.1.0 (6.1) | Hugging FaceのLLM・ASR検索、複数GGUF選択、履歴、Kokoro、PCハンズフリー・割り込み、任意ROS 2出力を追加。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46253030222) |
| 0.1.0 (7.1) | iPhone単体の録音・再生、USB逐次送受信、PocketTTS複製音声を追加。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46376375383) |
| `0a01456` | Entitlement（`increased-memory-limit` / `extended-virtual-addressing`）＋CI埋め込み、Gemma 4チャットテンプレート・`LlamaLogCapture`・KVキャッシュ再利用（Prompt Prefix Caching）、GUI/UX刷新、HFソート・README Markdown表示、ASR/TTS統一ダウンロード進捗を追加。iPhone 16でGemma 4 E2Bのロード成功を確認。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46440640538) |
| `b2ec3a9` | `llama.cpp`を最新`b12864`へ更新（CIビルド先を`generic/platform=iOS`に変更）、KVキャッシュ`Q8_0`量子化、WhisperKit相対パス保存＆自動マイグレーション、日本語ASR強制＆英語専用モデル警告、会話画面ワンタップロードを追加。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46454667459) |
| `ef4aa3c` | モデル別メモリ使用量バー・ホーム合計メモリバー・会話可能ターン数目安、`HaruKit`（[haru-4b-iphone](https://github.com/Guch1120/haru-4b-iphone)）によるFull-Duplexモード統合、ASR言語フィルタ、5秒録音制限撤廃、おすすめプリセット（Qwen3 / Gemma 4 / Haru）を追加。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46460718702) |
| `3fbf1be` | 「高速応答モード（全常駐）」と「高知能モード（順次ロード・解放）」の2モード化、各モデル選択時の高速応答収容判定バー、WhisperKitのANE最適化説明、LFM2プリセット、LLMクイックタグ・QAT/無検閲/量子化フィルタを追加。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46464247836) |
| `7701ca5` | `libmtmd` + `mmproj`によるマルチモーダルLLMへの直接音声入力（ASRスキップ・最大30秒）、TTS日本語読み上げ前処理（Markdown除去・英単語カタカナ変換）、会話画面からの個別／全モデル解放、Haru-4B省メモリ版`Q4_K`（約4.5GB）＆任意GGUF読み込みを追加。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46466974555) |
| `f3f2724` | モデルロード中の全画面モーダルオーバーレイ（誤操作防止）を追加し、会話・モデル・設定タブの情報階層を整理。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46470684760) |

## 現在の実装構成（2026-12-01時点）

- **LLM (`App/LocalLanguageModel.swift`)**: `llama.cpp b12864`（Metal + Flash Attention + KVキャッシュ`Q8_0`量子化 + Prompt Prefix Caching）。Gemma 4専用テンプレート、ChatMLフォールバック、`<think>`除去、および`libmtmd` + `mmproj`による直接音声入力（ASRバイパス、最大30秒）に対応。
- **ASR (`App/SpeechModelStore.swift`, `App/SpeechModelBrowser.swift`)**: iPhone標準（オンデバイス）とWhisperKit（Core ML / ANE最適化）。コンテナUUID変更に強い相対パス管理、対応言語フィルタ（多言語 / 英語専用 / すべて）、英語専用モデル警告に対応。
- **TTS (`App/ConversationSpeech.swift`, `App/SpeechModelStore.swift`, `App/SpeechTextPreprocessor.swift`)**: iPhone標準、Kokoro（日本語 / 英語）、PocketTTS複製音声（英語）。日本語TTS前にMarkdown記号除去・英単語カタカナ変換を自動適用。
- **Full-Duplex (`App/FullDuplexStore.swift`, `App/FullDuplexView.swift`)**: `HaruKit`（MLX / `speech.cpp`）を統合。標準MLX版（約5.5GB）・`speech.cpp` Q6_K版（約5.6GB）に加え、8GB端末向けの省メモリ版`Haru-4B-Q4_K.gguf`（約4.5GB）および任意GGUF読み込みに対応。
- **メモリ管理・UI (`App/MemoryMetrics.swift`, `App/MainTabs.swift`, `App/HubBrowser.swift`, `App/ModelPresets.swift`, `App/MarkdownDocumentView.swift`)**:
  - `os_proc_available_memory()` + `phys_footprint` による実機プロセス上限の動的取得と積み上げメモリバー、各モデル選択時の高速応答収容判定バー、会話可能ターン数目安。
  - 「高速応答モード（全常駐）」と「高知能モード（順次ロード・解放）」の切替、ロード中モーダルオーバーレイ、個別／一括ロード＆解放。
  - Hugging Face のソート・クイックタグ・QAT/無検閲/量子化フィルタ・`README.md` Markdown表示、全モデル共通のダウンロード進捗（受信量・速度・残り時間・完了予定時刻）。

## 残っている確認と課題

- **iPhone 16での最新ビルド（`f3f2724`）の実機検証**:
  - `libmtmd` + `mmproj` による Gemma 4 直接音声入力（ASRあり vs なしの精度・メモリ比較）。
  - TTS 日本語カタカナ前処理による Kokoro 日本語の読み上げ品質確認。
  - Haru-4B 省メモリ版 `Haru-4B-Q4_K.gguf`（約 4.5 GB）が 8GB の iPhone 16 でロード・会話できるかの確認（標準 MLX 版 約 5.5 GB は空きメモリ不足でロード不可だった）。
  - ロード中オーバーレイ・整理済み GUI・時間無制限録音の操作確認。
  - 実際の USB マイク・スピーカーでの PC 連携受け入れ確認。
- **iPhone 11（4GB RAM）での性能と安定性**: 起動直後とウォーム状態の応答時間、高知能モード／軽量プリセット（Qwen3-0.6B / LFM2-1.2B）でのピークメモリと連続会話時の発熱計測。
- **USB 全二重会話・AEC**: PC 側の発話中逐次認識およびスピーカー運用向けの内蔵エコーキャンセルは未実装。
- **日本語ボイスクローニング**: 現状 PocketTTS 複製音声は英語用。日本語の端末内クローンや GPU PC 追加学習パイプラインは未実装（[VoiceCloning.md](VoiceCloning.md)）。
