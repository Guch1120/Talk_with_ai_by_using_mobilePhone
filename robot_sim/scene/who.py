"""Who is it? Telling people apart by face, clothes and hair together, on the pictures of crowd.py.

    python3 scene/who.py OUT_DIR [today]     # today: the robot also remembers how those it has met today look now

Members introduced themselves once (four pictures each). For everybody in a later picture every cue says how much it speaks for "the same person" (a log
likelihood ratio, learned on other families). A cue that cannot be seen says nothing. All people of a picture are explained together, because nobody can be in
two places. The answer is a probability per name, or "unknown"; below a limit the robot asks instead of guessing.
Where people stand comes from the drawing program, faces are found by YuNet and compared by SFace.
"""
import glob, itertools, json, math, os, sys
import cv2, numpy as np
HERE = os.path.dirname(os.path.abspath(__file__)); KIT = f"{HERE}/assets/face"
FIND, FACE = cv2.FaceDetectorYN.create(f"{KIT}/face_detection_yunet_2023mar.onnx", "", (800, 600), .6), cv2.FaceRecognizerSF.create(f"{KIT}/face_recognition_sface_2021dec.onnx", "")
def colours(img, x0, y0, x1, y1):
    """A colour histogram of a part of the picture, with little weight on brightness."""
    p = img[max(0, int(y0)):int(y1), max(0, int(x0)):int(x1)]
    if p.shape[0] < 6 or p.shape[1] < 6: return None
    lab = cv2.cvtColor(p, cv2.COLOR_BGR2LAB); h = cv2.calcHist([lab], [0, 1, 2], None, [6, 16, 16], [0, 256, 70, 186, 70, 186]).ravel()
    for a in (h,): a /= a.sum() + 1e-9
    h = cv2.GaussianBlur(h.reshape(6, 16, 16).transpose(1, 2, 0), (3, 3), .7).transpose(2, 0, 1); h = h + .5 * np.roll(h, 1, 0) + .5 * np.roll(h, -1, 0); return np.sqrt(h.ravel() / h.sum())
def look(img, people):
    """What can be seen of everybody: {face, size, top, legs, hair}."""
    _, faces = FIND.detect(img); faces = [] if faces is None else list(faces); out = []
    for i, p in enumerate(people):
        x0, y0, x1, y1, far = p["box"]; w, scale = x1 - x0, 476 / 800 * 800 / max(far, .3)  # pixels per metre: the camera sees 68 degrees
        head = [f for f in faces if x0 - 5 < f[0] + f[2] / 2 < x1 + 5 and y0 - 20 < f[1] + f[3] / 2 < y0 + .42 * scale]
        # a face in front of somebody else belongs to the nearer one
        head = [f for f in head if not any(q is not p and q["box"][4] < far and q["box"][0] < f[0] + f[2] / 2 < q["box"][2] and q["box"][1] - 5 < f[1] + f[3] / 2 < q["box"][1] + .42 * 476 / q["box"][4] for q in people)]
        cut = dict(l=x0 <= 2, r=x1 >= 798); mid = (x0 + x1) / 2; top = y0 if y0 > 2 else None
        # nearer people hide a part of the body
        hidden = any(q is not p and q["box"][4] < far and min(q["box"][2], x1) - max(q["box"][0], x0) > .45 * w for q in people)
        row = dict(face=None, size=0., turn=None, top=None, legs=None, hair=None)
        if head:
            f = max(head, key=lambda f: f[2] * f[3]); row["face"] = FACE.feature(FACE.alignCrop(img, f)).ravel(); row["face"] /= np.linalg.norm(row["face"]); row["size"] = float(f[2]); e = f[4:14].reshape(5, 2); row["turn"] = float(abs((e[2][0] - (e[0][0] + e[1][0]) / 2) / (abs(e[1][0] - e[0][0]) + 1e-3)))
        if top is None and head: y0 = top = f[1] - .35 * f[3]   # the hair is above the picture, the face shows where the body is
        if not hidden and w > 25 and top is not None:
            row["top"] = colours(img, mid - .2 * w, y0 + .42 * scale, mid + .2 * w, y0 + .72 * scale); row["hair"] = colours(img, mid - .055 * scale, y0 + .015 * scale, mid + .055 * scale, y0 + .06 * scale)
            if y0 + 1.15 * scale < 600: row["legs"] = colours(img, mid - .2 * w, y0 + 1.0 * scale, mid + .2 * w, min(598, y0 + 1.25 * scale))
        out.append(row)
    return out
