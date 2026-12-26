"""Can the planner's model keep track of the home from pictures? Three ways, on the walks of sequences.py:

- single: every picture alone, "what do you see?"
- state:  the picture and the notes so far, written anew. The model answers only what changed; the program keeps the notes.
          Old pictures are dropped, so the prompt stays short however long the robot walks.
- stream: one growing conversation with all pictures (cached), again only changes are answered.

    python3 scene/look.py PORT OUT_DIR WAY [NAME]     # PORT "phone": the way `check` on the iPhone
"""
import base64, json, os, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
THINGS = ["コップ", "新聞", "薬", "リモコン", "赤いタオル", "青いタオル", "りんご", "段ボール箱", "水のペットボトル"]
ROOMS = ["リビング", "キッチン", "玄関", "寝室"]
SYSTEM = ("あなたは家庭用ロボットの目です。ロボットのカメラ画像を見て、画像の中に見える物を答えます。"
          f"見つけたい物: {'、'.join(THINGS)}。家具や、この中にない物は書きません。はっきり見える物だけを書きます。")
CHANGE = SYSTEM + ("\nロボットはこの部屋について前に見たことを覚えています。画像と見比べ、変わったことだけを書きます。"
                   "「増えた」は前の記録になく今見える物、「消えた」は前の記録にあり、置いてあった場所が画像に写っているのに今は無い物です。画面の外にあるだけの物は消えたことにしません。")
word = "(" + " | ".join(f'"{t}"' for t in THINGS) + ")"
some = f'("なし" | {word} ("、" {word}){{0,8}})'
G1, G2 = f'root ::= "見える物: " {some}', f'root ::= "増えた: " {some} "\\n消えた: " {some}'
PLACES = ("あなたは家庭用ロボットの目です。カメラ画像の、台や机や棚や床の上に置いてある小物を、左から順に全部書きます。"
          f"書ける名前: {'、'.join(THINGS)}。家具、植木、長靴、時計、テレビは書きません。1行に1つ、「見た目 → 名前」の形で書き、最後に「おわり」と書きます。何も置いていなければ「おわり」だけを書きます。")
G3 = f'root ::= ([^\\n→]{{2,18}} " → " {word} "\\n"){{0,8}} "おわり"'
def ask(port, messages, grammar, slot=-1):
    body = dict(messages=messages, temperature=0, max_tokens=160, grammar=grammar, cache_prompt=True, id_slot=slot, chat_template_kwargs=dict(enable_thinking=False))
    r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
    t = time.time(); d = json.load(urllib.request.urlopen(r, timeout=200))
    return d["choices"][0]["message"]["content"], time.time() - t, d["usage"], d.get("timings", {})
