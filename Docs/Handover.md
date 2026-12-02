# 引き継ぎドキュメント（2026-12-01 時点）

このドキュメントは、次の開発セッションや別エージェントが最短で状況・技術判断・運用手順を把握するためのまとめです。詳細な履歴は [Status.md](Status.md) および各セッションログを参照してください。

## 1. プロジェクト概要とハードウェア前提

- **目的**: Ubuntu 22.04（Docker コンテナ）と iPhone を USB 接続し、PC 側でマイク・スピーカー（および任意で ROS 2 / VOICEVOX 連携）、iPhone 側でオンデバイス推論（ASR / LLM / TTS）を行うロボット用音声会話アプリ。
- **本番デプロイ対象**: **iPhone 11（4 GB RAM）** — メモリ制約が非常に厳しいため、省メモリ設計（PC 側 TTS スキップ、iPhone 標準 ASR、高知能モード、KV キャッシュ Q8_0 等）を重視する。
- **開発・先行検証機**: **iPhone 16（8 GB RAM）** — アプリ実利用可能上限は `increased-memory-limit` 込みで約 4.0〜5.0 GB。
- **最新デプロイ済みコミット**: `dd7fef7`（TestFlight [Run 46647404521](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/actions/runs/46647404521) 成功済み）

## 2. 2026-12-01 セッションで確定した重要知見・変更点

### 実機検証で判明したこと
1. **Haru-4B（Full-Duplex）は 8 GB / 4 GB iPhone では物理的に OOM**:
   - `sakasegawa/Haru-4B-GGUF` の最小量子化 `Haru-4B-Q4_K.gguf` でも約 4.52 GB あり、`speech.cpp` 作業メモリ込みで約 5.1〜5.7 GB を要するため、iPhone 16（8 GB）でも OOM となる。12 GB RAM 以上の端末向けとして UI に明記済み。
   - iPhone 11 / 16 での本命は **ASR + LLM + TTS パイプライン**（または `mmproj` 直接音声入力）＋ PC 側ハンズフリー/割り込み（`--hands-free --stream --interrupt`）。
2. **小型 LLM（LFM2-1.2B / Qwen3-1.7B）の日本語品質とサンプラー改善**:
   - 従来の Greedy 固定（`llama_sampler_init_greedy`）が日本語の不自然さ・繰り返しの原因の一つだったため、確率的サンプラーチェーン（既定: 自然 `T=0.70 / Top-P=0.85 / Top-K=40 / Min-P=0.05 / Repeat=1.10`）＋思考モード（Thinking）切替を導入。しりとり等の応答が改善した。
3. **PC 側 VOICEVOX 構成でのメモリ節約**:
   - PC 側で VOICEVOX 等を使って TTS を行うケース向けに、iPhone 側で TTS をロード・実行しない **「PC側でTTSを行う」モード** を追加。iPhone 側の TTS メモリを 0 MB にできるため、特に iPhone 11（4 GB）でより賢い LLM を選択しやすくなる。

### 今回追加した主な機能（`124a75c` → `b0477e6` → `dd7fef7`）
- **LLM 推論品質・GUI 制御** (`App/LocalLanguageModel.swift`, `App/MainTabs.swift`, `App/MemoryMetrics.swift`):
  - サンプラーチェーン（プリセット: 自然 / 安定・正確 / 創造的 / Greedy ＋ 詳細スライダー）
  - 思考モード（Thinking）ON/OFF、思考トークン上限（`+128〜+1024`）、応答上限トークン（`64〜1024`）
  - ホーム（会話タブ）および接続タブに折りたたみ（`DisclosureGroup`）で配置し、再ロード不要で即時反映
- **Hugging Face LLM 検索の強化** (`App/HuggingFaceCatalog.swift`, `App/HubBrowser.swift`):
  - パラメータ数フィルタ（`〜1B / 1B〜2B / 2B〜4B / 4B〜8B / 8B+`）とモデル名からの自動バッジ表示
  - モデル説明（`README.md`）の **iOS 18 端末内日本語翻訳**（`import Translation` / `TranslationSession`）
- **ASR / LLM / TTS 単体性能テスト画面** (`App/ComponentBenchmarkView.swift`, `App/TalkWithAIApp.swift`):
  - 他モデルをロードせずに ASR 単体・LLM 単体（テキスト / `mmproj` 直接音声）・TTS 単体（カタカナ前処理確認＋再生）の動作と所要時間（ms）を計測可能
- **接続タブの機能統合 & PC 側 TTS モード** (`App/MainTabs.swift`, `App/TalkWithAIApp.swift`, `pc/continuous_conversation.py`):
  - 接続タブに会話タブ同等のフル設定（個別/一括ロード＆解放、メモリバー、実行モード、推論設定、キャラクター設定、会話ログ）を統合
  - PC 側 TTS モード ON 時は iPhone の TTS を即時解放＆スキップし、`--stream` / `--hands-free --events` で応答テキスト JSON のみ PC へ返送

## 3. 主要ファイルマップ