CUES = ("face", "top", "legs", "hair")
def compare(a, known):
    """How alike, per cue, to the pictures of the introduction."""
    out = {}
    for c in CUES:
        v = [float(a[c] @ k[c]) for k in known if a[c] is not None and k[c] is not None]
        if v: out[c] = max(v) if c != "face" else float(np.mean(sorted(v)[-2:]))
    return out
def grade(row, cue): return "all" if cue != "face" else "small" if row["size"] < 34 else "turned" if row["turn"] > .45 else "good"
class Scale:
    """From likeness to evidence, learned on people who are not in the test: how often the same person looks this alike, against how often others do.
    Both are smoothed counts. The ratio may only rise with likeness."""
    def __init__(self, pairs):
        self.f = {}; grid = np.linspace(-.2, 1, 121)
        for k in {p[0] for p in pairs}:
            x = np.array([p[1] for p in pairs if p[0] == k]); y = np.array([p[2] for p in pairs if p[0] == k], bool)
            if y.sum() < 5 or (~y).sum() < 5: continue
            dens = []
            for v in (x[y], x[~y]):
                h = max(.02, 1.06 * v.std() * len(v) ** -.2); d = np.exp(-.5 * ((grid[:, None] - v[None]) / h) ** 2).sum(1) / h / 2.507 / len(v); dens.append(d + .5 / len(v))
            ratio = np.log(dens[0] / dens[1]); mass = (dens[0] + dens[1]) / 2; self.f[k] = (grid, np.clip(rising(ratio, mass), -4, 4))
    def __call__(self, key, x): return float(np.interp(x, *self.f[key])) if key in self.f else 0.
def rising(v, w):
    """Closest curve that never falls (pool adjacent violators)."""
    out = []
    for a, b in zip(v, w):
        out.append([a, b, 1])
        while len(out) > 1 and out[-2][0] > out[-1][0]: c, d = out.pop(), out.pop(); out.append([(c[0] * c[1] + d[0] * d[1]) / (c[1] + d[1]), c[1] + d[1], c[2] + d[2]])
    return np.array([a for a, _, n in out for _ in range(n)])
def decide(evidence, joint=True, stranger=.12):
    """evidence: one {name: log ratio} per person. -> one {name or None: probability} per person."""
    names = [*evidence[0]]; prior = {None: math.log(stranger), **{n: math.log((1 - stranger) / len(names)) for n in names}}
    if not joint: return [soft({k: prior[k] + (e[k] if k else 0) for k in prior}) for e in evidence]
    total, out = {}, [dict.fromkeys(prior, 0.) for _ in evidence]
    for pick in itertools.product(prior, repeat=len(evidence)):
        got = [n for n in pick if n]
        if len(set(got)) == len(got): total[pick] = sum(prior[n] + (e[n] if n else 0) for n, e in zip(pick, evidence))
    for pick, p in soft(total).items():
        for i, n in enumerate(pick): out[i][n] += p
    return out
def soft(d): top = max(d.values()); e = {k: math.exp(v - top) for k, v in d.items()}; s = sum(e.values()); return {k: v / s for k, v in e.items()}
def load(folder):
    T = [t for f in sorted(glob.glob(f"{folder}/truth*.json")) for t in json.load(open(f))]
    for t in T: t["seen"] = look(cv2.imread(f"{folder}/{t['file']}"), t["people"])
    return T
