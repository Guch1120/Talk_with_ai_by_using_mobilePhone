"""From pictures to plans: the robot gets no list of things, only pictures drawn from the state of the simulated home.

Every time something changed in front of the robot, a picture is drawn, the model says which things are in it, and that goes
into the notes ("今の状況") from which planner.py plans. Old pictures are never looked at again: the notes are the memory.
A grasp that fails because nothing is there corrects the notes. People come from the simulator, there are no people in the pictures yet.

    python3 scene/eyes.py NAME EYE_PORT PLAN_PORT [SEEDS]      asks for things in homes the robot knows nothing about
"""
import copy, json, os, subprocess, sys, threading, time
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path[:0] = [HERE, os.path.dirname(HERE)]
import look, planner, recovery as rc, robot_sim as rs, unknown as un
BLENDER = os.environ.get("BLENDER", os.path.expanduser("~/Downloads/blender-5.2.2-linux-x64/blender"))
OUT = os.path.join(HERE, "out", "eyes"); SMALL = [t for t in look.THINGS if t != "段ボール箱"]
class Camera:
    def __init__(self, gpu=True):
        os.makedirs(OUT, exist_ok=True); self.lock, self.gpu, self.drawn = threading.Lock(), gpu, 0
        self.log = open(f"{OUT}/blender.log", "w")
        self.p = subprocess.Popen([BLENDER, "-b", "-t", "6", f"{HERE}/out/home/home.blend", "-P", f"{HERE}/home.py", "--", "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log, text=True)
    def shoot(self, room, view, things, inside, opened, seed):
        name = "-".join([room, view, "開" if opened else "閉", str(seed), *sorted(things), "中", *sorted(inside)]); path = f"{OUT}/{name}.jpg"
        with self.lock:
            if not os.path.exists(path):
                self.p.stdin.write(json.dumps(dict(out=path, room=room, view=view, things=sorted(things), inside=sorted(inside), fridge_open=opened, seed=seed, gpu=self.gpu, samples=40, size=[800, 600])) + "\n"); self.p.stdin.flush()
                while True:
                    t = self.p.stdout.readline()
                    if not t: raise RuntimeError("Blender stopped, see " + self.log.name)
                    if t.startswith("DRAWN"): break
                self.drawn += 1
        return path
class Eyes:
    def __init__(self, port, camera): self.port, self.camera, self.known, self.stats = port, camera, {}, dict(pictures=0, seconds=0., hit=0, there=0, wrong=0)
    def see(self, path, things, truth):
        if path not in self.known:
            text, sec, *_ = look.checklist(self.port, path, things); got = set(look.items(text, "ある:")); self.known[path] = got
            s = self.stats; s["pictures"] += 1; s["seconds"] += sec; s["hit"] += len(got & truth); s["there"] += len(truth); s["wrong"] += len(got - truth)
        return self.known[path]
    def look(self, w, seed):
        """What the pictures of the place where the robot is show: (in the room, in the fridge)."""
        r = w["robot"]; here = {n for n, at in w["obj"].items() if at == r and n in look.THINGS}; opened = r == rs.K and bool(w["open"])
        inside = {n for n, at in w["obj"].items() if at == "冷蔵庫"} if opened else set()
        room = self.see(self.camera.shoot(r, "near", here, set(), False, seed), SMALL, here - {"段ボール箱"}) | self.see(self.camera.shoot(r, "door", here, set(), False, seed), ["段ボール箱"], here & {"段ボール箱"})
        return room, self.see(self.camera.shoot(r, "near", here, inside, True, seed), SMALL, inside) - room if opened else set()
EYES, SEED = None, threading.local()
class SeeingBelief(planner.Belief):
    def __init__(self, w, told): self.denied = {}; super().__init__(w, told)
    def deny(self, thing, room): self.denied.setdefault(room, set()).add(thing)
    def look(self, w):
        room, fridge = EYES.look(w, getattr(SEED, "value", 0)); r = w["robot"]; v = dict(w, obj=dict(w["obj"]))
        for n, at in w["obj"].items():
            if at == "手" or at in w["people"]: continue
            if n in room and n not in self.denied.get(r, ()): v["obj"][n] = r
            elif n in fridge and n not in self.denied.get("冷蔵庫", ()): v["obj"][n] = "冷蔵庫"
            elif at == r or at == "冷蔵庫" and r == rs.K and w["open"]: v["obj"][n] = "見えない"
        return super().look(v)
def tasks():
    """Things to fetch or move in the homes of unknown.py, which the robot has never seen."""
    return {k: t for k, t in planner.tasks().items() if k[0] == "odd"}
def main(name, eye, plan, seeds=1):
    global EYES
    camera = Camera(); EYES = Eyes(eye, camera); act = rc.act; planner.Belief = SeeingBelief; T = tasks(); beliefs = threading.local()
    start = SeeingBelief.__init__
    def begin(self, w, told): beliefs.now = self; start(self, w, told)
    SeeingBelief.__init__ = begin
    def careful(w, log, a):
        at, held = w["obj"].get(a.get("target")), w["hand"]; error = act(w, log, a); b = beliefs.now
        if held and not w["hand"]: b.denied.get(w["robot"], set()).discard(held)  # it was just put down here
        if error and a["action"] == "pick" and at != b.obj.get(a["target"]) and b.obj.get(a["target"]): b.deny(a["target"], b.obj[a["target"]])
        return error
    rc.act = careful
    def run(job):
        k, sd = job; SEED.value = k[1] * 7 + sd; t = time.time(); r = planner.episode(T[k], planner.model(plan, sd)); return dict(set=k[0], case=k[1], seed=sd, seconds=time.time() - t, **r)
    jobs = [(k, sd) for k in T for sd in range(seeds)]
    with ThreadPoolExecutor(4) as pool: rows = list(pool.map(run, jobs))
    s = EYES.stats; json.dump(dict(model=name, eyes=s, rows=rows), open(f"{OUT}/{name}.json", "w"), ensure_ascii=False)
    print(f"目: {s['pictures']}枚 1枚{s['seconds'] / s['pictures']:.2f}秒 見つけた{s['hit']}/{s['there']} 間違い{s['wrong']} 描いた{camera.drawn}枚"); planner.show(name, rows, T); camera.p.terminate()
if __name__ == "__main__": main(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 1)
