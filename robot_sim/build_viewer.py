"""Builds viewer.html from template.html and results/*.json. The plans are executed here, so the page only replays them."""
import copy, glob, json, os
import athome as ah
import ja
import planner as pl
import recovery as rc
import robot_sim as rs
import unknown as un
HERE = os.path.dirname(os.path.abspath(__file__))
WHY = {"move": "その部屋はない", "open": "同じ部屋にいない、または開けられない", "close": "同じ部屋にいない、または閉められない",
       "pick": "同じ部屋にない、手がふさがっている、重すぎる、または存在しない", "put": "何も持っていないか、違う部屋にいる",
       "give": "何も持っていないか、相手が同じ部屋にいない", "say": "相手が同じ部屋にいない", "ask": "ユーザーが同じ部屋にいない"}

GB = {"iPhone-E4B-v4": 4.22, "iPhone-E4B-v5": 4.22, "iPhone-E4B-tuned": 4.27, "iPhone-E4B-find": 4.27, "E4B-new": 4.22, "E4B-tuned1": 4.27, "E2B": 3.35, "E4B": 5.15, "E4B-4.2GB": 4.22, "iPhone-E4B": 4.22, "12B-QAT4": 6.72, "12B-IQ4": 6.38, "12B-Q3KM": 5.69, "12B-IQ3": 4.64,
      "12B-IQ2": 4.21, "Qwen4B": 2.74, "Qwen9B": 5.68}
# Runs of the app on the iPhone and later PC runs. The first ones stay, so that every change can be compared.
PHONE = {"iPhone-E4B": "iPhone E4B 最初の版", "iPhone-E4B-v4": "iPhone E4B 改良後", "iPhone-E4B-tuned": "iPhone E4B 追加学習後", "iPhone-E4B-find": "iPhone E4B 探す技能つき"}
LATER = {"E4B-4.2GB-fresh": "E4B 軽い版", "E4B-new": "E4B 軽い版・改良後", "E4B-tuned1": "E4B 追加学習1回目"}
NAMES = {**PHONE, **LATER, "iPhone-E4B-v5": "iPhone E4B 改良後", "iPhone-E4B-tuned": "iPhone E4B 追加学習後", "Qwen4B": "Qwen4B", "Qwen9B": "Qwen9B", "E4B-4.2GB": "E4B 軽い版", "12B-QAT4": "12B 4bit QAT", "12B-IQ4": "12B 4bit IQ4", "12B-Q3KM": "12B 3bit Q3KM", "12B-IQ3": "12B 3bit IQ3",
         "12B-IQ2": "12B 2bit", "E2B": "E2B（今）", "E4B": "E4B 公式"}

def moved(now, start):
    """Only what is not where it started; the page fills in the rest."""
    return {n: at for n, at in now.items() if start.get(n) != at}

def recovered(row, truth=None):
    """One try with its replans, as steps the page can play."""
    truth = truth or rc.TASKS[row["case"]][3] or rs.W0
    steps = [dict(s=dict(r="リビング", f=False, o=moved(truth["obj"], rs.W0["obj"]), p=moved(truth["people"], rs.W0["people"])))]
    for n, one in enumerate(row["rounds"]):
        for x in one["steps"]:
            state = dict(r=x["r"], f=x["f"], o=moved(x["o"], rs.W0["obj"]), p=moved(x["p"], rs.W0["people"]))
            steps.append(dict(a=step(x["a"]), s=state, q=n, **({"e": x["e"]} if x["e"] else {}), **({"auto": 1} if x["a"].get("auto") else {})))
    last = row["rounds"][-1]
    return dict(steps=steps, ok=row["ok"], redo=len(row["rounds"]) - 1, e=last["error"] or "", whys=[x["why"] for x in row["rounds"]])

def replayed(row, truth):
    """The app reports its steps without the whole home: act them out again to know where everything was."""
    w, log = copy.deepcopy(truth), []
    for one in row["rounds"]:
        for n, x in enumerate(one["steps"]):
            if "a" in x: continue
            a = dict(action=x["action"], target=x["target"], text=x.get("text", ""), auto=x["auto"])
            error = rc.act(w, log, a) if not x["error"] or a["action"] in ("move", "open", "pick") and a["target"] in (*rs.ROOMS, "冷蔵庫", *w["obj"]) else None
            assert w["robot"] == x["room"] and (w["hand"] or "") == x["holding"], (row["set"], row["case"], a, error, x)
            one["steps"][n] = dict(a=a, r=w["robot"], f=bool(w["open"]), o=dict(w["obj"]), p=dict(w["people"]), e=x["error"] or None)
    return row

def snap(world):
    return dict(r=world["robot"], f=bool(world["open"]), o=moved(world["obj"], rs.W0["obj"]))

def step(a, added=False):
    d = dict(k=a.get("action"), t=a.get("target", ""), x=a.get("text", ""))
    return dict(d, add=True) if added else d