| ファイル | 役割 |
| --- | --- |
| `App/TalkWithAIApp.swift` | アプリ状態管理（`AudioProbe`）、USB 通信（ポート 8765 / ストリーミング）、PC 側 TTS スキップ、単体テスト実行メソッド |
| `App/LocalLanguageModel.swift` | `llama.cpp b12864` ラッパー、サンプラーチェーン、思考モード制御、`libmtmd` + `mmproj` 直接音声入力 |
| `App/MainTabs.swift` | 会話・モデル・接続・設定の4タブ UI、共通 `PipelineControlSection`・`LLMInferenceSettingsContent`、ロード中モーダルオーバーレイ |
| `App/ComponentBenchmarkView.swift` | ASR / LLM / TTS 単体性能テスト画面 |
| `App/HubBrowser.swift` / `App/HuggingFaceCatalog.swift` | Hugging Face 検索（パラメータ数/タグ/量子化フィルタ）、README Markdown 表示＆端末内日本語翻訳 |
| `App/MemoryMetrics.swift` | 実機プロセス上限計測、積み上げメモリバー、高速応答収容判定バー、会話ターン目安 |
| `App/SpeechModelStore.swift` / `App/SpeechTextPreprocessor.swift` | WhisperKit / Kokoro / PocketTTS 管理、日本語 TTS カタカナ前処理 |
| `App/FullDuplexStore.swift` / `App/FullDuplexView.swift` | Haru-4B（12 GB 端末向け）管理画面 |
| `pc/continuous_conversation.py` | PC 側ハンズフリー・ストリーミング・割り込み・JSON イベント出力（WAV なし受信対応済み） |

## 4. 開発・ビルド・デプロイ時の注意メモ

- **Git プッシュ**: この環境の `origin` は HTTPS URL だが、`gh` CLI が SSH プロトコルで認証済みのため、プッシュ時は以下を使用すると認証プロンプトで止まらない：
  ```bash
  git push git@github.com:Guch1120/Talk_with_ai_by_using_mobilePhone.git main
  ```
- **iOS ビルド & TestFlight 配布**:
  - コンパイル確認のみ: `gh workflow run ios-build.yml --ref main`（約 5〜7 分）
  - TestFlight 配布: `gh workflow run testflight.yml --ref main`（約 12〜14 分）
- **`llama.cpp b12864` C API 注意点**:
  - `llama_sampler_init_penalties` は 5 引数 `(n_vocab, penalty_last_n, penalty_repeat, penalty_freq, penalty_present)`。第1引数に `llama_vocab_n_tokens(vocabulary)` を渡すこと。
- **SwiftUI `SWIFT_VERSION: "5.0"`**: `Section` や `VStack` 直下の子要素数が 10 個を超えないようグループ化を意識すること。

## 5. iPhone 11（4 GB RAM）向け：賢さを保ちやすい推奨 LLM と運用構成

iPhone 11（物理 4 GB RAM）では `increased-memory-limit` を付与してもアプリ実利用上限は **約 2.2〜2.6 GB** が目安となる。普通に ASR・LLM・TTS を全部載せると 0.5B〜1B クラスしか入らず応答品質が落ちやすいが、以下の構成にすることで **LLM 単体に約 1.8〜2.2 GB** を確保できる。

### 推奨の省メモリ構成（本番ロボット運用）
- **TTS**: 「PC側でTTSを行う」を **ON**（PC 側 VOICEVOX へテキスト送信 → iPhone 側 TTS メモリ **0 MB**）
- **ASR**: **iPhone 標準（オンデバイス）** を使用（約 80 MB・追加ロード不要）
- **LLM メモリ設定**: KV キャッシュ `Q8_0` ON、`n_ctx = 2048`（4096 以上を選んでもロード時に空きメモリ不足なら自動ダウングレードする安全ガード実装済み）

### 4 GB RAM に収まり「アホの子」になりにくい有力モデル候補

| 優先度 | モデル | 推奨量子化（ファイル目安） | 特徴・向いている用途 |
| --- | --- | --- | --- |
| ◎ 本命 | **Qwen3-1.7B** | `Q4_K_M`（約 1.1 GB） / `Q6_K`（約 1.45 GB） | 4 GB 端末でも余裕があり、日本語会話と指示追従のバランスが最良。**思考モード ON** にするとしりとり・計算・ルール遵守が大きく改善する。 |
| ○ 賢さ優先 | **Qwen3-4B** | `IQ3_XS`（約 1.85 GB） / `IQ3_M`（約 2.05 GB） | 小型モデルの Q8 より「4B の高効率 3bit（IQ3）」のほうが知識量・文脈理解で上回りやすい。PC 側 TTS スキップ前提で実機検証の第一候補。 |
| ○ 日本語自然 | **Gemma 3 4B QAT** | `IQ3_XS` / `Q3_K_S`（約 1.8〜2.1 GB） | QAT（量子化認識学習）ベースのため、低ビット圧縮しても日本語の崩れ・劣化が少ない。 |
| ○ 論理寄り | **Phi-4-mini-instruct (3.8B)** | `IQ3_XS` / `Q3_K_S`（約 1.7〜2.0 GB） | 論理・手順整理・指示追従に強い。 |
| △ 比較候補 | **Sarashina2.2-1B / 3B**・**RakutenAI-2.0-mini-1.5B** | `Q4_K_M`（約 0.9〜2.0 GB） | 日本語特化モデル。雑談の自然な言い回しを比較検証したい場合に有用。 |

## 6. 次に進めるべき優先タスク

1. **iPhone 16 / iPhone 11 での実機ベンチマークと最適モデル選定**:
   - 上記「PC 側 TTS モード ON ＋ iPhone 標準 ASR」構成で、`Qwen3-1.7B (Q4_K_M / Q6_K + Thinking)` と `Qwen3-4B (IQ3_XS)` / `Gemma 3 4B QAT (IQ3_XS)` を単体性能テスト画面で比較計測。
2. **PC 側 VOICEVOX 連携（[VoicevoxIntegration.md](VoicevoxIntegration.md) 参照）**:
   - `pc/continuous_conversation.py --events` の標準出力 JSON（`{"transcript": ..., "reply": ...}`）を直接 VOICEVOX Engine HTTP API へ渡すか、同梱の `pc/ros/publish.py` 経由で ROS 2 トピック（`talk_with_ai/reply`）として既存 VOICEVOX 環境へ連携する。
