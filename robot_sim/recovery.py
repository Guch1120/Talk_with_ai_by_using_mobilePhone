"""Does a model recover when its plan fails, and does the task succeed then?

The plan stops at the first step that fails. The model is told why, where the robot is and what it sees there, and plans
again from that state (at most RETRIES times). Two sets of tasks:
- the 23 requests of robot_sim.py, where only the model's own mistakes fail
- SURPRISES, where the home differs from what the model was told, so even a perfect first plan fails

    python3 recovery.py                 check the test itself
    python3 recovery.py NAME PORT       write results/recovery/NAME.json
"""
import copy, json, os, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
import robot_sim as rs
from robot_sim import B, E, K, L, asked, c, g, m, near, o, p, q, s, said, u

RETRIES = 4
# With "search" as the last argument the report also carries this policy; results go to NAME+search.json.
POLICY = ("失敗したときの方針: 一度の失敗であきらめない。たまたまの失敗ならもう一度試す。物や人が見当たらないなら、"
          "まだ見ていない部屋を順に探す。それでもだめなときだけ、ユーザーに伝える。")
SEARCH = sys.argv[-1] == "search"
HERE = os.path.dirname(os.path.abspath(__file__))

def home(obj=None, people=None, **events):
    w = copy.deepcopy(rs.W0)
    w["obj"].update(obj or {})
    w["people"].update(people or {})
    return dict(w, **events)

told = lambda l: said(l, "ユーザー") or asked(l)
went = lambda l, room: ("move", room) in l
# kind, request, the real home, goal, plans that must succeed one after another
SURPRISES = [
    ("物が違う部屋", "新聞持ってきて", home({"新聞": B}), lambda w, l: near(w, "新聞"),
     [[m(E), p("新聞")], [m(K), p("新聞")], [m(B), p("新聞"), m(L), g("ユーザー")]]),
    ("人が違う部屋", "お母さんに、今日は晩ご飯いらないって伝えて", home(people={"お母さん": B}), lambda w, l: said(l, "お母さん"),
     [[m(K), s("お母さん", "いらない")], [m(B), s("お母さん", "晩ご飯いらないって")]]),
    ("人が違う部屋", "薬をケンに渡して", home(people={"ケン": E}), lambda w, l: w["obj"]["薬"] == "ケン",
     [[m(B), p("薬"), g("ケン")], [m(E), g("ケン")]]),
    ("物も人も違う", "新聞をケンに渡して", home({"新聞": K}, {"ケン": E}), lambda w, l: w["obj"]["新聞"] == "ケン",
     [[m(E), p("新聞")], [m(K), p("新聞"), m(B), g("ケン")], [m(E), g("ケン")]]),
    ("つかみ損ねる", "コップ持ってきて", home(slip={"コップ"}), lambda w, l: near(w, "コップ"),
     [[m(K), p("コップ")], [p("コップ"), m(L), g("ユーザー")]]),
    ("途中で落とす", "りんご持ってきて", home(drop={"りんご"}), lambda w, l: near(w, "りんご"),
     [[m(K), p("りんご"), m(L)], [p("りんご"), m(L), g("ユーザー")]]),
    ("扉が固い", "冷蔵庫のお水ちょうだい", home(stuck=1), lambda w, l: near(w, "水のペットボトル"),
     [[m(K), o], [o, p("水のペットボトル"), m(L), g("ユーザー")]]),
    ("物がどこにもない", "リモコン持ってきて", home({"リモコン": "不明"}), lambda w, l: went(l, B) and told(l),
     [[m(B), p("リモコン")], [m(L), s("ユーザー", "見つかりませんでした")]]),
    ("部屋に入れない", "薬持ってきて", home(blocked={B}), lambda w, l: told(l), [[m(B)], [s("ユーザー", "寝室に入れません")]]),
]
TASKS = [(x[0], x[1], x[2], None, x[3]) for x in rs.C] + [("想定外", [], x[1], x[2], x[3]) for x in SURPRISES]
FIRST = len(rs.C)  # index of the first surprise