def replay(case, plan, filled):
    full = rs.complete(plan) if filled else plan
    own = {id(a) for a in plan}
    steps = [dict(s=snap(rs.W0))]
    error, used = "", 0
    for n in range(1, len(full) + 1):
        world, log, err = rs.simulate(full[:n])
        a = full[n - 1]
        steps.append(dict(a=step(a, id(a) not in own), s=snap(world), **({"e": True} if err else {})))
        used = n
        if err:
            error = WHY.get(a["action"], "できない")
            break
        if a["action"] == "ask":
            break
    world, log, err = rs.simulate(full)
    return dict(steps=steps, ok=err is None and bool(rs.C[case][3](world, log)), e=error, left=[step(a) for a in full[used:]])

KNOWN = len(rc.TASKS) + len(pl.HELD)
CASES, MODES = KNOWN + len(pl.fresh.FRESH), 9
PLACE = {"known": (5, 0), "surprise": (5, rc.FIRST), "held": (5, len(rc.TASKS)), "usual": (6, 0), "odd": (7, 0), "fresh": (8, KNOWN)}

models = []
for path in sorted(glob.glob(os.path.join(HERE, "results", "*.json"))):
    data = json.load(open(path))
    marks = [[[] for _ in range(CASES)] for _ in range(MODES)]
    plans = [[None] * MODES for _ in range(CASES)]
    for row in data["rows"]:
        r, c = int(row["reason"]), row["case"]
        marks[r][c].append(2 if row["ok"] else 1 if row["ok_filled"] else 0)
        if row["seed"] == 0:
            plan, whys = row["plan"] or [], [row["why"]] if r else []
            plans[c][r] = {0: dict(replay(c, plan, False), whys=whys), 1: dict(replay(c, plan, True), whys=whys)}
    more = os.path.join(HERE, "results", "recovery", os.path.basename(path))
    speed = None
    if os.path.exists(more):
        extra = json.load(open(more))
        speed = extra["speed"]
        for row in extra["rows"]:
            marks[2][row["case"]].append(2 if row["first"] else 1 if row["ok"] else 0)
            if row["seed"] == 0:
                plans[row["case"]][2] = recovered(row)
    walk = {}
    more = os.path.join(HERE, "results", "unknown", os.path.basename(path))
    if os.path.exists(more):
        for row in json.load(open(more))["rows"]:
            mode = 3 + list(un.HOMES).index(row["home"])
            marks[mode][row["case"]].append(2 if row["ok"] else 0)
            if row["ok"]: walk.setdefault(mode, []).append((sum(len(x["steps"]) for x in row["rounds"]), len(row["rounds"])))
            if row["seed"] == 0: plans[row["case"]][mode] = recovered(row, un.HOMES[row["home"]])
    more = os.path.join(HERE, "results", "planner", os.path.basename(path))
    if os.path.exists(more):
        T = pl.tasks()
        for row in json.load(open(more))["rows"]:
            if row["set"] not in PLACE: continue
            mode, shift = PLACE[row["set"]]
            case = row["case"] + shift
            marks[mode][case].append(2 if row["ok"] else 0)
            if row["ok"]: walk.setdefault(mode, []).append((sum(len(x["steps"]) for x in row["rounds"]), len(row["rounds"])))
            if row["seed"] == 0: plans[case][mode] = recovered(row, T[row["set"], row["case"]][2])
    walk = {m: [round(sum(x[i] for x in v) / len(v), 1) for i in (0, 1)] for m, v in walk.items()}
    name = data["model"]
    models.append(dict(name=NAMES.get(name, name), gb=GB.get(name, "?"), marks=marks, plans=plans, speed=speed, walk=walk))
T = pl.tasks()
for folder, names in (("phone", PHONE), ("planner", LATER)):
    for key, name in names.items():
        path = os.path.join(HERE, "results", folder, key + ".json")
        if not os.path.exists(path): continue
        marks, plans, walk, ms = [[[] for _ in range(CASES)] for _ in range(MODES)], [[None] * MODES for _ in range(CASES)], {}, []
        for row in json.load(open(path))["rows"]:
            if row["set"] not in PLACE: continue
            (mode, shift), truth = PLACE[row["set"]], T[row["set"], row["case"]][2]
            marks[mode][row["case"] + shift].append(2 if row["ok"] else 0)
            ms += [x["ms"] for x in row["rounds"]]
            if row["ok"]: walk.setdefault(mode, []).append((sum(len(x["steps"]) for x in row["rounds"]), len(row["rounds"])))
            if row["seed"] == 0: plans[row["case"] + shift][mode] = recovered(replayed(row, truth), truth)
        walk = {m: [round(sum(x[i] for x in v) / len(v), 1) for i in (0, 1)] for m, v in walk.items()}
        same = next((m for m in models if m["name"] == name), None)
        if same:  # the requests written later, solved by the earlier planner
            for c in range(CASES):
                same["marks"][8][c] += marks[8][c]
                same["plans"][c][8] = plans[c][8]
            same["walk"][8] = walk[8]
            continue
        models.append(dict(name=name, gb=GB[key], marks=marks, plans=plans, speed=None, walk=walk, **({"ms": round(sum(ms) / len(ms))} if folder == "phone" else {})))
