# Talk_with_ai_by_using_mobilePhone

ロボット用のオンデバイス会話アプリ。PCがUSBマイクとスピーカーを扱い、iPhoneがASR・LLM・TTSを担当する構成で開発しています。

USB音声疎通と、日本語の端末内会話の試作を実装しています。USB音声疎通モードは、モデルの準備なしで通信とPC側の音声デバイスを確認できます。

## USB音声疎通を試す

1. MacのXcodeで `xcodegen generate` が生成した `TalkWithAI.xcodeproj` を開きます。実機インストールにはSigning Teamと自分のBundle IDを設定します。GitHub Actionsの **iOS simulator build** は署名なしで手動実行できます。
2. iPhoneでアプリを開き、「開始」を押します。USBでUbuntuに接続し、iPhoneでPCを信頼します。ホストの `usbmuxd` サービスが動いている必要があります。
3. Ubuntuから次を実行します。PC側の転送・録音・再生はコンテナ内で行います。

```bash
docker build -t talk-with-ai-pc pc
docker run --rm --network none \
  --mount type=bind,src=/run/usbmuxd,dst=/var/run/usbmuxd,readonly \
  --device /dev/snd \
  talk-with-ai-pc bash run_probe.sh \
  --input-device plughw:CARD=Mic --output-device plughw:CARD=Speaker
```

`Mic` と `Speaker` はPC上の実際のALSAカード名に置き換えます。コンテナで `arecord -L` と `aplay -L` を使って確認できます。デフォルトのALSAデバイスを使う場合、二つの指定を省けます。コンテナに渡すのはホストのusbmuxdソケットと音声デバイスです。PCのネットワークへのポート公開は不要です。

3秒の録音が終わるとアプリへ送り、同じPCMが返ったことを検証してからPCで再生します。表示のミリ秒は録音と再生を除いた接続・往復時間です。PCMは16 kHz、モノラル、signed 16-bit little-endian。各方向とも4バイトのbig-endianバイト長が先頭に付きます。1接続につき1往復で、最大5秒分です。iPhone側はループバックで待ち受けます。新アプリでのUSB転送と実機起動は未検証です。

[設計・開発の進め方](Docs/Architecture.md)

[TestFlightとGitHub Secretsの設定](Docs/TestFlight.md)

[ボイスクローニングのPC試聴と端末転送の設計](Docs/VoiceCloning.md)

## 日本語の端末内会話を試す

「モデル」タブでQwen2.5 0.5Bの「ダウンロード」、または「GGUFファイルを読み込む」を選びます。まず小型のQwen2.5 0.5B Instruct Q4_K_Mを使用します。「会話」タブで「音声認識を許可」を押し、緑の「許可済み」を確認して「開始」を押します。iPhoneは日本語のオンデバイス認識が利用できる必要があります。

上のDockerコマンドの末尾に `--conversation` を追加します。PCで録音した音声はiPhoneに送られ、iPhone内でApple Speechによる文字起こし、llama.cppによる応答生成、iOS日本語音声によるWAV合成の順に処理されます。PC側で返ってきたWAVを再生します。通常の会話テストは1回の録音につき1応答です。文字起こしと応答はiPhone画面で確認でき、キャラクター設定は毎回読み直します。直近4往復を保持し、コンテキストに収まらない古いターンを省きます。「会話履歴をリセット」で短期履歴を消去できます。長期メモリは端末に保存されます。

通信では、会話要求に限り先頭4バイトの最上位ビットを立てます。残り31ビットはPCM長です。応答は4バイトの長さに続き、ステータス1バイトとWAV（成功時）またはUTF-8（失敗時）を返します。疎通用のPCMエコー形式も引き続き利用できます。

2026-11-29に、ビルド4.1をインストールしたiPhone 16で、DockerからのPCMエコーおよび、日本語テスト音声を送って応答WAVを受け取るまでを確認しました。会話1リクエストの往復は約9.8秒でした。スピーカー再生、応答音声の聞き取りやすさ、iPhone 11での実行はこの計測の対象外です。

## Hugging Faceのモデル切り替え

