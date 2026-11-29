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

上のDockerコマンドの末尾に `--conversation` を追加します。PCで録音した音声はiPhoneに送られ、iPhone内でApple Speechによる文字起こし、llama.cppによる応答生成、iOS日本語音声によるWAV合成の順に処理されます。PC側で返ってきたWAVを再生します。現在は1回の録音につき1応答です。文字起こしと応答はiPhone画面で確認でき、キャラクター設定は毎回読み直します。長期メモリは保存されます。短期会話履歴は今後の実装です。

通信では、会話要求に限り先頭4バイトの最上位ビットを立てます。残り31ビットはPCM長です。応答は4バイトの長さに続き、ステータス1バイトとWAV（成功時）またはUTF-8（失敗時）を返します。疎通用のPCMエコー形式も引き続き利用できます。

2026-11-29に、ビルド4.1をインストールしたiPhone 16で、DockerからのPCMエコーおよび、日本語テスト音声を送って応答WAVを受け取るまでを確認しました。会話1リクエストの往復は約9.8秒でした。スピーカー再生、応答音声の聞き取りやすさ、iPhone 11での実行はこの計測の対象外です。
