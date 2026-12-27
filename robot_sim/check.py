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
NEED = """あなたは家庭用ロボットへの頼みを読み、頼みを果たすには、家にある物のうちどれを、最後にどこへ（誰へ）運べばよいかを答える係です。
- 言葉に出た物をそのまま写さず、相手が何をしたいのかを考えて、それに要る物を選ぶ
- 「持ってきて」「ちょうだい」の行き先はユーザー。人に渡す物の行き先はその人
- 運ぶ物が2つ以上あれば、全部を1行ずつ書く
- 触るなと言われた物、重くて持てない物（3kgまで）は書かない
- 話す、聞く、教える、返事をするだけなら「なし」

例（別の家）: 頼み「窓がくもってるから、あれ貸して」
意味: 窓をふく物がほしい
運ぶ物:
雑巾 → ユーザー
例: 頼み「傘どこにあるか教えて」
意味: 傘の場所を答えるだけ
運ぶ物:
なし"""
def need(port, request, history, belief):
    """The same question, but only the things that must move are named. Works in a home nobody has described, too."""
    things = [n for n in belief.obj if n not in belief.people]
    home = "\n".join(f"- {n}: {at}" + (f"（{pl.rs.KG[n]}kg）" if pl.rs.KG.get(n) else "") for n, at in belief.obj.items() if n in things) + "\n" + "\n".join(f"- {n}は{at}にいる" for n, at in belief.people.items())
    past = "これまでの会話:\n" + "\n".join(f"ユーザー: {a}\nロボット: {b}" for a, b in history) + "\n\n" if history else ""
    word = lambda L: "(" + " | ".join(f'"{x}"' for x in L) + ")"
    unknown = "\n（まだ見ていない部屋がある。家にありそうな物の名前で答えてよい）" if belief.unseen() and not belief.told else ""
    body = dict(messages=[dict(role="system", content=NEED), dict(role="user", content=f"{past}今の家:\n{home}{unknown}\n\n頼み: {request}")], temperature=0, max_tokens=120, chat_template_kwargs=dict(enable_thinking=False), lora=[dict(id=0, scale=0.)],
                grammar='root ::= "意味: " [^\\n]{2,50} "\\n運ぶ物:\\n" ("なし" | one ("\\n" one){0,5})\none ::= thing " → " ' + word(pl.NAMES["rooms"] + pl.NAMES["people"]) + "\nthing ::= " + " | ".join([word(things)] * bool(things) + ["[^\\n →]{1,12}"] * bool(unknown or not things)))
    d = json.load(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"}), timeout=200))["choices"][0]["message"]["content"]
    return [tuple(x.split(" → ")) for x in d.split("\n") if " → " in x]
def goal(port, how, request, history, belief):
    """-> one line for the planner, or "": nothing is to be carried"""
    pairs = need(port, request, history, belief) if how == "need" else [x for x in aims(port, request, history, belief)[0] if x[0] != "まだ見ていない部屋"] if belief.told else []
    return "、".join(f"{n}は{to}" + ("のところ" if to in pl.NAMES["people"] else "") for n, to in dict(pairs).items() if belief.obj.get(n) != to)
ROOM = lambda belief, at: belief.people.get(at, at)
def places(belief, pairs):
    """Rooms only: to a person or to their room is the same here."""
    return {n: ROOM(belief, to) for n, to in dict(pairs).items() if n != "まだ見ていない部屋" and belief.obj.get(n) != to and pl.rs.KG.get(n, 0) <= 3}
READ = {}
def reading(port, request, history, belief):
    """What two ways of asking agree on, as places of things. None: they do not agree. Neither has seen the plan."""
    key = (request, belief.text(dict(robot="", hand=None, open=False, people=pl.rs.W0["people"], obj={})))
    if key not in READ:
        a, b = places(belief, need(port, request, history, belief)), places(belief, aims(port, request, history, belief)[0])
        READ[key] = a if a == b else None
    return READ[key]
def agrees(port, request, history, belief, plan):
    """When the plan and both readings agreed, all of 138 plans were right. Without a clear reading there is nothing to compare."""
    want = reading(port, request, history, belief)
    return want is None or want == places(belief, pl.ends_at(plan, belief))
def differs(port, request, history, belief, plan):
    """-> what both readings say, if they agree and the plan does something else; None: nothing to ask. The second question is only put when the first differs."""
    hand, shown = None, []  # the readings do not know showing and call it bringing
    for a in plan:
        if a["action"] == "pick": hand = pl.find(a["target"], belief)[0] or a["target"]
        elif a["action"] == "show" and hand: shown.append((hand, a["target"]))
    did, pairs = places(belief, pl.ends_at(plan, belief)), dict(x for x in need(port, request, history, belief) if x not in shown); want = places(belief, pairs)
    if want == did or not want or want != places(belief, aims(port, request, history, belief)[0]): return None
    return {n: to for n, to in pairs.items() if n in want}
def overlooked(port, request, history, first, report, belief, w, visit):
    """The home was unknown and nothing has been carried in the end. Does the request need a thing after all? Then it looks everywhere and asks again,
    now with everything in view. ("テレビつけたい、あれ取ってきて" is the remote only to someone who sees that there is one.)"""
    if belief.told or any(x.startswith(("pick", "ask")) for x in report) or not need(port, request, history, belief): return None
    visit(); want = places(belief, need(port, request, history, belief))
    return "、".join(f"{n}が{belief.obj[n]}にある。{to}に運ぶ" for n, to in want.items() if n in belief.obj) or None
ALL = """家庭用ロボットへの頼みの言葉を読み、対象の決まり方を判定します。
- 全部: ある種類や場所に当てはまる物や人を、残らず対象にする頼み。いくつあるかは言われておらず、探して漏れなく集める必要がある
- 特定: 名前を挙げた物や人だけ、1つだけ、選んだ物だけが対象。お礼や雑談、質問も特定に入れる
「全部」か「特定」だけを出力してください。"""
CARE = """家庭用ロボットへの頼みを読み、同じ種類の物がいくつか見つかったときにどうするかを判定します。
- 任せる: どれを持っていってもよい、1つあれば足りる、または全部が対象。ふつうの頼みはこちら
- 確かめる: 話している人には決まった1つがある、取り違えると困ると言っている。なのに、どれなのかは言葉から分からない
「任せる」か「確かめる」だけを出力してください。"""
def one_word(port, rules, yes, no, request, history=()):
    """One question, one word. -> how much more likely `yes` is than `no`"""
    body = dict(messages=[dict(role="system", content=rules), dict(role="user", content="".join(f"ユーザー: {a}\nロボット: {b}\n" for a, b in history) + f"ユーザー: {request}\n\n判定:")], temperature=0, max_tokens=1,
                logprobs=True, top_logprobs=20, chat_template_kwargs=dict(enable_thinking=False), lora=[dict(id=0, scale=0.)])
    d = json.load(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"}), timeout=200))["choices"][0]["logprobs"]["content"][0]["top_logprobs"]
    p = {}
    for x in d:
        for v in (yes, no):
            if x["token"].strip() and v.startswith(x["token"].strip()): p.setdefault(v, x["logprob"])
    return p.get(yes, -25.) - p.get(no, -25.)
HOWMANY = """家庭用ロボットへの頼みを読み、物や人の数を答えることが求められているかを判定します。
- 個数: いくつあるか、何個、何枚、何人かを知りたがっている
- 用事: 運ぶ、渡す、伝える、場所を教えるなど。「1つ」「2枚とも」のように数が出てきても、数を知りたいのでなければこちら
「個数」か「用事」だけを出力してください。"""
def how_many(port, request, history=()): return one_word(port, HOWMANY, "個数", "用事", request, history)
def wants_all(port, request, history=()): return one_word(port, ALL, "全部", "特定", request, history)  # above 2: yes
def careful(port, request, history=()): return one_word(port, CARE, "確かめる", "任せる", request, history) > 1.5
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
