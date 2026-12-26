"""QLoRA training of the planner (Gemma 4 E4B QAT) on the examples of make_home.py and make_arena.py.

Only the answer carries loss. Runs in the image of Local_LLM_by_using_MobilePhone/experiments/finetune (vlm-finetune:dev).

    python3 train.py --out DIR --examples a.json b.json [--limit N] [--lr 1e-4] [--batch 8]
"""
import argparse, json, random, time, torch
from transformers import AutoModelForImageTextToText, AutoTokenizer, BitsAndBytesConfig
from peft import LoraConfig, PeftModel, get_peft_model
ap = argparse.ArgumentParser()
ap.add_argument("--model", default="/models/hf/gemma-4-E4B-it-qat"); ap.add_argument("--examples", nargs="+", required=True); ap.add_argument("--out", required=True)
ap.add_argument("--limit", type=int, default=10**9); ap.add_argument("--lr", type=float, default=1e-4); ap.add_argument("--rank", type=int, default=16)
ap.add_argument("--tokens", type=int, default=6500, help="padded tokens per micro batch"); ap.add_argument("--resume", help="adapter to go on from"); ap.add_argument("--accum", type=int, default=2); ap.add_argument("--minutes", type=float, default=60)
a = ap.parse_args(); random.seed(0); torch.manual_seed(0)
tok = AutoTokenizer.from_pretrained(a.model)
rows = [r for p in a.examples for r in json.load(open(p))]; random.shuffle(rows); rows = rows[:a.limit]
def encode(r):
    head = tok.apply_chat_template([dict(role="system", content=r["system"]), dict(role="user", content=r["prompt"])], tokenize=False, add_generation_prompt=True, enable_thinking=False)
    x = tok(head, add_special_tokens=False)["input_ids"]; y = tok(r["answer"] + "<turn|>", add_special_tokens=False)["input_ids"]
    return x + y, len(x)
data = sorted((encode(r) for r in rows), key=lambda d: len(d[0]))
print("例", len(data), "長さ 中央", len(data[len(data) // 2][0]), "最大", len(data[-1][0])); print(repr(tok.decode(data[0][0][data[0][1] - 12:])))
batches, now = [], []
for d in data:  # similar lengths together, so that little is padded
    if now and len(d[0]) * (len(now) + 1) > a.tokens: batches.append(now); now = []
    now.append(d)
batches.append(now); random.shuffle(batches)
quant = BitsAndBytesConfig(load_in_4bit=True, bnb_4bit_quant_type="nf4", bnb_4bit_compute_dtype=torch.bfloat16, bnb_4bit_use_double_quant=True)
model = AutoModelForImageTextToText.from_pretrained(a.model, dtype=torch.bfloat16, device_map="cuda", quantization_config=quant)
model.gradient_checkpointing_enable(); model.enable_input_require_grads()
model = PeftModel.from_pretrained(model, a.resume, is_trainable=True) if a.resume else get_peft_model(model, LoraConfig(r=a.rank, lora_alpha=2 * a.rank, lora_dropout=.05, task_type="CAUSAL_LM", target_modules=r".*language_model.*\.(q_proj|k_proj|v_proj|o_proj|gate_proj|up_proj|down_proj)"))
model.print_trainable_parameters(); print("GPU", round(torch.cuda.memory_allocated() / 1e9, 1), "GB", len(batches), "micro batches", flush=True)
P = [p for p in model.parameters() if p.requires_grad]; opt = torch.optim.AdamW(P, lr=a.lr, weight_decay=0.); steps = len(batches) // a.accum
start, losses, done = time.time(), [], 0
model.train()
for s in range(steps):
    left = min(1 - s / steps, 1 - (time.time() - start) / 60 / a.minutes)
    if left <= 0: break
    for g in opt.param_groups: g["lr"] = a.lr * min(1, (s + 1) / 10) * left
    for b in batches[s * a.accum:(s + 1) * a.accum]:
        n = max(len(x) for x, _ in b); pad = tok.pad_token_id or 0
        ids = torch.tensor([x + [pad] * (n - len(x)) for x, _ in b]).cuda(); mask = torch.tensor([[1] * len(x) + [0] * (n - len(x)) for x, _ in b]).cuda()
        want = torch.tensor([[-100] * k + x[k:] + [-100] * (n - len(x)) for x, k in b]).cuda()
        first = min(k for _, k in b) - 1  # logits only where an answer is: 262k words for every place would not fit
        out = model(input_ids=ids, attention_mask=mask, logits_to_keep=n - first).logits
        loss = torch.nn.functional.cross_entropy(out[:, :-1].flatten(0, 1).float(), want[:, first + 1:].flatten(), ignore_index=-100) / a.accum
        loss.backward(); losses.append(loss.item() * a.accum); done += len(b)
    torch.nn.utils.clip_grad_norm_(P, 1.0); opt.step(); opt.zero_grad(set_to_none=True)
    if s % 20 == 0 or s == steps - 1: r = losses[-40:]; print(f"{s + 1}/{steps} loss {sum(r) / len(r):.4f} {done}例 {time.time() - start:.0f}秒 最大{torch.cuda.max_memory_allocated() / 1e9:.1f}GB", flush=True)
model.save_pretrained(a.out); print("saved", a.out, f"{done}例 {(time.time() - start) / 60:.1f}分")