def visible(p): x0, y0, x1, y1, _ = p["box"]; return x1 - x0 > 45 and y1 - y0 > 90
def main(folder):
    T = load(folder); known, homes = {}, sorted({t["family"] for t in T}); fams = {k: [t for t in T if t["family"] == k and t["kind"] == "scene"] for k in homes}
    for t in T:
        if t["kind"] == "enrol": known.setdefault(t["family"], {}).setdefault(t["people"][0]["who"], []).append(t["seen"][0])
    like = {id(s): {n: compare(s, k) for n, k in known[t["family"]].items()} for t in T if t["kind"] == "scene" for s in t["seen"]}
    pairs = {k: [((c, grade(s, c)), x, n == p["who"]) for t in fams[k] for p, s in zip(t["people"], t["seen"]) for n, e in like[id(s)].items() for c, x in e.items()] for k in homes}
    scales = {k: Scale([p for j in homes if j != k for p in pairs[j]]) for k in homes}  # every family is judged by what the others taught
    def run(cues, joint):
        rows = []
        for t in (t for k in homes for t in fams[k]):
            home, scale = known[t["family"]], scales[t["family"]]; ev = [{n: sum(scale((c, grade(s, c)), x) for c, x in e.items() if c in cues) for n, e in like[id(s)].items()} for s in t["seen"]]
            for p, s, q in zip(t["people"], t["seen"], decide(ev, joint)):
                if not visible(p): continue
                best = max(q, key=q.get); rows.append(dict(file=t["file"], who=p["who"], right=p["who"] if p["who"] in home else None, best=best, p=q[best], face=s["face"] is not None, changed=p["wear"] == 1, yaw=p["yaw"], odds={str(k): round(v, 3) for k, v in q.items()}))
        return rows
    def show(name, R, limit=.9):
        sure = [r for r in R if r["p"] >= limit]; good = sum(r["best"] == r["right"] for r in sure); wrong = [r for r in sure if r["best"] != r["right"]]
        print(f"{name}: 有力な答え {sum(r['best'] == r['right'] for r in R)}/{len(R)} | {limit:.0%}以上で言い切る {len(sure)}、正しい{good} 別人の名前{sum(r['best'] is not None for r in wrong)} 知らない人扱い{sum(r['best'] is None for r in wrong)} | 確かめる {len(R) - len(sure)}")
    result = {}
    for name, cues, joint in (("顔だけ", ("face",), False), ("服だけ", ("top", "legs"), False), ("顔+服", ("face", "top", "legs"), False), ("顔+服+髪", CUES, False), ("顔+服+髪、全員まとめて", CUES, True)): result[name] = run(cues, joint); show(name, result[name])
    R = result["顔+服+髪、全員まとめて"]
    for name, keep in (("顔が見えた", lambda r: r["face"]), ("顔が見えない", lambda r: not r["face"]), ("服が同じ", lambda r: not r["changed"]), ("着替えた", lambda r: r["changed"]), ("似た2人", lambda r: r["right"] and r["who"][-1] in "ab"), ("同じ服の2人", lambda r: r["right"] and r["who"][-1] in "cd" and not r["changed"]), ("知らない人", lambda r: not r["right"])): show("  " + name, [r for r in R if keep(r)])
    for l in (.5, .7, .8, .95, .98): show("  基準を変えると", R, l)
    bins = [(a, a + .1) for a in (.4, .5, .6, .7, .8, .9)]; print("  言った確率と実際", [(f"{a:.1f}-", f"{sum(r['best'] == r['right'] for r in Q)}/{len(Q)}") for a, b in bins for Q in [[r for r in R if a <= r["p"] < b + (.01 if b > .99 else 0)]]])
    json.dump(result, open(f"{folder}/who.json", "w"), ensure_ascii=False)
