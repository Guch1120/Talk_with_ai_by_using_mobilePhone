"""Builds viewer.html from template.html and results/*.json. The plans are executed here, so the page only replays them."""
import glob, json, os
import planner as pl
import recovery as rc
import robot_sim as rs
import unknown as un
HERE = os.path.dirname(os.path.abspath(__file__))
WHY = {"move": "その部屋はない", "open": "同じ部屋にいない、または開けられない", "close": "同じ部屋にいない、または閉められない",
       "pick": "同じ部屋にない、手がふさがっている、重すぎる、または存在しない", "put": "何も持っていないか、違う部屋にいる",
       "give": "何も持っていないか、相手が同じ部屋にいない", "say": "相手が同じ部屋にいない", "ask": "ユーザーが同じ部屋にいない"}

GB = {"E2B": 3.35, "E4B": 5.15, "E4B-4.2GB": 4.22, "12B-QAT4": 6.72, "12B-IQ4": 6.38, "12B-Q3KM": 5.69, "12B-IQ3": 4.64,
      "12B-IQ2": 4.21, "Qwen4B": 2.74, "Qwen9B": 5.68}
NAMES = {"E4B-4.2GB": "E4B 軽い版", "12B-QAT4": "12B 4bit QAT", "12B-IQ4": "12B 4bit IQ4", "12B-Q3KM": "12B 3bit Q3KM", "12B-IQ3": "12B 3bit IQ3",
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

CASES = len(rc.TASKS) + len(pl.HELD)
PLACE = {"known": (5, 0), "surprise": (5, rc.FIRST), "held": (5, len(rc.TASKS)), "usual": (6, 0), "odd": (7, 0)}

models = []
for path in sorted(glob.glob(os.path.join(HERE, "results", "*.json"))):
    data = json.load(open(path))
    marks = [[[] for _ in range(CASES)] for _ in range(8)]
    plans = [[None] * 8 for _ in range(CASES)]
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
            mode, shift = PLACE[row["set"]]
            case = row["case"] + shift
            marks[mode][case].append(2 if row["ok"] else 0)
            if row["ok"]: walk.setdefault(mode, []).append((sum(len(x["steps"]) for x in row["rounds"]), len(row["rounds"])))
            if row["seed"] == 0: plans[case][mode] = recovered(row, T[row["set"], row["case"]][2])
    walk = {m: [round(sum(x[i] for x in v) / len(v), 1) for i in (0, 1)] for m, v in walk.items()}
    name = data["model"]
    models.append(dict(name=NAMES.get(name, name), gb=GB.get(name, "?"), marks=marks, plans=plans, speed=speed, walk=walk))
models.sort(key=lambda m: -sum(v > 0 for k in ((5, 6, 7) if any(m["marks"][5]) else (1,)) for c in m["marks"][k] for v in c) - 1000 * any(m["marks"][5]))
cases = [dict(k=c[0], h=c[1], u=c[2]) for c in rs.C] + [dict(k=x[0], h=[], u=x[1], s=1) for x in rc.SURPRISES + pl.HELD]
data = dict(cases=cases, start=rs.W0["obj"], people=rs.W0["people"], models=models, first=9)
page = open(os.path.join(HERE, "template.html")).read()
page = page.replace("/*DATA*/null", json.dumps(data, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c"))
open(os.path.join(HERE, "viewer.html"), "w").write(page)
print(f"viewer.html: {len(models)} models, {len(page) // 1024} KB")