def on_phone(picture, question=None, grammar=None, things=()):
    """The same on the iPhone (USB, `iproxy 18800:8765`)."""
    body = dict(image=picture.split(",", 1)[1], **(dict(things=list(things)) if things else dict(question=question, grammar=grammar, max_tokens=160))); t = time.time()
    d = json.load(urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:18800/api/llm/look", json.dumps(body).encode()), timeout=200))
    return d["text"], time.time() - t, dict(prompt_tokens=d["prompt_tokens"]), dict(d, prompt_ms=d["see_ms"])
def picture(path): return dict(type="image_url", image_url=dict(url="data:image/jpeg;base64," + base64.b64encode(open(path, "rb").read()).decode()))
def checklist(port, path, things, slot=-1):
    """All things in one answer, each with yes or no. Naming what one sees is hard for the model, saying whether a thing is there is not."""
    ask_for = "この写真に次の物は写っていますか。1つずつ、写っていれば「ある」、写っていなければ「ない」と答えてください。\n" + "\n".join(things)
    rule = "root ::= " + ' "\\n" '.join(f'"{t}: " ("ある" | "ない")' for t in things)
    if port == "phone": text, sec, use, tm = on_phone(picture(path)["image_url"]["url"], things=things)
    else: text, sec, use, tm = ask(port, [dict(role="user", content=[picture(path), dict(type="text", text=ask_for)])], rule, slot)
    return "ある: " + ("、".join(x.split(":")[0] for x in text.split("\n") if x.endswith("ある")) or "なし"), sec, use, tm
def items(text, key):
    line = next((x for x in text.split("\n") if x.startswith(key)), key + "なし")[len(key):].strip()
    return [] if line == "なし" else list(dict.fromkeys(line.split("、")))
def walk(port, folder, frames, way, slot):
    notes, out, chat = {}, [], [dict(role="system", content=CHANGE)]
    for f in frames:
        place = f"場所: {f['room']}" + ("（部屋の入口から見た全体）" if f["view"] == "door" else "（冷蔵庫を開けて中を見ている）" if f["fridge_open"] else "（物が置いてある所の近く）")
        img = picture(f"{folder}/{f['out']}"); old = notes.get(f["room"], [])
        if way == "check":
            text, sec, use, tm = checklist(port, f"{folder}/{f['out']}", THINGS); now = items(text, "ある:")
        elif way == "notes":
            # The model only says what lies where. What that means for the notes is the program's job.
            text, sec, use, tm = ask(port, [dict(role="system", content=PLACES), dict(role="user", content=[img, dict(type="text", text=place)])], G3)
            seen = [x for x in THINGS if x in text]
            now = seen if f["view"] == "near" and not f["fridge_open"] else list(dict.fromkeys(old + seen)) if f["fridge_open"] else seen
        elif way == "single":
            text, sec, use, tm = ask(port, [dict(role="system", content=SYSTEM), dict(role="user", content=[img, dict(type="text", text=place)])], G1); now = items(text, "見える物:")
        else:
            say = [img, dict(type="text", text=place + f"\n{f['room']}の前の記録: " + ("、".join(old) or ("まだ見ていない" if f["room"] not in notes else "何もない")))]
            msgs = chat + [dict(role="user", content=say)]
            text, sec, use, tm = ask(port, msgs, G2, slot if way == "stream" else -1)
            if way == "stream": chat = msgs + [dict(role="assistant", content=text)]
            now = [x for x in old if x not in items(text, "消えた:")] + [x for x in items(text, "増えた:") if x not in old]
        for r in notes:  # a thing is in one place only
            if r != f["room"]: notes[r] = [x for x in notes[r] if x not in now]
        notes[f["room"]] = now
        # The big box stands on the floor: only the view from the door shows it, and not in the living room.
        truth = [x for x in f["things"] if x != "段ボール箱" or f["view"] == "door" and f["room"] != "リビング"] + f["inside"]
        out.append(dict(frame=f["out"], room=f["room"], view=f["view"], fridge=f["fridge_open"], note=f["note"], truth=truth, got=now, text=text, seconds=sec, tokens=use["prompt_tokens"], prompt_ms=tm.get("prompt_ms"), generate_ms=tm.get("generate_ms", tm.get("predicted_ms")), available_mb=tm.get("available_mb")))
    return out
def main(port, folder, way, name="E4B"):
    S = json.load(open(f"{folder}/truth.json"))
    with ThreadPoolExecutor(1 if port == "phone" else 2) as pool: rows = [x for got in pool.map(lambda i: walk(port, folder, S[i], way, i % 2), range(len(S))) for x in got]
    json.dump(rows, open(f"{folder}/{name}-{way}.json", "w"), ensure_ascii=False)
    def score(R):
        hit = sum(len(set(r["truth"]) & set(r["got"])) for r in R); return f"見つけた{hit}/{sum(len(r['truth']) for r in R)} 間違い{sum(len(set(r['got']) - set(r['truth'])) for r in R)} 完全一致{sum(set(r['truth']) == set(r['got']) for r in R)}/{len(R)}"
    print(f"== {name} {way}: 入口 {score([r for r in rows if r['view'] == 'door'])} | 近く {score([r for r in rows if r['view'] == 'near' and not r['fridge'] and not r['note']])} | 冷蔵庫 {score([r for r in rows if r['fridge']])} | 戻って再確認 {score([r for r in rows if r['note'] == '戻ってきた'])}")
    print(f"   1枚 {sum(r['seconds'] for r in rows) / len(rows):.2f}秒 入力 平均{sum(r['tokens'] for r in rows) / len(rows):.0f} 最大{max(r['tokens'] for r in rows)}トークン")
    from collections import Counter
    print("   見落とし", dict(Counter(x for r in rows for x in set(r["truth"]) - set(r["got"]))), "見間違い", dict(Counter(x for r in rows for x in set(r["got"]) - set(r["truth"]))))
if __name__ == "__main__": main(sys.argv[1], sys.argv[2], sys.argv[3], *sys.argv[4:])
