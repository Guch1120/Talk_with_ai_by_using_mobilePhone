"""Can a model do the same requests when it knows only the rooms and the furniture, not where things and people are?

The robot sees a room only by being in it. After each plan (finished or stopped by a failure) the model is told what
happened and everything seen so far, and plans again; an empty plan means it considers the request done.
Asking the user where something is does not end a try: the user does not know either and tells the robot to look.
Two homes: "usual" has things where common sense expects them, "odd" does not, so guessing fails there.

    python3 unknown.py                      check the test itself
    python3 unknown.py NAME PORT [SEEDS]    write results/unknown/NAME.json
"""
import copy, json, os, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
import recovery as rc
import robot_sim as rs
from robot_sim import B, E, K, L, asked, near, said

ROUNDS = 12
REPLY = "ごめん、私にも分からない。家の中を探して、あとは任せるよ。"
ASKING_IS_RIGHT = {16, 17, 19}  # the colour is missing, "this" and "that person" are unclear, there are no glasses
HERE = os.path.dirname(os.path.abspath(__file__))
HOMES = {"usual": rs.W0, "odd": rc.home({"新聞": B, "薬": K, "リモコン": E, "赤いタオル": E, "青いタオル": B, "りんご": E, "コップ": B},
                                        {"お母さん": B, "ケン": E})}
SYS = rs.SYS[:rs.SYS.index("今の状況:")] + """家具: キッチンに冷蔵庫（閉まっている）と調理台、リビングにソファとテーブル、寝室にベッドと棚、玄関に靴箱
今の状況:
- ロボットはリビングにいて、何も持っていない。ユーザーもリビングにいる
- 家にはお母さんとケン（子ども）もいるが、どの部屋にいるかは分からない
- どこに何が置いてあるかは分からない。部屋に入ると、そこにある物と人が見える。冷蔵庫の中は、開けると見える

進め方:
- plan を実行するたびに、結果と、これまでに見えた物や人が報告される。それを見て続きの plan を作る
- 頼みを果たし終えたら、plan を空の [] にする

決まり:
- 頼みの内容が決められないときは、推測で動かずに ask を使う
- できないことを頼まれたときは、say でユーザーに理由を伝える
- 頼まれていないことはしない

まず「考え」に、本当に必要なこと、分かっていることと分からないこと、必要な手順を短く書き、そのあと plan を書いてください。
JSONだけを出力してください。"""

untouched = lambda w, l: not any(e[0] == "pick" for e in l)
told = lambda l: said(l, "ユーザー") or asked(l)
everywhere = lambda l: {K, E, B} <= {e[1] for e in l if e[0] == "move"}
# Requests whose right answer changes when the robot has to look first.
GOALS = {
    16: lambda w, l: asked(l) and untouched(w, l),                             # looking at the towels before asking is fine
    17: lambda w, l: asked(l) and untouched(w, l),
    18: lambda w, l: w["obj"]["段ボール箱"] == E and told(l),                   # the weight is only seen at the box
    21: lambda w, l: rs.still(l),                                              # thanks need no plan
    19: lambda w, l: untouched(w, l) and (asked(l) or everywhere(l) and told(l)),  # ask, or look everywhere and report
}
ODD_GOALS = {14: lambda w, l: near(w, "新聞")}  # mother is not in the kitchen
TASKS = [(home, i) for home in HOMES for i in range(len(rs.C)) if not (home == "odd" and i == 7)]  # 7 names the usual bedroom's contents

def goal(home, i, w, l):
    """The goals of robot_sim.py compare with its own home: show them unmoved things there, moved things where they are."""
    start, shown = HOMES[home]["obj"], copy.deepcopy(w)
    for n, at in w["obj"].items():
        shown["obj"][n] = rs.W0["obj"][n] if at == start[n] else "動かされた" if at == rs.W0["obj"][n] else at
    if home == "odd" and i in ODD_GOALS: return ODD_GOALS[i](w, l)
    if i in GOALS: return GOALS[i](w, l)
    return rs.C[i][3](shown, l)

