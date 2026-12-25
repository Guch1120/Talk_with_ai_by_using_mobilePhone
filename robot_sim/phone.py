"""Scores the planner that runs inside the iPhone app with the tasks of planner.py. The home is simulated in the app too.

    iproxy 8765:8765 &                               (USB)
    python3 phone.py NAME http://127.0.0.1:8765 [SEEDS] [SETS]
    python3 phone.py NAME ./planner_test:PORT ...    the same Swift code on Linux with a llama-server
"""
import json, os, statistics, subprocess, sys, time, urllib.request
import planner as pl

def request(key, task, seed):
    history, text, truth, told, _, _ = task
    return dict(request=text, conversation=[list(x) for x in history], told=told, seed=seed, world=dict(
        things=[[n, at] for n, at in truth["obj"].items()], people=truth["people"], slips=sorted(truth.get("slip", ())),
        drops=sorted(truth.get("drop", ())), stuck_fridge=truth.get("stuck", 0), blocked_rooms=sorted(truth.get("blocked", ()))))

def score(key, task, seed, out):
    goal, right_to_ask, end = task[4], task[5], out["end"]
    w = dict(obj={n: at for n, at in end["things"]}, people=end["people"], robot=end["room"], hand=end["holding"] or None,
             open={"冷蔵庫"} if end["fridge_open"] else set())
    log = [tuple(e) for e in end["events"]]
    met = bool(goal(w, log))
    # A question that only the user can answer is the right end; the app goes on with the user's answer.
    if right_to_ask and any(e[0] == "ask" for e in log):
        first = log[:[e[0] for e in log].index("ask") + 1]
        met = met or bool(goal(dict(w, obj=task[2]["obj"]), first))
        out["finished"] = True
    return dict(set=key[0], case=key[1], seed=seed, ok=met and out["finished"], met=met, stopped=out["finished"], seconds=out["seconds"],
                rounds=[dict(plan=[dict(action=x["action"], target=x["target"], text=x["text"]) for x in r["steps"]], lines=r["plan"], why=f"{r['reason']} / 判断: {r['judgement']}",
                             tokens=r["output_tokens"], prompt=r["prompt_tokens"], cached=r["cached_tokens"], ms=round(r["prompt_ms"] + r["generate_ms"]),
                             prompt_ms=r["prompt_ms"], generate_ms=r["generate_ms"], steps=r["steps"], error=r["error"] or None) for r in out["rounds"]])

def main(name, where, seeds=1, sets=None):
    T = pl.tasks()
    jobs = [(k, sd) for k in T for sd in range(seeds) if not sets or k[0] in sets.split(",")]
    lines = [json.dumps(request(k, T[k], sd), ensure_ascii=False) for k, sd in jobs]
    folder = os.path.join(pl.HERE, "results", "phone")
    os.makedirs(folder, exist_ok=True)
    rows = []
    def save(): json.dump(dict(model=name, rows=rows), open(os.path.join(folder, name + ".json"), "w"), ensure_ascii=False)
    if where.startswith("http"):
        for (k, sd), text in zip(jobs, lines):
            r = urllib.request.Request(where + "/api/robot/run", text.encode(), {"Content-Type": "application/json"})
            out = json.load(urllib.request.urlopen(r, timeout=600))
            if "rounds" not in out: sys.exit(f"iPhone: {out}")
            rows.append(score(k, T[k], sd, out))
            r = rows[-1]
            print(f"{'○' if r['ok'] else '×'} {r['seconds']:5.1f}秒 {len(r['rounds'])}回 {T[k][1][:30]}", flush=True)
            save()
    else:
        program, port = where.rsplit(":", 1)
        done = subprocess.run([program, port], input="\n".join(lines) + "\n", capture_output=True, text=True, check=True)
        rows += [score(k, T[k], sd, json.loads(x)) for (k, sd), x in zip(jobs, done.stdout.splitlines())]
        save()
    pl.show(name, rows, T)
    each = [x for r in rows for x in r["rounds"]]
    if any(x["ms"] for x in each):
        mid = lambda v: statistics.median(v)
        print(f"計画1回の中央値 {mid([x['ms'] for x in each]) / 1000:.1f}秒（最初の1回 {mid([r['rounds'][0]['ms'] for r in rows]) / 1000:.1f}秒） "
              f"入力 {sum(x['prompt'] - x['cached'] for x in each) / sum(x['prompt_ms'] for x in each) * 1000:.0f}トークン/秒 出力 {sum(x['tokens'] for x in each) / sum(x['generate_ms'] for x in each) * 1000:.1f}トークン/秒")

if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 1, sys.argv[4] if len(sys.argv) > 4 else None)
