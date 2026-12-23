import argparse
import os
import sys
import time
import types
import torch
import torch.nn as nn
import coremltools as ct
from huggingface_hub import hf_hub_download

# Register lightweight namespace package for `maai` to bypass `maai/__init__.py` (which imports pyaudio/pygame/soundfile)
_maai_pkg = types.ModuleType("maai")
_maai_pkg.__path__ = ["/maai/src/maai"]
sys.modules["maai"] = _maai_pkg
_models_pkg = types.ModuleType("maai.models")
_models_pkg.__path__ = ["/maai/src/maai/models"]
sys.modules["maai.models"] = _models_pkg

from maai.models.config import VapConfig
from maai.models.vap import VapGPT
from maai.encoder_components import get_cnn_layer


class StatelessVAPWrapper(nn.Module):
    """Fixed-window (e.g., 5s = 80,000 samples @ 16kHz) stateless wrapper for Core ML conversion.

    Inputs:
      audio1: [1, 1, N] Float32 (user mic 16kHz)
      audio2: [1, 1, N] Float32 (AI playback 16kHz)

    Outputs (for the latest frame):
      p_now:    [1, 2] Float32 (next-speaker probability in 0..0.6s: [user, ai])
      p_future: [1, 2] Float32 (next-speaker probability in 0.6..2.0s: [user, ai])
      vad:      [1, 2] Float32 (current voice activity probability: [user, ai])
    """

    def __init__(self, vap_model: VapGPT):
        super().__init__()
        self.vap = vap_model

    def forward(self, audio1: torch.Tensor, audio2: torch.Tensor):
        x1, x2 = self.vap.encode_audio(audio1, audio2)
        out = self.vap.forward_batch(x1, x2)
        # Return only the latest frame [-1] so output is compact [1, 2]
        return out["p_now"][:, -1, :], out["p_future"][:, -1, :], out["vad"][:, -1, :]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", default="maai-kyoto/vap_jp_kyoto")
    parser.add_argument("--filename", default="vap_state_dict_jp_kyoto_10hz_20000msec.pt")
    parser.add_argument("--window-sec", type=float, default=5.0)
    parser.add_argument("--out", default="/out/MaAI_VAP_JP_10Hz_5s.mlpackage")
    args = parser.parse_args()

    print(f"[1/4] Downloading {args.repo}/{args.filename} ...")
    ckpt_path = hf_hub_download(repo_id=args.repo, filename=args.filename)
    print(f"      Checkpoint: {ckpt_path} ({os.path.getsize(ckpt_path)/1024/1024:.2f} MB)")

    print("[2/4] Loading VapGPT + CPC encoder ...")
    conf = VapConfig(sample_rate=16000, frame_hz=10.0, encoder_type="cpc", load_pretrained=1)
    vap = VapGPT(conf)
    vap.load_encoder(cpc_model="/out/cpc/60k_epoch4-d0f474de.pt")

    sd = torch.load(ckpt_path, map_location="cpu", weights_only=False)
    if isinstance(sd, dict) and "state_dict" in sd:
        merged = {}
        merged.update(sd.get("encoder_state_dict") or {})
        merged.update(sd["state_dict"])
        sd = merged
    # Replace 50Hz default downsample (kernel=5, stride=2) with 10Hz downsample (kernel=10, stride=10)
    # to match `vap_state_dict_jp_kyoto_10hz_20000msec.pt` (CPC outputs 100Hz -> 10Hz).
    for enc in (vap.encoder1, vap.encoder2):
        enc.downsample = get_cnn_layer(
            dim=enc.output_dim,
            kernel=[10],
            stride=[10],
            dilation=[1],
            activation="GELU",
        )
        enc.downsample_ratio = 1600

    # Map shared `encoder.*` checkpoint keys onto both `encoder1.*` and `encoder2.*`
    remapped = {}
    for k, v in sd.items():
        if k.startswith("encoder."):
            suffix = k[len("encoder."):]
            remapped["encoder1." + suffix] = v
            remapped["encoder2." + suffix] = v
        else:
            remapped[k] = v
    missing, unexpected = vap.load_state_dict(remapped, strict=False)
    print(f"      Loaded state_dict (missing={len(missing)}, unexpected={len(unexpected)})")
    if missing:
        print("      Missing sample:", missing[:5])
    if unexpected:
        print("      Unexpected sample:", unexpected[:5])
    vap.eval()
    # Disable stateful GRU hidden caching so fixed-window Core ML inference is 100% deterministic
    for enc in (vap.encoder1, vap.encoder2):
        if hasattr(enc, "encoder") and hasattr(enc.encoder, "gAR"):
            enc.encoder.gAR.keepHidden = False
            enc.encoder.gAR.hidden = None

    wrapper = StatelessVAPWrapper(vap).eval()
    n_samples = int(16000 * args.window_sec)
    dummy1 = torch.zeros(1, 1, n_samples, dtype=torch.float32)
    dummy2 = torch.zeros(1, 1, n_samples, dtype=torch.float32)

    print(f"[3/4] Tracing PyTorch model (window={args.window_sec}s, samples={n_samples}) ...")
    t0 = time.time()
    with torch.no_grad():
        y_now, y_fut, y_vad = wrapper(dummy1, dummy2)
        print(f"      PyTorch dry-run: p_now={y_now.tolist()}, p_future={y_fut.tolist()}, vad={y_vad.tolist()} ({(time.time()-t0)*1000:.1f} ms on CPU)")
        traced = torch.jit.trace(wrapper, (dummy1, dummy2), check_trace=False)

    print("[4/4] Converting to Core ML (mlprogram, FP16) ...")
    t1 = time.time()
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS18,
        inputs=[
            ct.TensorType(name="audio1", shape=(1, 1, n_samples)),
            ct.TensorType(name="audio2", shape=(1, 1, n_samples)),
        ],
        outputs=[
            ct.TensorType(name="p_now"),
            ct.TensorType(name="p_future"),
            ct.TensorType(name="vad"),
        ],
    )
    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    mlmodel.save(args.out)
    print(f"SUCCESS! Saved Core ML model to {args.out} in {time.time()-t1:.1f}s")


if __name__ == "__main__":
    main()
