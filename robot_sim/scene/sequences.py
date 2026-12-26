"""Walks through the home as picture sequences with the truth of every frame: rooms are entered, looked at closely, and things appear or vanish between visits.

    python3 scene/sequences.py OUT_DIR [SEQUENCES]     writes jobs-*.json for render.py and truth.json
"""
import json, os, random, sys
ROOMS = {"リビング": 3, "キッチン": 4, "玄関": 3, "寝室": 3}
SMALL = ["コップ", "新聞", "薬", "リモコン", "赤いタオル", "青いタオル", "りんご"]
def sequence(k):
    R = random.Random(k); at = {n: R.choice(list(ROOMS)) for n in SMALL}; at["段ボール箱"] = R.choice(["玄関", "寝室", "リビング"]); at["水のペットボトル"] = "冷蔵庫" if R.random() < .7 else R.choice(["キッチン", "リビング"])
    frames, places = [], {r: R.randrange(10**6) for r in ROOMS}
    def shoot(room, view, opened=False, note=""):
        things = [n for n in at if at[n] == room]
        frames.append(dict(out=f"s{k:02d}_{len(frames)}.jpg", room=room, view=view, things=things, fridge_open=opened, inside=[n for n in at if at[n] == "冷蔵庫"] if opened else [], seed=places[room], note=note))
    order = list(ROOMS); R.shuffle(order); a, b = order[:2]
    shoot(a, "door"); shoot(a, "near")
    if a == "キッチン": shoot(a, "near", True, "冷蔵庫を開けた")
    shoot(b, "door"); shoot(b, "near")
    # Someone moves things while the robot is away; it looks again.
    here = [n for n in SMALL if at[n] == a]; new = [n for n in SMALL if at[n] not in (a, b)]
    if here and R.random() < .7: at[R.choice(here)] = "よそ"
    if new and R.random() < .8: at[R.choice(new)] = a
    shoot(a, "near", False, "戻ってきた")
    return frames
if __name__ == "__main__":
    out, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 12
    os.makedirs(out, exist_ok=True); S = [sequence(k) for k in range(n)]
    json.dump(S, open(f"{out}/truth.json", "w"), ensure_ascii=False)
    J = [dict(f, out=os.path.abspath(f"{out}/{f['out']}"), gpu=False, samples=24, size=[800, 600]) for s in S for f in s]
    for i in range(4): json.dump(J[i::4], open(f"{out}/jobs-{i}.json", "w"), ensure_ascii=False)
    print(len(J), "枚")
