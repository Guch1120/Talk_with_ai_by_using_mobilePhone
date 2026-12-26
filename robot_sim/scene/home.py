"""The whole home as one Blender file, and pictures from it without building anything again.

    blender -b -P scene/home.py -- build                       scene/out/home/home.blend and home.glb (for the page)
    blender -b scene/out/home/home.blend -P scene/home.py -- JOBS.json | -     draws the jobs of render.py from the open file

Things are empties called "物 コップ" and so on, rooms "部屋 リビング". Slots for the things are in the scene's property "slots".
"""
import json, math, os, random, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bpy, render as r
from mathutils import Matrix, Vector
C, D = bpy.context, bpy.data; OUT = os.path.join(r.HERE, "out", "home")
AT = {"リビング": (-2.31, .7, 0), "キッチン": (2.31, .7, 0), "玄関": (-2.31, -.7, math.pi), "寝室": (2.31, -.7, math.pi)}
NOW = dict(コップ="キッチン", 青いタオル="キッチン", りんご="キッチン", 新聞="玄関", 薬="寝室", リモコン="寝室", 赤いタオル="寝室", 段ボール箱="玄関", 水のペットボトル="冷蔵庫")  # the usual home

def group(name, make):
    """Everything `make` adds, hanging from one empty."""
    before = set(D.objects); got = make(); C.view_layer.update(); hold = D.objects.new(name, None); C.collection.objects.link(hold)
    for o in [o for o in D.objects if o not in before and o != hold and o.parent is None]: o.parent = hold
    return hold, got
def flat_uv():
    """Textures laid on by object coordinates become ordinary UV maps, which other programs can read as well."""
    done = set()
    for o in D.objects:
        if o.type != "MESH": continue
        for i, m in enumerate(o.data.materials):
            if not m or not m.use_nodes: continue
            maps = [n for n in m.node_tree.nodes if n.type == "TEX_IMAGE" and n.projection == "BOX"]
            if not maps and m.name not in done: continue
            t = m.node_tree
            if m.name not in done:
                done.add(m.name); mp = next(n for n in t.nodes if n.type == "MAPPING"); m["scale"] = mp.inputs["Scale"].default_value[0]
                uv = t.nodes.new("ShaderNodeUVMap"); uv.uv_map = "UVMap"
                for n in maps: n.projection = "FLAT"; t.links.new(uv.outputs["UV"], n.inputs["Vector"])
            k = m["scale"]; me = o.data; layer = me.uv_layers.get("UVMap") or me.uv_layers.new(name="UVMap")
            for f in me.polygons:
                if f.material_index != i: continue
                a = max(range(3), key=lambda x: abs(f.normal[x])); u, v = ((1, 2), (0, 2), (0, 1))[a]
                for l in f.loop_indices: c = me.vertices[me.loops[l].vertex_index].co; layer.data[l].uv = (c[u] * k, c[v] * k)
def show(o, on):
    for x in [o, *o.children_recursive]: x.hide_render = x.hide_viewport = not on
