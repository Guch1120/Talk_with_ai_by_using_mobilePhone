"""Pictures for telling people apart: invented families in the home, seen as the robot sees them.

    BLENDER_USER_RESOURCES=... blender -b out/home/home.blend -P scene/crowd.py -- OUT_DIR [FAMILIES] [SCENES] [PART OF_PARTS]

Every family has four members who introduce themselves ("enrol") and then many scenes. Made hard on purpose: the second member looks like the
first (same hair, nearly the same face), the fourth wears the same clothes as the third, people change clothes, turn away, stand far off or in
front of each other, and strangers visit. truth.json says who is where; the tests never see the names in it.
"""
import json, math, os, random, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bpy, home, people, render as r
from bpy_extras.object_utils import world_to_camera_view
from mathutils import Matrix, Vector
C, D = bpy.context, bpy.data
HAIR = {0: ["bob02", "toigo_curled_under_bob_with_bangs", "toigo_blunt_bob", "toigo_inverted_bob", "ponytail01", "long01", "toigo_curled_under_bob", "culturalibre_hair_01"], 1: ["short01", "short02", "short03", "short04", "culturalibre_hair_05", "culturalibre_hair_02"]}
TOPS = {0: ["toigo_fisherman_sweater", "toigo_basic_tucked_t-shirt"], 1: ["toigo_fisherman_sweater", "namuhekam_male_polo_shirt"]}
CLOTH = ["#c23a4c", "#1c8374", "#3f6fd1", "#d9a62e", "#e8e4da", "#2b2d33", "#7a4fa3", "#6b8f3c", "#d9772e", "#8f949c"]; LEGS = ["#3b4256", "#6b5f55", "#22242a", "#8a7a5c", "#4a5a6b"]
def clothes(R, man, avoid=()):
    colour = R.choice([c for c in CLOTH if c not in avoid]); return dict(top=(R.choice(TOPS[man]), colour), bottom=(R.choice(["toigo_wool_pants", "cortu_cargo_pants"]) if man else "toigo_wool_pants", R.choice(LEGS)), shoes=f"shoes0{R.choice([1, 3, 4, 5, 6])}")
def person(R):
    man = R.randint(0, 1); old = R.random(); age, kind = (.5 + .1 * R.random(), "young") if old < .55 else (.68 + .1 * R.random(), "middleage") if old < .85 else (.88, "old")
    p = dict(man=float(man), age=age, height=R.uniform(.4, .62), weight=R.uniform(.38, .68), face=R.randrange(10**6), skin=f"{kind}_{R.choice(['asian', 'asian', 'caucasian'])}_{'male' if man else 'female'}", hair=R.choice(HAIR[man]), hair_colour=R.choice(["#1b1614", "#2a1d18", "#3a241a", "#57402e"] if kind != "old" else ["#8d8a86", "#b9b6b0"]), brow=R.choice(["001", "002", "004", "006", "008", "010"]))
    p["wear"] = [clothes(R, man)]; p["wear"].append(clothes(R, man, (p["wear"][0]["top"][1],))); return p
def family(k):
    R = random.Random(500 + k); a, c, d = person(R), person(R), person(R)
    b = dict(a, like=a["face"], face=R.randrange(10**6), height=a["height"] + R.uniform(-.05, .05), weight=a["weight"] + R.uniform(-.06, .06), wear=[clothes(R, int(a["man"]), (a["wear"][0]["top"][1],)), clothes(R, int(a["man"]))])
    d = dict(d, wear=[dict(c["wear"][0], top=c["wear"][0]["top"] if c["man"] == d["man"] else ("toigo_fisherman_sweater", c["wear"][0]["top"][1])), d["wear"][1]])
    return {f"{k}{x}": p for x, p in zip("abcd", (a, b, c, d))}
MADE = {}
def figure(who, p, wear):
    if (who, wear) not in MADE:
        rig = people.make(f"{who}-{wear}", dict(p, **p["wear"][wear])); people.stand(rig); rig.rotation_mode = "XYZ"
        for o in rig.children_recursive:
            for m in o.data.materials if o.type == "MESH" else []:
                for n in m.node_tree.nodes:
                    if n.type == "TEX_IMAGE" and n.image and max(n.image.size) > 1024: n.image.scale(1024, 1024)
        MADE[who, wear] = rig
    return MADE[who, wear]
