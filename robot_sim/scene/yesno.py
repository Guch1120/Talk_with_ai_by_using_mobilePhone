"""One question per thing ("is there a … in the picture?"), answered by the probability of yes. The picture is read once and cached.

    python3 scene/yesno.py PORT OUT_DIR [NAME]
"""
import json, math, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, __file__.rsplit("/", 1)[0])
from pictures import THINGS, picture, visible
def ask(port, img, thing, slot):
    body = dict(messages=[dict(role="user", content=[img, dict(type="text", text=f"この写真に「{thing}」は写っていますか。はい か いいえ だけで答えてください。")])], temperature=0, max_tokens=1, logprobs=True, top_logprobs=20, cache_prompt=True, id_slot=slot, chat_template_kwargs=dict(enable_thinking=False))
    r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
    top = json.load(urllib.request.urlopen(r, timeout=200))["choices"][0]["logprobs"]["content"][0]["top_logprobs"]
    p = {"y": -20., "n": -20.}
    for t in top:
        w = t["token"].strip()
        if w.startswith("はい") or w == "は": p["y"] = max(p["y"], t["logprob"])
        elif w.startswith("い"): p["n"] = max(p["n"], t["logprob"])
    return p["y"] - p["n"]
def main(port, folder, name="E4B"):
    F = [f for s in json.load(open(f"{folder}/truth.json")) for f in s]
    def one(j):
        i, f = j; img = picture(f"{folder}/{f['out']}"); t = time.time(); return [ask(port, img, x, i % 2) for x in THINGS], time.time() - t
    with ThreadPoolExecutor(2) as pool: got = list(pool.map(one, enumerate(F)))
    json.dump([dict(frame=f["out"], view=f["view"], fridge=f["fridge_open"], truth=visible(f), scores=dict(zip(THINGS, s))) for f, (s, _) in zip(F, got)], open(f"{folder}/{name}-yesno.json", "w"), ensure_ascii=False)
    print(f"== {name} 1枚9問 {sum(s for _, s in got) / len(got):.2f}秒")
    for view in ("near", "door"):
        P = [(s, x in visible(f), x) for f, (S, _) in zip(F, got) if f["view"] == view and not f["fridge_open"] for x, s in zip(THINGS, S)]
        yes, no = [s for s, t, _ in P if t], [s for s, t, _ in P if not t]
        auc = sum((a > b) + .5 * (a == b) for a in yes for b in no) / len(yes) / len(no)
        cut = max(sorted({s for s, _, _ in P}), key=lambda c: sum((s >= c) == t for s, t, _ in P))
        print(f"   {view}: 区別のよさ(AUC) {auc:.3f}  境目0: 見つけた{sum(s > 0 for s in yes)}/{len(yes)} 間違い{sum(s > 0 for s in no)}/{len(no)}  最良の境目{cut:.1f}: {sum(s >= cut for s in yes)}/{len(yes)} 間違い{sum(s >= cut for s in no)}")
        print("     ", {x: f"{sum(s > 0 for s, t, y in P if t and y == x)}/{sum(t for _, t, y in P if y == x)}+{sum(s > 0 for s, t, y in P if not t and y == x)}" for x in THINGS})
main(*sys.argv[1:])
