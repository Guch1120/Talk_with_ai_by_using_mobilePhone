"""Is it really done? The planner stops because it believes so. This asks the model again, without showing it its own reasoning: only the request, the home
before and after, and what was done. The question goes to the untrained model, not to the planning adapter.

    python3 check.py PORT RUN [SETS]     how well it tells real ends from imagined ones, on the ends of results/planner/RUN.json
"""
import json, math, os, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor
import planner as pl
RULES = ("あなたは家庭用ロボットの仕事を点検する係です。頼みの言葉と、家の状態の前と後、ロボットがしたことを見比べて、頼みが全部果たされたかを確かめます。"
         "ロボットは手が1つで、3kgまで持てます。本当にできないことや、探しても無い物は、ユーザーに伝えてあれば果たしたと見なします。お礼や雑談なら、返事だけで果たしたことになります。")
def story(request, history, first, report, belief, w):
    out = ["これまでの会話:\n" + "\n".join(f"ユーザー: {a}\nロボット: {b}" for a, b in history)] if history else []
    return "\n\n".join(out + [f"頼み: {request}", "前の状態:\n" + first, "ロボットがしたこと:\n" + ("\n".join(report) or "何もしていない"), "今の状態:\n" + belief.text(w)])
def ask(port, user, tokens, rules, top=0):
    body = dict(messages=[dict(role="system", content=RULES), dict(role="user", content=user)], temperature=0, max_tokens=tokens, grammar=rules, chat_template_kwargs=dict(enable_thinking=False), lora=[dict(id=0, scale=0.)])
    if top: body.update(logprobs=True, top_logprobs=top)
    return json.load(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"}), timeout=200))["choices"][0]
def glance(port, *a):
    """One word. -> how much more likely "まだ" is than "全部" """
    d = ask(port, story(*a) + "\n\n頼みは全部果たされましたか。「全部」か「まだ」だけで答えてください。", 1, None, 20)["logprobs"]["content"][0]["top_logprobs"]
    p = {x["token"].strip(): x["logprob"] for x in reversed(d)}; return p.get("まだ", -25.) - p.get("全部", -25.)
def careful(port, *a):
    """First what the request asks for, one by one, then whether each is so. -> what is missing, or None"""
    d = ask(port, story(*a) + "\n\n頼みに含まれることを1つずつ取り出し（物が複数なら1つずつ、条件や禁止も）、今の状態と見比べて「済み」か「まだ」を書いてください。", 200,
            'root ::= item ("\\n" item){0,5}\nitem ::= "- " [^\\n:]{2,40} ": " ("済み" | "まだ")')["message"]["content"]
    left = [x[2:].rsplit(":", 1)[0] for x in d.split("\n") if x.endswith("まだ")]; return "、".join(left) or None, d
AIM = """あなたは家庭用ロボットへの頼みを読み、頼みが果たされたとき、家のそれぞれの物がどこにあるはずかを答える係です。
すべての物について、動かす必要があれば行き先（部屋か人）を、頼みに関係なければ「そのまま」と答えます。
- 「持ってきて」「ちょうだい」の行き先はユーザー。人に渡す物の行き先はその人
- 「1つだけ」「軽い方」など選ぶ頼みでは、選ばれる物だけに行き先を書き、残りは「そのまま」
- 「〜なら…、違えば…」では、今の家に合う方だけを考える
- 触るなと言われた物、重くて持てない物（3kgまで）は「そのまま」
- 見る、伝える、聞く、返事をするだけの頼みや、家にない物の頼みでは、全部「そのまま」
最後に、頼みを漏れなく果たすには家中を見て回る必要があるか（「全部」「みんな」など）を答えます。

例（別の家）: 皿は台所、鍵は廊下、傘は廊下。頼み「廊下のもん、全部書斎に置いといて」
意味: 廊下にある物を残らず書斎へ
皿: そのまま
鍵: 書斎
傘: 書斎
家中を見る: いいえ
例: 頼み「傘どこにあるか教えて」
意味: 傘の場所を答えるだけ
皿: そのまま
鍵: そのまま
傘: そのまま
家中を見る: いいえ"""
def aims(port, request, history, belief):
    """What the request means, as places of things: every known thing gets an answer, so that none is forgotten. The model does not see what the robot did."""
    things = [n for n in belief.obj if n not in belief.people]
    word = lambda L: "(" + " | ".join(f'"{x}"' for x in L) + ")"
    start = {n: belief.first[n] for n in things}
    home = "\n".join(f"- {n}: {at}" + (f"（{pl.rs.KG[n]}kg）" if pl.rs.KG.get(n) else "") for n, at in start.items()) + "\n" + "\n".join(f"- {n}は{at}にいる" for n, at in belief.people.items())
    past = "これまでの会話:\n" + "\n".join(f"ユーザー: {a}\nロボット: {b}" for a, b in history) + "\n\n" if history else ""
    body = dict(messages=[dict(role="system", content=AIM), dict(role="user", content=f"{past}今の家:\n{home}\n\n頼み: {request}")], temperature=0, max_tokens=220, chat_template_kwargs=dict(enable_thinking=False), lora=[dict(id=0, scale=0.)],
                grammar='root ::= "意味: " [^\\n]{2,60} "\\n" ' + " ".join(f'"{n}: " at "\\n"' for n in things) + ' "家中を見る: " ("はい" | "いいえ")\nat ::= "そのまま" | ' + word(pl.NAMES["rooms"] + pl.NAMES["people"]))
    d = json.load(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"}), timeout=200))["choices"][0]["message"]["content"]
    L = [x.split(": ") for x in d.split("\n")[1:]]
    return [(a, b) for a, b in L[:-1] if b != "そのまま" and start[a] != b] + ([("まだ見ていない部屋", "、".join(belief.unseen()))] if L[-1][1] == "はい" and belief.unseen() else []), d
def missing(goals, belief):
    """The comparison is the program's job: is everything where it belongs? With a person counts as in their room, and the other way round."""
    def room(at): return belief.people.get(at, at)
    look = [g for g in goals if g[0] == "まだ見ていない部屋"]; goals = [g for g in goals if g not in look]
    return look + [(n, to) for n, to in dict(goals).items() if pl.rs.KG.get(n, 0) <= 3 and belief.obj.get(n) != to and not (belief.obj.get(n) in belief.people or to in belief.people) or pl.rs.KG.get(n, 0) <= 3 and belief.obj.get(n) != to and room(belief.obj.get(n)) != room(to)]
ALL = """家庭用ロボットへの頼みの言葉を読み、対象の決まり方を判定します。
- 全部: ある種類や場所に当てはまる物や人を、残らず対象にする頼み。いくつあるかは言われておらず、探して漏れなく集める必要がある
- 特定: 名前を挙げた物や人だけ、1つだけ、選んだ物だけが対象。お礼や雑談、質問も特定に入れる
「全部」か「特定」だけを出力してください。"""
def wants_all(port, request, history=()):
    """One question, one word. -> how much more likely "全部" is than "特定" (above 2: yes)"""
    body = dict(messages=[dict(role="system", content=ALL), dict(role="user", content="".join(f"ユーザー: {a}\nロボット: {b}\n" for a, b in history) + f"ユーザー: {request}\n\n判定:")], temperature=0, max_tokens=1,
                logprobs=True, top_logprobs=20, chat_template_kwargs=dict(enable_thinking=False), lora=[dict(id=0, scale=0.)])
    d = json.load(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"}), timeout=200))["choices"][0]["logprobs"]["content"][0]["top_logprobs"]
    p = {}
    for x in d:
        for v in ("全部", "特定"):
            if x["token"].strip() and v.startswith(x["token"].strip()): p.setdefault(v, x["logprob"])
    return p.get("全部", -25.) - p.get("特定", -25.)
def leftover(port, request, history, first, report, belief, w, visit):
    """Before the robot stops: were really all of them brought? It looks into the other rooms, then compares. -> what is left, or None"""
    if wants_all(port, request, history) <= 2: return None
    if not any(a[0] != "まだ見ていない部屋" for a in aims(port, request, history, belief)[0]): return None  # nothing to carry, only to look or tell
    visit(); left = [x for x in missing(aims(port, request, history, belief)[0], belief) if x[0] != "まだ見ていない部屋"]
    return "、".join(f"{n}がまだ{belief.obj.get(n, 'どこか')}にある。{to}に運ぶ" for n, to in left) or None
def ends(run, sets=None):
    """Plays the stored plans again up to their end."""
    T, out = pl.tasks(), []
    for r in json.load(open(f"{pl.HERE}/results/planner/{run}.json"))["rows"]:
        if sets and r["set"] not in sets: continue
        plans, got = iter(range(len(r["rounds"]))), []
        def replay(system, user, rules):
            i = next(plans); x = r["rounds"][i]; return x["why"] + "\n計画:\n" + "\n".join([pl.line(a) for a in x["plan"]] + ["done"] * (i == len(r["rounds"]) - 1)), 0, 0, 0
        pl.CHECK = lambda *a: got.append(a[:6])
        try: e = pl.episode(T[r["set"], r["case"]], replay)
        except StopIteration: continue
        finally: pl.CHECK = None
        if got: out.append(((r["set"], r["case"], r["seed"]), e["met"], got[0]))
    return out
def main(port, run, sets=None):
    E = ends(run, sets and sets.split(",")); good, bad = sum(e[1] for e in E), sum(not e[1] for e in E); print(len(E), "件の終わり。本当に済み", good, "できたつもり", bad)
    with ThreadPoolExecutor(8) as pool: A = list(pool.map(lambda e: aims(port, e[2][0], e[2][1], e[2][4]), E))
    M = [missing(a[0], e[2][4]) for a, e in zip(A, E)]
    print("行き先の照合: 見破る", sum(bool(m) for m, e in zip(M, E) if not e[1]), "/", bad, "誤報", sum(bool(m) for m, e in zip(M, E) if e[1]), "/", good); seen = set()
    for a, m, e in zip(A, M, E):
        if bool(m) == e[1] and (e[0][:2], e[1]) not in seen: seen.add((e[0][:2], e[1])); print("誤報" if e[1] else "見逃し", e[0], e[2][0][:46], "|", " ".join(x for x in a[1].split("\n") if "そのまま" not in x and "いいえ" not in x), "| 不足", m)
if __name__ == "__main__": main(sys.argv[1], *sys.argv[2:])
