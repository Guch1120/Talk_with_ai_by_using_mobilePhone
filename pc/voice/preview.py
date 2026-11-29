"""Generate a Japanese or multilingual voice-cloning preview on the GPU PC."""

import argparse
from pathlib import Path
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", required=True, type=Path)
    parser.add_argument("--transcript", required=True, type=Path)
    parser.add_argument("--text", required=True, type=Path)
    parser.add_argument("--language", default="Japanese")
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    if not args.reference.is_file():
        parser.error("Reference audio is missing")
    if args.output.exists():
        parser.error("Output already exists")
    transcript = args.transcript.read_text(encoding="utf-8").strip()
    text = args.text.read_text(encoding="utf-8").strip()
    if not transcript or not text:
        parser.error("Transcript and synthesis text must be non-empty")

    import soundfile
    import torch
    from huggingface_hub import snapshot_download
    from qwen_tts import Qwen3TTSModel

    if not torch.cuda.is_available():
        parser.error("CUDA is unavailable. Run Docker with --gpus all.")
    dtype = torch.bfloat16 if torch.cuda.is_bf16_supported(including_emulation=False) else torch.float32
    model_path = snapshot_download(
        "Qwen/Qwen3-TTS-12Hz-0.6B-Base", allow_patterns=["*.json", "*.safetensors", "*.txt"]
    )
    model = Qwen3TTSModel.from_pretrained(
        model_path,
        device_map="cuda:0",
        dtype=dtype,
        attn_implementation="sdpa",
    )
    torch.cuda.reset_peak_memory_stats()
    started = time.monotonic()
    samples, rate = model.generate_voice_clone(
        ref_audio=str(args.reference),
        ref_text=transcript,
        text=text,
        language=args.language,
    )
    soundfile.write(args.output, samples[0], rate, subtype="PCM_16")
    seconds = len(samples[0]) / rate
    elapsed = time.monotonic() - started
    peak = torch.cuda.max_memory_allocated() / 1024**3
    print(f"Generated {seconds:.2f}s in {elapsed:.2f}s, peak allocated CUDA memory {peak:.2f} GiB")


if __name__ == "__main__":
    main()