def shoot(path, room, at, seed, eye=None, look=None, samples=40):
    """at: [(who, person, wear, x, y, yaw)], in the room's own coordinates, the camera stands in the doorway."""
    for rig in MADE.values(): home.show(rig, False)
    base = D.objects["部屋 " + room].matrix_world; rigs = []
    for who, p, wear, x, y, yaw in at:
        rig = figure(who, p, wear); home.show(rig, True); rig.matrix_world = base @ Matrix.Translation((x, y, 0)) @ Matrix.Rotation(yaw, 4, "Z"); rigs.append(rig)
    for x in r.ROOM: home.show(D.objects["部屋 " + x], x == room)
    if room == "キッチン": home.show(D.objects["冷蔵庫 開"], False)
    for n in r.THING: home.show(D.objects["物 " + n], False)
    job = dict(out=path, view="door", samples=samples, size=[800, 600], gpu=True, seed=seed); 
    if eye: job.update(eye=eye, look=look)
    C.scene.render.use_persistent_data = False
    r.camera(job, random.Random(seed), json.loads(C.scene["slots"])[room]["small"], base); r.quality(job); bpy.ops.render.render(write_still=True)
    cam, boxes, deps = C.scene.camera, [], C.evaluated_depsgraph_get()
    for rig in rigs:
        q = []
        for o in rig.children_recursive:
            if o.type == "MESH" and not any(w in o.name for w in ("eyebrow", "eyelash", "high-poly")):
                e = o.evaluated_get(deps); m = e.to_mesh(); q += [world_to_camera_view(C.scene, cam, e.matrix_world @ v.co) for v in list(m.vertices)[::7]]; e.to_mesh_clear()
        q = [v for v in q if v.z > 0]; xs, ys = [min(max(v.x, 0), 1) * 800 for v in q], [(1 - min(max(v.y, 0), 1)) * 600 for v in q]
        boxes.append([round(min(xs)), round(min(ys)), round(max(xs)), round(max(ys)), round(min(v.z for v in q), 2)])
    return boxes
def main(out, families=6, scenes=40, part=0, parts=1):
    os.makedirs(out, exist_ok=True); bpy.ops.preferences.addon_enable(module="bl_ext.user_default.mpfb"); all_people = {k: family(k) for k in range(families)}; rows = []; t0 = time.time()
    for k in range(families):
        if k % parts != part: continue
        F = all_people[k]
        for who, p in F.items():
            for i, (yaw, d) in enumerate(((0, 1.15), (.45, 1.15), (-.45, 1.15), (0, 1.7))):
                f = f"{who}-enrol{i}.jpg"; box = shoot(f"{out}/{f}", "玄関", [(who, p, 0, 0, .35 + d, yaw)], 1)
                rows.append(dict(file=f, family=k, kind="enrol", people=[dict(who=who, wear=0, yaw=yaw, box=box[0])]))
        R = random.Random(9000 + k); guests = [(w, p) for j, G in all_people.items() if j != k for w, p in G.items()]
        for i in range(scenes):
            crowd = R.sample(list(F.items()), R.choice([1, 1, 2, 2, 3]))
            if R.random() < .3: crowd[-1] = R.choice(guests)
            xs = R.sample([-1.0, -.35, .35, 1.0], len(crowd)); at = []
            for (who, p), x in zip(crowd, xs):
                turn = R.random(); yaw = R.uniform(-.5, .5) if turn < .5 else R.choice([-1, 1]) * R.uniform(1.1, 1.9) if turn < .8 else math.pi + R.uniform(-.5, .5)
                at.append((who, p, int(R.random() < .3), x + R.uniform(-.15, .15), R.uniform(1.5, 2.9), yaw))
            room = R.choice(["キッチン", "玄関"]); f = f"{k}-scene{i:02}.jpg"; boxes = shoot(f"{out}/{f}", room, at, i)
            rows.append(dict(file=f, family=k, kind="scene", room=room, people=[dict(who=a[0], wear=a[2], yaw=round(a[5], 2), box=b) for a, b in zip(at, boxes)]))
        for rig in MADE.values():
            for o in [*rig.children_recursive, rig]: D.objects.remove(o)
        MADE.clear(); bpy.ops.outliner.orphans_purge(do_recursive=True); json.dump(rows, open(f"{out}/truth{part}.json", "w"), ensure_ascii=False); print("FAMILY", k, len(rows), round(time.time() - t0), "秒", flush=True)
if __name__ == "__main__": a = sys.argv[sys.argv.index("--") + 1:]; main(a[0], *map(int, a[1:]))
