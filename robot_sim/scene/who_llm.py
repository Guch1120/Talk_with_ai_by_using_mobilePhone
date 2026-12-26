"""The same question to the planner's own vision model: one cut-out per member and one of the person to name.

    python3 scene/who_llm.py PORT OUT_DIR [FAMILIES, e.g. 3,4,5]
"""
import base64, glob, json, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
import cv2
from who import visible
def cut(folder, t, p):
    img = cv2.imread(f"{folder}/{t['file']}"); x0, y0, x1, y1, _ = p["box"]; m = (x1 - x0) // 10; c = img[max(0, y0 - m):y1, max(0, x0 - m):x1 + m]; k = 420 / max(c.shape[:2]); c = cv2.resize(c, None, fx=k, fy=k, interpolation=cv2.INTER_AREA)
    return dict(type="image_url", image_url=dict(url="data:image/jpeg;base64," + base64.b64encode(cv2.imencode(".jpg", c)[1]).decode()))
def main(port, folder, families="3,4,5"):
    T = [t for f in sorted(glob.glob(f"{folder}/truth*.json")) for t in json.load(open(f)) if t["family"] in {int(x) for x in families.split(",")}]
    known = {t["people"][0]["who"]: cut(folder, t, t["people"][0]) for t in T if t["file"].endswith("enrol3.jpg")}
    jobs = [(t, p) for t in T if t["kind"] == "scene" for p in t["people"] if visible(p)]
    def ask(job):
        t, p = job; names = [n for n in known if n[0] == str(t["family"])]; content = []
        for i, n in enumerate(names): content += [dict(type="text", text=f"{i + 1}番の人:"), known[n]]
        content += [dict(type="text", text="いま見えている人:"), cut(folder, t, p), dict(type="text", text="いま見えている人は、1番から4番のどの人ですか。服は着替えているかもしれません。だれでもなければ0と答えてください。数字だけで答えてください。")]
        body = dict(messages=[dict(role="user", content=content)], temperature=0, max_tokens=1, logprobs=True, top_logprobs=20, grammar='root ::= [0-4]', chat_template_kwargs=dict(enable_thinking=False))
        t0 = time.time(); d = json.load(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"}), timeout=200))["choices"][0]
        n = int(d["message"]["content"]); return dict(file=t["file"], who=p["who"], right=p["who"] if p["who"] in names else None, best=names[n - 1] if n else None, changed=p["wear"] == 1, yaw=p["yaw"], seconds=time.time() - t0)
    with ThreadPoolExecutor(2) as pool: R = list(pool.map(ask, jobs))
    json.dump(R, open(f"{folder}/who_llm.json", "w"), ensure_ascii=False)
    for name, keep in (("全員", lambda r: 1), ("着替えた", lambda r: r["changed"]), ("服が同じ", lambda r: not r["changed"]), ("似た2人", lambda r: r["right"] and r["who"][-1] in "ab"), ("知らない人", lambda r: not r["right"])): Q = [r for r in R if keep(r)]; print(f"E4B {name}: {sum(r['best'] == r['right'] for r in Q)}/{len(Q)}")
    print(f"1人 {sum(r['seconds'] for r in R) / len(R):.2f}秒")
if __name__ == "__main__": main(*sys.argv[1:])
