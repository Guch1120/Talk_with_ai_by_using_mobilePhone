# ボイスクローニング

GPU PCで本人または利用許諾のある話者の音声を収録し、書き起こしを付けて試聴する。必要ならGPU PCで追加学習し、推論に必要なファイルだけをUSBでiPhoneへ転送する。運用時の合成はiPhoneで完結させる。収録用・学習用Dockerはロボット運用用の音声ブリッジと分ける。

## PCで日本語の声を試聴する

Qwen3-TTS 0.6B Baseは参照音声と一致する書き起こしから、追加学習なしに日本語の新しい発話を合成できる。GPU PCで声の類似度、読み、抑揚を比較する基準として使う。

```bash
mkdir -p voice-data
docker build -t talk-with-ai-pc pc
docker run --rm --network none --device /dev/snd \
  --user "$(id -u):$(id -g)" --group-add "$(stat -c %g /dev/snd/pcmC1D0c)" \
  --mount "type=bind,src=$PWD/voice-data,dst=/work" \
  talk-with-ai-pc arecord -D plughw:CARD=Mic -d 8 -r 24000 -c 1 -f S16_LE /work/reference.wav
```

録音に使うカード名と `/dev/snd/pcmC1D0c` は対象のUSBマイクに合わせる。録音した音声の正確な書き起こしを `voice-data/reference.txt`、合成したい別の文を `voice-data/synthesis.txt` にUTF-8で保存する。

```bash
docker build -t talk-with-ai-voice pc/voice
docker volume create talk-with-ai-voice-cache
docker run --rm --gpus all \
  --mount "type=bind,src=$PWD/voice-data,dst=/work" \
  --mount type=volume,src=talk-with-ai-voice-cache,dst=/root/.cache/huggingface \
  talk-with-ai-voice \
  --reference reference.wav --transcript reference.txt \
  --text synthesis.txt --output preview.wav
```

初回はHugging Faceからモデルを取得する。生成した `preview.wav` をPCで試聴する。このコマンドの出力は試聴用WAV。話者モデルの書き出しはiPhone側のランタイムが決まった段階で追加する。

## 学習とUSBインポート

日本語ではStyle-Bert-VITS2 JP-Extraを学習・ONNX書き出し候補とする。ONNX本体とともに、iOSで同じ日本語読み・音素化とBERT前処理ができるかを先に検証する。端末側はまず llama.cpp の Qwen3-TTS GGUF を比較する。上流では日本語、参照音声と書き起こしによるクローン、音声トークナイザーの統合をサポートしている。iOS向けライブラリに必要な機能が含まれるか、同一音声を再現できるか、iPhone 11でメモリと速度が会話用途に収まるかを確認する。

iPhoneのインポート形式にはエンジンと互換バージョン、ベースモデルの識別子とリビジョン、話者データ、依存アセット、ファイルのハッシュを格納する。参照音声を使うエンジンでは声の特徴量など合成に必要なデータだけを書き出す。追加学習するエンジンでは推論用モデルに変換して書き出す。PC→iPhoneのUSB転送は既存のポート転送を使い、iPhoneで検証・試聴・切り替えできるようにする。録音・書き起こし・チェックポイントはPCの作業ディレクトリに置く。

iPhone 11ではASRとLLMをロードした状態で、初回合成時間、最初の音声が出るまでの時間、実時間係数、ピークメモリ、連続会話時の熱状態を測る。短い日本語と、数字・英語が混じる日本語で確認する。

[Qwen3-TTS公式実装](https://github.com/QwenLM/Qwen3-TTS) · [Style-Bert-VITS2公式実装](https://github.com/litagin02/Style-Bert-VITS2) · [llama.cpp TTSの公式ドキュメント](https://github.com/ggml-org/llama.cpp/blob/master/docs/multimodal/tts.md#qwen3-tts)

## PCでの検証結果

2026-11-29にRTX 2070（VRAM 8 GiB）で、Qwen3-TTS公式の英語参照音声と書き起こしから、日本語の短文を合成した。初回取得済みのモデルをキャッシュから読み、ネットワークを無効にしたコンテナで、24 kHzの非無音PCM WAVが生成された。音声2.88秒、GPUモデルロード後の合成5.13秒、PyTorchのGPU割り当てピーク4.56 GiB。RTX 2070のFP16ではサンプリングが失敗したため、ネイティブBF16非対応GPUはFP32を使う。声の類似度と日本語の聞き取りやすさは未評価。