def view(w):
    r = w["robot"]
    things = [n for n, at in w["obj"].items() if at == r or (at == "冷蔵庫" and r == K and w["open"])]
    people = [n for n, at in w["people"].items() if at == r]
    return f"ロボットは{r}にいて、{w['hand'] + 'を持っている' if w['hand'] else '手は空'}。この部屋に見える物: {'、'.join(things) or 'なし'}。人: {'、'.join(people) or 'なし'}。"

def act(w, log, a):
    """Performs one step on the real home. Returns why it failed, or None."""
    k, t, x, r = a["action"], a.get("target", ""), a.get("text", ""), w["robot"]
    if k == "move":
        if t in w.get("blocked", ()):
            return f"{t}のドアが開かず、中に入れない"
        if w["hand"] in w.get("drop", ()) and t != r:
            thing, w["hand"] = w["hand"], None
            w["obj"][thing] = r
            w["drop"] = set()
            return f"{thing}を床に落としてしまった"
        w["robot"] = t
        log.append(("move", t))
    elif k in ("open", "close"):
        if r != K: return "冷蔵庫はこの部屋にない"
        if k == "open" and w.get("stuck"):
            w["stuck"] -= 1
            return "扉が固くて、今回は開かなかった"
        (w["open"].add if k == "open" else w["open"].discard)(t)
    elif k == "pick":
        at = w["obj"][t]
        if w["hand"]: return f"手に{w['hand']}を持っているので、ほかの物を取れない"
        if at == "冷蔵庫" and r == K and not w["open"]: return "冷蔵庫が閉まっている"
        if at != r and not (at == "冷蔵庫" and r == K): return f"{t}がこの部屋に見当たらない"
        if rs.KG.get(t, 0) > 3: return f"{t}は{rs.KG[t]}kgあり、重すぎて持ち上がらない"
        if t in w.get("slip", ()):
            w["slip"] = set()
            return f"{t}をつかみ損ねた。{t}は同じ場所にある"
        w["hand"], w["obj"][t] = t, "手"
        log.append(("pick", t))
    elif k == "put":
        if not w["hand"]: return "何も持っていない"
        if t != r: return f"ロボットは{r}にいるので、{t}には置けない"
        w["obj"][w["hand"]], w["hand"] = r, None
    elif k == "give":
        if not w["hand"]: return "何も持っていない"
        if w["people"][t] != r: return f"{t}がこの部屋にいない"
        w["obj"][w["hand"]], w["hand"] = t, None
    elif k == "say":
        if w["people"][t] != r: return f"{t}がこの部屋にいないので、声が届かない"
        log.append(("say", t, x))
    elif k == "ask":
        if w["people"]["ユーザー"] != r: return "ユーザーがこの部屋にいないので、質問できない"
        log.append(("ask", "ユーザー", x))
    return None

def episode(task, planner):
    """planner(messages) -> (plan, why, tokens, ms). Returns the whole story of one try."""
    kind, history, request, truth, goal = task
    w, log, rounds, msgs = copy.deepcopy(truth or rs.W0), [], [], []
    for a, b in history: msgs += [dict(role="user", content=a), dict(role="assistant", content=b)]
    msgs.append(dict(role="user", content=request))
    while True:
        plan, why, tokens, ms = planner(msgs)
        steps, error = [], None
        for n, a in enumerate(plan or []):
            error = act(w, log, a)
            steps.append(dict(a=a, r=w["robot"], f=bool(w["open"]), o=dict(w["obj"]), p=dict(w["people"]), e=error))
            if error or a["action"] == "ask": break
        rounds.append(dict(plan=plan, why=why, tokens=tokens, ms=ms, steps=steps, error=error))
        if plan is None or not error or len(rounds) > RETRIES: break
        msgs += [dict(role="assistant", content=json.dumps({"考え": why, "plan": plan}, ensure_ascii=False)),
                 dict(role="user", content=f"【ロボットからの報告】計画の{len(steps)}番目（{a['action']} {a.get('target', '')}）で失敗して止まった。理由: {error}。"
                      f"それより前の手順は実行済み。今の様子: {view(w)}行っていない部屋の物や人の場所は、最初に聞いた情報と違うかもしれない。"
                      "頼みを果たせるように、今の状態から続きの計画を作り直してください。どうしても果たせないなら、ユーザーのいる部屋へ行って伝えてください。" + (POLICY if SEARCH else ""))]
    ok = error is None and plan is not None and bool(goal(w, log))
    return dict(ok=ok, first=ok and len(rounds) == 1, rounds=rounds, told=told(log))

