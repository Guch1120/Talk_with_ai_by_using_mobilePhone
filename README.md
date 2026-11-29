# Talk_with_ai_by_using_mobilePhone

ロボット用のオンデバイス会話アプリ。PCがUSBマイクとスピーカーを扱い、iPhoneがASR・LLM・TTSを担当する構成で開発しています。

現在はUSB音声疎通の試作段階です。iPhoneアプリは受信したPCMをそのまま返すため、モデルの準備なしで通信とPC側の音声デバイスを確認できます。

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