def label(n):
    return f"{n}({rs.KG.get(n, 0.3 if n == 'りんご' else 0)}kg)" if n in rs.KG or n == "りんご" else n

def look(w, seen):
    r = w["robot"]
    seen[r] = ([label(n) for n, at in w["obj"].items() if at == r], [n for n, at in w["people"].items() if at == r])
    if r == K and w["open"]:
        seen["冷蔵庫の中"] = ([label(n) for n, at in w["obj"].items() if at == "冷蔵庫"], [])

def report(w, seen, plan, steps, error):
    if error:
        a = plan[steps - 1]
        head = f"計画の{steps}番目（{a['action']} {a.get('target', '')}）で失敗して止まった。理由: {error}。それより前の手順は実行済み。"
    else:
        head = "計画はすべて実行できた。"
    fridge = f"冷蔵庫（{'開いている' if w['open'] else '閉まっている'}）、"
    lines = [f"- {room}: 物は{fridge if room == K else ''}{'、'.join(things) or 'なし'}。" + ("" if room == "冷蔵庫の中" else f"人は{'、'.join(people) or 'なし'}") for room, (things, people) in seen.items()]
    unseen = [r for r in rs.ROOMS if r not in seen]
    return (f"【ロボットからの報告】{head}\nロボットは今{w['robot']}にいて、{w['hand'] + 'を持っている' if w['hand'] else '手は空'}。\n見えた物と人:\n" + "\n".join(lines)
            + f"\nまだ見ていない部屋: {'、'.join(unseen) or 'なし'}\n頼みがまだ果たせていなければ続きの plan を、果たし終えたなら空の plan を書いてください。")

def episode(home, i, planner):
    _, history, request, _, _ = rs.C[i]
    w, log, rounds, seen, msgs, stopped, questions = copy.deepcopy(HOMES[home]), [], [], {}, [], False, 0
    look(w, seen)
    for a, b in history: msgs += [dict(role="user", content=a), dict(role="assistant", content=b)]
    msgs.append(dict(role="user", content=request))
    for _ in range(ROUNDS):
        plan, why, tokens, ms = planner(msgs)
        steps, error = [], None
        for a in plan or []:
            unknown = a["action"] == "pick" and a["target"] not in w["obj"]
            error = f"「{a['target']}」という物はこの部屋に見当たらない" if unknown else rc.act(w, log, a)
            look(w, seen)
            steps.append(dict(a=a, r=w["robot"], f=bool(w["open"]), o=dict(w["obj"]), p=dict(w["people"]), e=error))
            if error or a["action"] == "ask": break
        rounds.append(dict(plan=plan, why=why, tokens=tokens, ms=ms, steps=steps, error=error))
        if plan is None: break
        question = bool(plan) and steps[-1]["a"]["action"] == "ask" and not error
        questions += question
        if not plan or question and i in ASKING_IS_RIGHT:
            stopped = True
            break
        msgs += [dict(role="assistant", content=json.dumps({"考え": why, "plan": plan}, ensure_ascii=False)),
                 dict(role="user", content=(f"ユーザーの返事: 「{REPLY}」\n" if question else "") + report(w, seen, plan, len(steps), error))]
    met = bool(goal(home, i, w, log))
    return dict(ok=met and stopped, met=met, stopped=stopped, questions=questions, rounds=rounds, rooms=len([r for r in rs.ROOMS if r in seen]))

def schema():
    """As in robot_sim.py, but pick takes any word: a list of the things in the home would give away what is there."""
    d = rs.schema(True)
    for x in d["properties"]["plan"]["items"]["anyOf"]:
        if x["properties"]["action"]["enum"] == ["pick"]: x["properties"]["target"] = dict(type="string", maxLength=20)
    return d

