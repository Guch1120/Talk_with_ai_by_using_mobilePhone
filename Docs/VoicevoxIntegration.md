# PC側 VOICEVOX 連携ガイド

iPhone 側で音声合成（TTS）を行わず、PC 側にすでにある **VOICEVOX 環境**（VOICEVOX Engine HTTP API または ROS 2 ノード）へ応答テキストを渡して発話させるための仕様と手順です。

## 1. 全体構成とメリット

```text
PCマイク ─(Docker / continuous_conversation.py)─► USB (iproxy:8765) ─► iPhone (ASR + LLM のみ)
                                                                              │
PCスピーカー ◄─ 既存 VOICEVOX 環境 ◄─(JSON stdout または ROS 2 トピック)───────┘
```

- **iPhone 側の省メモリ化**: 接続タブで **「PC側でTTSを行う」** を ON にすると、iPhone 側の TTS モデル（Kokoro / PocketTTS 等）を即時解放・スキップし、TTS メモリ消費を **0 MB** にできます。
- 特に本番対象の **iPhone 11（4 GB RAM）** では、浮いたメモリをそのまま LLM へ回せるため、より賢い LLM を安定して動かせます。

## 2. iPhone 側の設定

1. アプリの **「接続」タブ** を開く。
2. **「PC側でTTSを行う（VOICEVOX等・iPhoneのTTSをスキップ）」** を **ON** にする。
3. USB 待ち受けを **「開始」** する（ポート `127.0.0.1:8765`）。

> この状態で PC から `--events` 付きでリクエストを送ると、iPhone は WAV を生成せず応答テキストの JSON のみを返します。

## 3. 出力データ形式（PC 側 `pc/continuous_conversation.py`）

PC 側で `pc/continuous_conversation.py` を起動すると、**デフォルトで** 1 ターン完了ごとに **標準出力（stdout）へ 1 行 1 JSON** が出力されます（進捗ログやエラーは `stderr` へ出力されるため、パイプでそのまま機械処理できます。不要な場合のみ `--no-events` を指定）。

```json
{"transcript": "ユーザーの発話テキスト", "reply": "AIの応答テキスト"}
```

### 実行コマンド例（USB 経由・`iproxy 8765 8765` 起動済み前提）

```bash
# 標準起動（毎ターン stdout へ JSON を自動出力）
python3 pc/continuous_conversation.py

# ストリーミング＋割り込み対応
python3 pc/continuous_conversation.py --stream --interrupt

# 毎ターンの最新応答を JSON ファイルへ上書き保存（既存スクリプトから読み込みたい場合）
python3 pc/continuous_conversation.py --json-file latest_reply.json

# 全ターンの履歴を JSON Lines ファイルへ追記保存
python3 pc/continuous_conversation.py --jsonl-file dialogue.jsonl
```

※ `--stream` モードでも、iPhone 側で「PC側でTTSを行う」が ON の場合は音声チャンク（`kind=0`）を送らず、応答確定時に JSON イベント（`kind=1`）のみを返送します。

## 4. 既存 VOICEVOX 環境への 2 つの接続方式

### 方式 A: ROS 2 トピック経由で受け取る（推奨・ロボット統合向け）

リポジトリ同梱の [pc/ros/publish.py](../pc/ros/publish.py) へパイプすることで、標準出力の JSON をそのまま ROS 2 トピックへ配信できます。

```bash
python3 pc/continuous_conversation.py --hands-free --events \
  | python3 pc/ros/publish.py
```

| 項目 | 値 |
| --- | --- |
| ノード名 | `talk_with_ai_dialogue` |
| 発話認識トピック | `talk_with_ai/transcript`（`std_msgs/msg/String`） |
| AI 応答トピック | `talk_with_ai/reply`（`std_msgs/msg/String`） |

既存の VOICEVOX ROS 2 ノードが `talk_with_ai/reply` を購読（またはリマップ）すれば、テキストを受け取って即座に読み上げられます。

### 方式 B: 標準出力 JSON を VOICEVOX Engine HTTP API へ直接パイプする

PC 上で VOICEVOX Engine（既定 `http://127.0.0.1:50021`）が動いている場合、以下のような最小 Python スクリプトにパイプするだけで連携できます。

```python
import json, subprocess, sys, urllib.parse, urllib.request

ENGINE = "http://127.0.0.1:50021"
SPEAKER = 1  # ずんだもん（あまあま）= 1 等、環境に合わせて変更

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    reply = json.loads(line).get("reply", "").strip()
    if not reply:
        continue
    q = urllib.parse.urlencode({"text": reply, "speaker": SPEAKER})
    req1 = urllib.request.Request(f"{ENGINE}/audio_query?{q}", method="POST")
    query_json = urllib.request.urlopen(req1).read()
    req2 = urllib.request.Request(
        f"{ENGINE}/synthesis?speaker={SPEAKER}",
        data=query_json,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    wav = urllib.request.urlopen(req2).read()
    subprocess.run(["aplay", "-q", "-t", "wav"], input=wav, check=False)
```

実行例：
```bash
python3 pc/continuous_conversation.py --hands-free --events | python3 voicevox_bridge.py
```

## 5. 他 PC の開発環境・AI エージェント向けメモ

- PC 側 TTS モード時は iPhone 側の `SpeechTextPreprocessor`（カタカナ前処理）は通りません（LLM への日本語システムプロンプト指示「マークダウン記号を使わず、英単語や略語はカタカナで書く」はそのまま効きます）。
- 割り込み（`--interrupt`）時に VOICEVOX の再生中音声を止めたい場合は、PC 側の `aplay` プロセス（または ROS 2 再生ノード）へキャンセル通知を送る拡張を追加してください。