「モデル」タブでLLM・ASR・TTSを管理します。

- **LLM** は名前から公開GGUFリポジトリを検索し、サイズのある単一GGUFファイルをダウンロードします。ファイルのリビジョンを固定して取得し、複数ファイルを保持できます。保存後は「このモデルをロード」で切り替えます。llama.cppが対応するモデルとチャットテンプレートを選びます。
- **ASR** はWhisperKit形式の公開リポジトリを指定して、モデルフォルダを検索・取得・ロードします。初期候補は `argmaxinc/whisperkit-coreml` の多言語tinyまたはbaseです。iPhone標準のオンデバイス音声認識も選べます。
- **TTS** はiPhone標準音声のほか、Hugging Faceから取得する日本語・英語Kokoro Core MLを選べます。初回は辞書と音声アセットの取得も行います。

「設定」の会話言語は日本語・英語を切り替えられます。ASR・TTSは言語に合うモデルを選択します。Hugging Face上の任意のアーキテクチャをロードする機能はありません。

## ハンズフリーと割り込み実験

Dockerの音声コマンドを `bash run_probe.sh --hands-free --input-device … --output-device …` にすると、発話開始と発話終了をPCで検出し、録音・生成・再生を繰り返します。マイクと再生を同時に使える構成では `--interrupt` で、iPhoneの生成中やPCの再生中の発話を検出して割り込めます。録音レベルに応じて `--threshold` を変更できます。

割り込み時はPC側の再生または応答待ちを止めます。iPhoneはPCの切断を検知した時点で会話タスクをキャンセルします。発話確定後に音声を送る方式です。スピーカーの返り音がマイクに入る環境では、ヘッドセットまたはエコーキャンセル済みの入力経路が必要です。専用AECと音声の逐次ストリーミングは今後の課題です。

## ROS 2へ会話テキストを流す

既存のROS 2 Humbleネットワークを使う場合は `docker build -t talk-with-ai-ros pc/ros` で中継を用意します。ハンズフリーのコマンドに `--events` を加え、その標準出力を `docker run --rm -i --network host -e ROS_DOMAIN_ID talk-with-ai-ros` にパイプします。 `ROS_DOMAIN_ID` は既存のROSネットワークに合わせます。`talk_with_ai/transcript` と `talk_with_ai/reply` が `std_msgs/msg/String` で配信されます。音声コンテナは `--network none` のまま利用できます。

## iPhone単体で試す

USB待ち受けを停止し、「会話」→「マイクで話す」を押してマイクを許可します。「録音を終えて送る」または5秒の自動終了後、端末で認識・生成・合成して音声を再生します。

## USBで音声を逐次送受信する

PCのハンズフリーコマンドに `--stream` を追加します。PCは発話を検出した時点からPCMを送り、発話の終わりを通知します。iPhoneは発話を確定してからASRを実行し、LLMで生成した返答を文節単位で合成・転送します。PCは受信した文節から再生します。次の発話が始まると旧応答を停止します。再生中もマイクを読んでいるため、ヘッドセットまたはエコーキャンセル済み入力を使用します。既存の `--conversation` と `--hands-free` も使用できます。

ストリーミング接続は先頭に `0x20000000` を送り、続く各PCMフレームに4バイトのbig-endian長を付け、長さ0で発話終了を示します。応答は4バイトの長さ、種別1バイト、内容の順です。種別0がWAV、1が完了と会話テキストのJSON、2がUTF-8エラーです。

## iPhone上で声を複製する

「モデル」→「ASR・TTSモデル」→「声を複製する」で、利用許諾のある参照音声またはFluidAudio PocketTTS対応の `_audio_prompt.bin` をファイルから取り込みます。参照音声はiPhone上で特徴量に変換し、特徴量を端末に保存します。初回にHugging FaceからPocketTTSモデルを準備します。合成言語は英語です。「設定」の会話言語を英語にしてから試します。PCで試作したQwen3-TTSと日本語の複製音声はこの取り込み形式に対応していません。

[実機チェック表](Docs/DeviceTest-6.1.md)
[開発・検証状況](Docs/Status.md)