def build():
    bpy.ops.wm.read_factory_settings(use_empty=True); r.HOME = True; R = random.Random(0); s = C.scene; slots = {}
    w = D.worlds.new("w"); s.world = w; w.use_nodes = True; b = w.node_tree.nodes["Background"]; b.inputs[0].default_value = (.5, .55, .6, 1); b.inputs[1].default_value = .3
    for name, make in r.ROOM.items():
        hold, got = group("部屋 " + name, lambda: make({}, R)); slots[name] = dict(small=got[0], floor=got[1])
        if name == "キッチン":
            slots["冷蔵庫"] = dict(small=[r.shelf(i) for i in range(6)])
            for opened in (False, True): group("冷蔵庫 " + ("開" if opened else "閉"), lambda: r.fridge(opened))[0].parent = hold
        x, y, turn = AT[name]; hold.location = (x, y, 0); hold.rotation_euler = (0, 0, turn)
    def hall():
        f, w, white = r.material("floor", texture="rectangular_parquet", scale=.6), r.material("wall", texture="painted_plaster_wall", scale=.5, tint=(.95, .92, .86)), r.material("white", (.9, .9, .88), .5)
        r.box((9.24, 1.2, .1), (0, 0, -.1), f, 0); r.box((9.24, 1.2, .1), (0, 0, r.H), white, 0).name = "天井"
        for x in (-4.57, 4.57): r.box((.1, 1.2, r.H), (x, 0, 0), w, 0)
        for x in (-2.25, 2.25): l = D.lights.new("l", "AREA"); l.energy = 25; l.size = .5; o = D.objects.new("l", l); o.location = (x, 0, r.H - .03); C.collection.objects.link(o)
        for name, (x, y, _) in AT.items(): r.box((1, .1, .1), (x, y - math.copysign(.05, y), -.1), f, 0)  # sills
    group("部屋 廊下", hall)
    for n, make in r.THING.items(): group("物 " + n, lambda: make((0, 0, 0), 0, R))
    flat_uv(); s["slots"] = json.dumps(slots, ensure_ascii=False); C.view_layer.update()
    for n in NOW: place(n, NOW[n], 3, True)
    show(D.objects["冷蔵庫 開"], False); r.camera(dict(eye=(0, -7.5, 9), look=(0, 0, 0)), R, slots["リビング"]["small"]); os.makedirs(OUT, exist_ok=True)
    bpy.ops.file.pack_all(); bpy.ops.wm.save_as_mainfile(filepath=OUT + "/home.blend", compress=True)
    for o in D.objects: o.hide_viewport = False
    spots = {}  # for the page: where each thing stands in each room, as x, y, z, turn
    for room in [*r.ROOM, "冷蔵庫"]:
        for k, n in enumerate(r.THING): place(n, room, 3, True, k % 6); m = D.objects["物 " + n].matrix_world; spots.setdefault(room, {})[n] = [round(v, 3) for v in (*m.translation, m.to_euler().z)]
    for n in NOW: place(n, NOW[n], 3, True)
    json.dump(dict(rooms={k: [round(v, 3) for v in at] for k, at in AT.items()}, spots=spots, eyes={k: [round(sum(p[i] for p in v["small"]) / len(v["small"]), 3) for i in range(3)] for k, v in slots.items()}), open(OUT + "/home.json", "w"), ensure_ascii=False)
    big = sorted(((len(o.data.polygons), o) for o in D.objects if o.type == "MESH"), key=lambda x: -x[0])
    for n, o in big:  # the page needs no more than this
        if n > 6000: m = o.modifiers.new("d", "DECIMATE"); m.ratio = 6000 / n
    print("BIG", [(o.name, n) for n, o in big[:12]])
    bpy.ops.export_scene.gltf(filepath=OUT + "/home.glb", export_image_format="AUTO", export_apply=True, export_lights=False, export_cameras=False, export_extras=False, export_animations=False, export_tangents=False)
    print("BUILT", {f: round(os.path.getsize(f"{OUT}/{f}") / 1e6, 1) for f in ("home.blend", "home.glb")}, "MB", sum(len(o.data.polygons) for o in D.objects if o.type == "MESH"), "面")
def place(n, where, seed, on, index=0):
    """Puts a thing to where render.py would put it with the same seed."""
    o = D.objects["物 " + n]; show(o, on)
    if not on: return
    S = json.loads(C.scene["slots"]); room = "キッチン" if where == "冷蔵庫" else where; base = D.objects["部屋 " + room].matrix_world; R = random.Random(seed)
    if where == "冷蔵庫": at, turn = S[where]["small"][index], 0
    elif n == "段ボール箱": at, turn = S[where]["floor"][0], R.uniform(-.4, .4)
    else:
        order = [t for t in r.THING if t != "段ボール箱"]; R.shuffle(order)
        for t, q in zip(order, S[where]["small"]):
            turn, dx, dy = R.uniform(-.35, .35), R.uniform(-.012, .012), R.uniform(-.012, .012)
            if t == n: at = (q[0] + dx, q[1] + dy, q[2] + .001); break
    o.matrix_world = base @ Matrix.Translation(at) @ Matrix.Rotation(turn, 4, "Z")
def picture(job):
    t = time.time(); room, inside = job["room"], job.get("inside", []); C.scene.render.use_persistent_data = True
    for x in r.ROOM: show(D.objects["部屋 " + x], x == room)  # the robot looks away from the doorway: other rooms only cost time
    for n in r.THING: place(n, "冷蔵庫" if n in inside else room, job.get("seed", 0), n in inside or n in job["things"], inside.index(n) if n in inside else 0)
    
    if room == "キッチン": show(D.objects["冷蔵庫 開"], bool(job.get("fridge_open"))); show(D.objects["冷蔵庫 閉"], not job.get("fridge_open"))
    r.camera(job, random.Random(job.get("seed", 0)), json.loads(C.scene["slots"])[room]["small"], D.objects["部屋 " + room].matrix_world); r.quality(job); bpy.ops.render.render(write_still=True)
    print(f"TOOK {time.time() - t:.2f}", flush=True)
if __name__ == "__main__":
    what = sys.argv[sys.argv.index("--") + 1]
    if what == "build": build()
    elif what == "-":
        for text in sys.stdin: picture(json.loads(text)); print("DRAWN", flush=True)
    else:
        for job in json.load(open(what)): picture(job)