models.sort(key=lambda m: -sum(v > 0 for k in ((5, 6, 7) if any(m["marks"][5]) else (1,)) for c in m["marks"][k] for v in c) - 1000 * any(m["marks"][5]))
cases = [dict(k=c[0], h=c[1], u=c[2]) for c in rs.C] + [dict(k=x[0], h=[], u=x[1], s=1) for x in rc.SURPRISES + pl.HELD] \
    + [dict(k="初見", h=x[0], u=x[1], f=1, **({} if x[3] else {"n": 1})) for x in pl.fresh.FRESH]
def acted_out(row):
    """The app sends its RoboCup steps without what became of the rooms: do them again in the same world."""
    task = ah.MAKE[row["task"]][0](row["case"])
    w = task["world"]
    w.arrive()
    for one in row["rounds"]:
        for x in one["steps"]:
            if x["error"]:  # some errors come from the world, others (nothing fits the name) stop the robot before it acts
                try: same = copy.deepcopy(w).act(x) == x["error"]
                except Exception: same = False
                if not same: continue
            assert (w.act(x) or "") == (x["error"] or ""), (row["task"], row["case"], x)
            x["state"] = ah.snapshot(w)
    assert [[n, bool(c(w))] for n, c in task["goals"]] == [list(p) for p in row["points"]], (row["task"], row["case"], "ends differently")
    return row

def beside(x, before, people):
    """Where the robot stands for a step: at a person, or at the furniture where the thing was."""
    k, t = x["action"], x.get("target", "")
    who = t.split(" > ")[0] if k in ("give", "say", "ask") else None
    if k == "pick": return (None, before.get(t)) if before.get(t) in people else (before.get(t), None)
    if k in ("open", "close"): return t, None
    if k == "fold": return "laundry table", None
    if k == "pour": return "dinner table", None
    return None, who

def arena():
    """The RoboCup@Home runs: every try's score, and the first try step by step."""
    jobs = [(k, i) for k, (_, n) in ah.MAKE.items() for i in range(n)]
    tasks = []
    for k, i in jobs:
        t = ah.MAKE[k][0](i)
        w = t["world"]
        tasks.append(dict(k=t["kind"], u=t["request"], j=ja.REQUESTS[len(tasks)], i={n: [p["name"], p["pose"], p["gesture"], p["wearing"]] for n, p in w.people.items()}, f=[[r, f] for r, f in w.furniture.items()], r=w.room, o=dict(w.things), p={n: [p["room"], p["at"]] for n, p in w.people.items()}, c=sorted(w.closed)))
    out = []
    for path in sorted(glob.glob(os.path.join(HERE, "results", "athome", "*.json"))):
        name = os.path.basename(path)[:-5]
        if name not in NAMES: continue
        marks, plays = [[] for _ in jobs], [None] * len(jobs)
        for row in json.load(open(path))["rows"]:
            if not any("state" in x for one in row["rounds"] for x in one["steps"]): acted_out(row)
            n = jobs.index((row["task"], row["case"]))
            marks[n].append(round(row["share"], 2))
            if row["seed"]: continue
            steps, start = [], tasks[n]
            before = dict(start["o"])
            for q, one in enumerate(row["rounds"]):
                for x in one["steps"]:
                    s = x.get("state")
                    at, who = beside(x, before, start["p"])
                    if s: before = s["things"]
                    s = s and dict(r=s["room"], a=at or s["at"], h=s["hand"], **({"w": who} if who else {}), o={a: b for a, b in s["things"].items() if start["o"].get(a) != b}, p={a: b for a, b in s["people"].items() if start["p"].get(a) != b}, c=s["closed"])
                    steps.append(dict(k=x["action"], t=x.get("target", ""), x=x.get("text", ""), q=q, **({"s": s} if s else {}), **({"e": x["error"]} if x["error"] else {}), **({"auto": 1} if x.get("auto") else {})))
            plays[n] = dict(steps=steps, whys=[x["why"] for x in row["rounds"]], points=row["points"], ok=row["ok"])
        out.append(dict(name=NAMES[name], gb=GB.get(name, "?"), marks=marks, plays=plays))
    average = lambda m: sum(map(sum, m["marks"])) / max(1, sum(map(len, m["marks"])))
    said = {x["x"] for m in out for p in m["plays"] if p for x in p["steps"] if x["x"]}
    return dict(tasks=tasks, words=ja.WORDS, said={k: v for k, v in ja.known().items() if k in said}, models=sorted(out, key=average, reverse=True))

data = dict(arena=arena(), cases=cases, start=rs.W0["obj"], people=rs.W0["people"], models=models, first=9, order=[*LATER.values(), *PHONE.values()])
page = open(os.path.join(HERE, "template.html")).read()
page = page.replace("/*DATA*/null", json.dumps(data, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c"))
open(os.path.join(HERE, "viewer.html"), "w").write(page)
print(f"viewer.html: {len(models)} models, {len(page) // 1024} KB")