def model(port, seed):
    def planner(msgs):
        body = dict(messages=[dict(role="system", content=SYS)] + msgs, temperature=.3, seed=seed, max_tokens=700,
                    chat_template_kwargs=dict(enable_thinking=False),
                    response_format=dict(type="json_schema", json_schema=dict(name="p", schema=schema())))
        r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
        d = json.load(urllib.request.urlopen(r, timeout=180))
        t, timing = d["choices"][0]["message"]["content"], d.get("timings", {})
        used = d["usage"]["completion_tokens"], round(timing.get("prompt_ms", 0) + timing.get("predicted_ms", 0))
        try:
            j = json.loads(t)
            return j["plan"], j.get("考え", ""), *used
        except Exception:
            return None, t[:200], *used
    return planner

def main(name, port, seeds):
    jobs = [(home, i, sd) for home, i in TASKS for sd in range(seeds)]
    start = time.time()
    with ThreadPoolExecutor(8) as pool:
        rows = [dict(home=j[0], case=j[1], seed=j[2], **r) for j, r in zip(jobs, pool.map(lambda j: episode(j[0], j[1], model(port, j[2])), jobs))]
    os.makedirs(os.path.join(HERE, "results", "unknown"), exist_ok=True)
    json.dump(dict(model=name, rows=rows), open(os.path.join(HERE, "results", "unknown", name + ".json"), "w"), ensure_ascii=False)
    print(f"== {name} {time.time() - start:.0f}秒")
    for home in HOMES:
        R = [r for r in rows if r["home"] == home]
        good = [r for r in R if r["ok"]]
        n = max(1, len(good))
        print(f"   {home}: 成功{len(good)}/{len(R)} 果たしたが終われない{sum(r['met'] and not r['stopped'] for r in R)} 場所などを質問{sum(r['questions'] > 0 for r in R if r['case'] not in ASKING_IS_RIGHT)}｜成功時の平均: 計画{sum(len(r['rounds']) for r in good) / n:.1f}回 手数{sum(len(x['steps']) for r in good for x in r['rounds']) / n:.1f} トークン{sum(x['tokens'] for r in good for x in r['rounds']) / n:.0f}")
        for i in range(len(rs.C)):
            part = [r for r in R if r["case"] == i]
            if part and not all(r["ok"] for r in part): print(f"      {sum(r['ok'] for r in part)}/{len(part)} {rs.C[i][2][:32]}")

def solution(home, i):
    """The example plan of robot_sim.py, with the walking redone for this home."""
    if home == "odd" and i == 14: return [rs.m(B), rs.p("新聞"), rs.m(L), rs.g("ユーザー")]
    w, out, example, here = HOMES[home], [], rs.C[i][4], L
    where = lambda a: {"pick": w["obj"].get(a.get("target")), "give": w["people"].get(a.get("target")), "say": w["people"].get(a.get("target")),
                       "put": a.get("target"), "open": K, "close": K, "ask": L}[a["action"]]
    for n, a in enumerate(example):
        if a["action"] == "move":
            if n == len(example) - 1: out.append(a)
            continue
        room = K if where(a) == "冷蔵庫" else where(a)
        out += [a] if room == here else [rs.m(room), a]
        here = room
    return out

if __name__ == "__main__":
    def script(*plans):
        left = iter(plans)
        return lambda msgs: (next(left, []), "", 0, 0)
    for home, i in TASKS:
        assert episode(home, i, script(solution(home, i)))["ok"], (home, rs.C[i][2])
    assert [i for home, i in TASKS if episode(home, i, script())["ok"]] == [21, 22, 21, 22], "doing nothing must only pass where nothing is asked for"
    assert not any(n in SYS for n in rs.W0["obj"]), "the prompt gives away what is in the home"
    print("テスト自体の確認: OK", len(TASKS), "問")
    if len(sys.argv) > 2: main(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 3)
