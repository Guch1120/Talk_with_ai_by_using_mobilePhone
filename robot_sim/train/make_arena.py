"""RoboCup@Home examples: a bigger model solves new tasks and only fully solved ones are kept.

    python3 train/make_arena.py PORT OUT.json [GPSR] [OTHERS]     how many new tasks of each kind (seeds from 100 on; the tests use 0-29)
"""
import json, os, sys
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import athome as ah

def main(port, out, gpsr=240, others=14):
    used = {ah.gpsr(i)["request"] for i in range(30)}
    jobs = [("gpsr", i) for i in range(100, 100 + gpsr)] + [(k, i) for k in ah.MAKE if k != "gpsr" for i in range(100, 100 + others)]
    def one(j):
        try:
            task, rows = ah.MAKE[j[0]][0](j[1]), []
            if j[0] == "gpsr" and task["request"] in used: return j, None, []
            think = ah.server(port, j[1])
            def record(system, user, rules):
                got = think(system, user, rules)
                rows.append(dict(system=system, prompt=user, answer=got[0], kind=j[0], episode=f"{j[0]}{j[1]}", round=len(rows)))
                return got
            r = ah.run(task, record)
            return j, r["ok"] and r["finished"], rows
        except Exception as e: return j, repr(e)[:80], []
    keep, score, wrong = [], {}, []
    with ThreadPoolExecutor(12) as pool:
        for j, ok, rows in pool.map(one, jobs):
            s = score.setdefault(j[0], [0, 0]); s[1] += 1
            if ok is True: s[0] += 1; keep += rows
            elif ok: wrong.append((j, ok))
            json.dump(keep, open(out, "w"), ensure_ascii=False)  # long runs can be stopped at any time
    json.dump(keep, open(out, "w"), ensure_ascii=False)
    print(score, len(keep), "例", wrong[:5])
main(sys.argv[1], sys.argv[2], *map(int, sys.argv[3:]))
