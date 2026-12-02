# 開発・検証状況

2026-12-01時点。主端末はiPhone 11、開発と先行検証はiPhone 16（8GB RAM）。通常運用ではUbuntu 22.04のPCにマイク・スピーカー・iPhoneをUSB接続し、DockerコンテナがPC側の音声を扱う。

- [引き継ぎドキュメント（最新まとめ）](Handover.md) · [実機チェック表](DeviceTest-6.1.md)
- [初期設計](Architecture.md) · [TestFlight設定](TestFlight.md) · [VOICEVOX連携](VoicevoxIntegration.md) · [ボイスクローニング](VoiceCloning.md)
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
| `124a75c` | LLMサンプラーを Greedy 固定から確率的サンプラーチェーン（`Repeat Penalty` / `Top-K` / `Top-P` / `Min-P` / `Temperature`）へ変更、思考モード（Thinking）切替・応答上限トークン設定 GUI・`Qwen3-4B` プリセット追加、Haru-4B の 12GB 端末向け注意表示を明確化。実機で LFM2 / Qwen3-1.7B からのしりとり改善を確認。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46635564888) |
| `b0477e6` | Hugging Face LLM 検索にパラメータ数フィルタ（`〜1B / 1B〜2B / 2B〜4B / 4B〜8B / 8B+`）＆バッジ表示を追加、ホーム画面に思考トークン上限・サンプラー設定の折りたたみ UI を配置、PC 側 TTS（VOICEVOX 等）向けに iPhone 側 TTS をロード・実行しない省メモリモードを追加（PC 側 `continuous_conversation.py` も WAV なし JSON 受信に対応）。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46641872501) |
| `dd7fef7` | Hugging Face モデル説明（README）の iOS 18 端末内日本語翻訳（`Translation` フレームワーク）、ASR / LLM / TTS 単体性能テスト画面（`ComponentBenchmarkView`、直接音声入力テスト対応）、接続タブへの会話タブ同等設定（ロード/解放・メモリバー・実行モード・推論設定・キャラクター設定・会話ログ）の統合を追加。[アップロード](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46647404521) |

## 現在の実装構成（2026-12-01時点）

- **LLM (`App/LocalLanguageModel.swift`)**: `llama.cpp b12864`（Metal + Flash Attention + KVキャッシュ`Q8_0`量子化 + Prompt Prefix Caching）。Gemma 4専用テンプレート、ChatMLフォールバック、`<think>` / `<|thought>` 制御（思考モード ON/OFF・思考トークン上限 `+128〜+1024`）、応答上限トークン（`64〜1024`）、サンプラーチェーン（自然/安定/創造的/Greedy プリセット＋詳細パラメータ）、および`libmtmd` + `mmproj`による直接音声入力（ASRバイパス、最大30秒）に対応。
- **ASR (`App/SpeechModelStore.swift`, `App/SpeechModelBrowser.swift`)**: iPhone標準（オンデバイス）とWhisperKit（Core ML / ANE最適化）。コンテナUUID変更に強い相対パス管理、対応言語フィルタ（多言語 / 英語専用 / すべて）、英語専用モデル警告に対応。
- **TTS (`App/ConversationSpeech.swift`, `App/SpeechModelStore.swift`, `App/SpeechTextPreprocessor.swift`)**: iPhone標準、Kokoro（日本語 / 英語）、PocketTTS複製音声（英語）。日本語TTS前にMarkdown記号除去・英単語カタカナ変換を自動適用。PC接続時は **PC側TTSモード（VOICEVOX等）** により iPhone側TTSのロード・実行をスキップしてメモリを 0 MB 扱いに節約可能。
- **Full-Duplex (`App/FullDuplexStore.swift`, `App/FullDuplexView.swift`)**: `HaruKit`（MLX / `speech.cpp`）を統合。実機確認の結果、最小の公開量子化版 `Haru-4B-Q4_K.gguf`（約4.52GB）でも作業メモリ込みで約 5.1〜5.7 GB を要するため、**8GB RAM（iPhone 16）および 4GB RAM（iPhone 11）では OOM となり 12GB RAM 以上端末向け**と判明。UI 上に注意表示を明記済み。
- **単体性能テスト (`App/ComponentBenchmarkView.swift`)**: ASR 単体・LLM 単体（テキスト＋`mmproj`直接音声）・TTS 単体（カタカナ前処理後テキスト確認含む）を互いにロードせず単独で動作確認・処理時間（ms）計測可能。
- **メモリ管理・UI (`App/MemoryMetrics.swift`, `App/MainTabs.swift`, `App/HubBrowser.swift`, `App/ModelPresets.swift`, `App/MarkdownDocumentView.swift`)**:
  - `os_proc_available_memory()` + `phys_footprint` による実機プロセス上限の動的取得と積み上げメモリバー、各モデル選択時の高速応答収容判定バー、会話可能ターン数目安（思考・応答上限トークン連動）。
  - 「高速応答モード（全常駐）」と「高知能モード（順次ロード・解放）」の切替、ロード中モーダルオーバーレイ、個別／一括ロード＆解放、会話タブ・接続タブ双方でのフル操作対応。
  - Hugging Face のソート・クイックタグ・パラメータ数フィルタ・QAT/無検閲/量子化フィルタ・`README.md` Markdown表示＆iOS 18 端末内日本語翻訳、全モデル共通のダウンロード進捗（受信量・速度・残り時間・完了予定時刻）。

## 残っている確認と課題

- **iPhone 16での最新ビルド（`dd7fef7`）の実機検証**:
  - モデル説明（README）の iOS 18 端末内日本語翻訳の動作確認。
  - ASR / LLM / TTS 単体性能テスト画面での各モデル速度・精度比較（および Gemma 4 `libmtmd` + `mmproj` 直接音声入力の ASR あり vs なし比較）。
  - 接続タブの新 UI と **PC 側 TTS モード（`--events` / `--stream`）＋ VOICEVOX 連携** の実機受け入れ確認。
- **iPhone 11（4GB RAM・本番デプロイ対象）での性能と安定性**:
  - 4GB 制限下での最適構成（PC 側 TTS スキップ＋iPhone 標準 ASR＋KV `Q8_0`＋`n_ctx` 自動安全調整）で、`Qwen3-1.7B (Q4_K_M / Q6_K + Thinking)`、`Qwen3-4B (IQ3_XS/M)`、`Gemma 3 4B QAT (IQ3_XS)`、`Phi-4-mini (IQ3_XS)` のピークメモリ、応答時間、日本語品質を比較計測（詳細は [Handover.md](Handover.md) 参照）。
- **PC 側 VOICEVOX 連携ブリッジの整備**: 現状 `pc/continuous_conversation.py --events` / `--stream` が応答 JSON を標準出力へ出すところまで対応済み。VOICEVOX Engine への接続・発話アダプターは必要に応じて追加。
- **USB 全二重会話・AEC**: PC 側の発話中逐次認識およびスピーカー運用向けの内蔵エコーキャンセルは未実装。
- **日本語ボイスクローニング**: 現状 PocketTTS 複製音声は英語用。日本語の端末内クローンや GPU PC 追加学習パイプラインは未実装（[VoiceCloning.md](VoiceCloning.md)）。