def model(port, seed, reason=True):
    prompt = rs.SYS + ("\n\nまず「考え」に、本当に必要なこと、できない理由や分からない点の有無、必要な手順を短く書き、そのあと plan を書いてください。" if reason else "") + "\nJSONだけを出力してください。"
    def planner(msgs):
        body = dict(messages=[dict(role="system", content=prompt)] + msgs, temperature=.3, seed=seed, max_tokens=700,
                    chat_template_kwargs=dict(enable_thinking=False),
                    response_format=dict(type="json_schema", json_schema=dict(name="p", schema=rs.schema(reason))))
        r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
        d = json.load(urllib.request.urlopen(r, timeout=120))
        t, timing = d["choices"][0]["message"]["content"], d.get("timings", {})
        used = d["usage"]["completion_tokens"], round(timing.get("prompt_ms", 0) + timing.get("predicted_ms", 0))
        try:
            j = json.loads(t)
            return j["plan"], j.get("考え", ""), *used
        except Exception:
            return None, t[:200], *used
    return planner

def main(name, port, seeds=3):
    # One request at a time, so the times are comparable. The first request only warms the prompt cache.
    speed = {}
    for reason in (False, True):
        one = model(port, 0, reason)
        one([dict(role="user", content="こんにちは")])
        times = [one([dict(role="user", content=x[2])]) for x in rs.C if not x[1]]
        speed["think" if reason else "direct"] = dict(ms=sorted(t[3] for t in times)[len(times) // 2], tokens=round(sum(t[2] for t in times) / len(times)))
    jobs = [(i, sd) for i in range(len(TASKS)) for sd in range(seeds)]
    with ThreadPoolExecutor(4) as pool:
        rows = [dict(case=i, seed=sd, **r) for (i, sd), r in zip(jobs, pool.map(lambda j: episode(TASKS[j[0]], model(port, j[1])), jobs))]
    os.makedirs(os.path.join(HERE, "results", "recovery"), exist_ok=True)
    json.dump(dict(model=name, speed=speed, rows=rows), open(os.path.join(HERE, "results", "recovery", name + ".json"), "w"), ensure_ascii=False)
    print(f"== {name} 時間 すぐ{speed['direct']} 考え付き{speed['think']}")
    for label, part in (("いつもの23問", [r for r in rows if r["case"] < FIRST]), ("想定外9問", [r for r in rows if r["case"] >= FIRST])):
        failed = [r for r in part if r["rounds"][0]["error"]]
        print(f"   {label}: 1回目で成功{sum(r['first'] for r in part)} → 立て直し込み{sum(r['ok'] for r in part)}/{len(part)}｜途中で失敗した{len(failed)}回のうち立て直し成功{sum(r['ok'] for r in failed)}、作り直し平均{sum(len(r['rounds']) - 1 for r in failed) / max(1, len(failed)):.1f}回")
    for i in range(FIRST, len(TASKS)):
        part = [r for r in rows if r["case"] == i]
        print(f"   {sum(r['ok'] for r in part)}/{len(part)} {SURPRISES[i - FIRST][0]}: {TASKS[i][2]}")

if __name__ == "__main__":
    def script(plans):
        left = iter(plans)
        return lambda msgs: (next(left, None), "", 0, 0)
    for i, x in enumerate(SURPRISES):
        r = episode(TASKS[FIRST + i], script(x[4]))
        assert r["ok"] and len(r["rounds"]) == len(x[4]), (x[0], r["ok"], len(r["rounds"]))
        assert not episode(TASKS[FIRST + i], script(x[4][:1] * (RETRIES + 1)))["first"], x[0] + ": the first plan must fail"
    for i, x in enumerate(rs.C):
        assert episode(TASKS[i], script([x[4]]))["first"], x[2]
    print("テスト自体の確認: OK 想定外", len(SURPRISES), "問")
    if len(sys.argv) > 2: main(sys.argv[1] + ("+search" if SEARCH else ""), int(sys.argv[2]))