def today(folder):
    """The robot remembers whom it has already identified today: how they look now (clothes, hair, face) joins what it knows from the introduction.
    For every set of members identified so far (subsets of a, b, c) -> the same rows as main, written to who_today.json. Another picture in the same clothes
    stands for the earlier meeting. The scales for "looks like today" are learned on the other families."""
    T = load(folder); homes = sorted({t["family"] for t in T}); known = {}; fams = {k: [t for t in T if t["family"] == k and t["kind"] == "scene"] for k in homes}
    for t in T:
        if t["kind"] == "enrol": known.setdefault(t["family"], {}).setdefault(t["people"][0]["who"], []).append(t["seen"][0])
    shown = {}  # (who, wear) -> pictures of that day in which the body can be seen
    for k in homes:
        for t in fams[k]:
            for p, s in zip(t["people"], t["seen"]):
                if visible(p) and s["top"] is not None: shown.setdefault((p["who"], p["wear"]), []).append((t["file"], s))
    rng = np.random.default_rng(0); pairs, base, now = {k: [] for k in homes}, {k: [] for k in homes}, {}
    for k in homes:
        for t in fams[k]:
            # one day: everybody wears what they wear in this picture; those not in it, one of their two sets
            wear = {p["who"]: p["wear"] for p in t["people"]}; day = {n: wear.get(n, int(rng.random() < .3)) for n in known[k]}
            for n in known[k]:
                L = [s for f, s in shown.get((n, day[n]), []) if f != t["file"]]
                if L: now[t["file"], n] = L[rng.integers(len(L))]
            for p, s in zip(t["people"], t["seen"]):
                for n in known[k]:
                    base[k] += [((c, grade(s, c)), x, n == p["who"]) for c, x in compare(s, known[k][n]).items()]
                    if (t["file"], n) in now: pairs[k] += [((c, "today"), x, n == p["who"]) for c, x in compare(s, [now[t["file"], n]]).items()]
    out = {}
    for met in ("", "a", "b", "c", "ab", "ac", "bc", "abc"):
        rows = []
        for k in homes:
            scale, fresh = Scale([p for j in homes if j != k for p in base[j]]), Scale([p for j in homes if j != k for p in pairs[j]])
            for t in fams[k]:
                ev = []
                for s in t["seen"]:
                    e = {}
                    for n, g in known[k].items():
                        old, new = compare(s, g), compare(s, [now[t["file"], n]]) if n[-1] in met and (t["file"], n) in now else {}
                        # today's clothes say more than those of the introduction; the face counts once, by the better of the two
                        e[n] = sum(max(fresh((c, "today"), new[c]), scale((c, grade(s, c)), old[c]) if c in old else -9) if c == "face" and c in new else fresh((c, "today"), new[c]) if c in new else scale((c, grade(s, c)), x) for c, x in {**old, **new}.items())
                    ev.append(e)
                for p, q in zip(t["people"], decide(ev, True)):
                    if visible(p): best = max(q, key=q.get); rows.append(dict(file=t["file"], who=p["who"], right=p["who"] if p["who"] in known[k] else None, best=best, p=q[best], changed=p["wear"] == 1, odds={str(n): round(v, 3) for n, v in q.items()}))
        out[met] = rows
        for name, keep in (("会った人", lambda r: r["who"][-1] in met and r["right"]), ("まだの人", lambda r: r["right"] and r["who"][-1] not in met), ("知らない人", lambda r: not r["right"])):
            R = [r for r in rows if keep(r)]
            if R and met in ("", "a", "ab", "abc"): print(f"確かめ済み[{met}] {name}: 有力な答え {sum(r['best'] == r['right'] for r in R)}/{len(R)}", " ".join(f"{l:.0%}以上 {sum(r['p'] >= l for r in R)}人・間違い{sum(r['p'] >= l and r['best'] != r['right'] for r in R)}" for l in (.8, .9, .95)))
    json.dump(out, open(f"{folder}/who_today.json", "w"), ensure_ascii=False)
def deliver(rows, sure, maybe=.08):
    """"Give it to N", asked for every member in every picture. Above `sure` the robot hands it over, below it asks "are you N?" (people answer truthfully),
    the likeliest first, and it does not ask those who are hardly N. -> how often it was right, wrong, missed N, and how many questions."""
    pictures = {}
    for r in rows: pictures.setdefault(r["file"], []).append(r)
    n = dict(handed=0, wrong=0, missed=0, absent=0, asked=0, there=0, away=0)
    for R in pictures.values():
        for name in (k for k in R[0]["odds"] if k != "None"):
            here = any(r["right"] == name for r in R); n["there" if here else "away"] += 1; done = False
            for r in sorted(R, key=lambda r: -r["odds"][name]):
                if r["odds"][name] >= sure: done = True; n["handed" if r["right"] == name else "wrong"] += 1; break
                if r["odds"][name] < maybe: break
                n["asked"] += 1
                if r["right"] == name: done = True; n["handed"] += 1; break
            if not done: n["missed" if here else "absent"] += 1
    return n
def report(folder):
    D = json.load(open(f"{folder}/who.json"))
    for way in ("顔だけ", "顔+服+髪、全員まとめて"):
        for sure in (.5, .8, .9, .95, 1.01):
            n = deliver(D[way], sure); print(f"{way} 確認なしで渡す基準{min(sure, 1):.0%}: いる{n['there']}件中 渡せた{n['handed']} 見逃し{n['missed']} | 別人に渡した{n['wrong']} | 質問{n['asked']}回（1件あたり{n['asked'] / (n['there'] + n['away']):.2f}） いない{n['away']}件")
if __name__ == "__main__":
    if sys.argv[2:] == ["today"]: today(sys.argv[1])
    else: main(sys.argv[1]); report(sys.argv[1])
