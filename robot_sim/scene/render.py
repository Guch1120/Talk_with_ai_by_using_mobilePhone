"""Photo-like pictures of what the robot sees in the usual home, drawn by Blender from the state of the simulator.

    blender -b -P scene/render.py -- JOBS.json      [{"out": "x.jpg", "room": "キッチン", "things": ["りんご"], "fridge_open": false, "inside": [], "seed": 0}]

The picture and the state come from the same place, so the right answer to "what is where?" is always known.
"""
import bpy, json, math, os, random, sys
from mathutils import Vector
HERE = os.path.dirname(os.path.abspath(__file__)); A = os.path.join(HERE, "assets")
C, D = bpy.context, bpy.data
HOME = False  # True while home.py builds the whole home: rooms get a doorway

def material(name, color=(.8, .8, .8), rough=.5, metal=0, glass=0, texture=None, scale=1, tint=None):
    m = D.materials.new(name); m.use_nodes = True; n, l = m.node_tree.nodes, m.node_tree.links; b = n["Principled BSDF"]
    b.inputs["Base Color"].default_value = (*color, 1); b.inputs["Roughness"].default_value = rough; b.inputs["Metallic"].default_value = metal
    b.inputs["Transmission Weight"].default_value = glass
    if texture:
        co, mp = n.new("ShaderNodeTexCoord"), n.new("ShaderNodeMapping"); mp.inputs["Scale"].default_value = (scale,) * 3; l.new(co.outputs["Object"], mp.inputs["Vector"])
        def image(kind, plain):
            p = f"{A}/textures/{texture}/{kind}.jpg"
            if not os.path.exists(p): return None
            t = n.new("ShaderNodeTexImage"); t.image = D.images.load(p, check_existing=True); t.projection = "BOX"; t.projection_blend = .1
            if plain: t.image.colorspace_settings.name = "Non-Color"
            l.new(mp.outputs["Vector"], t.inputs["Vector"]); return t
        c, r, g = image("Diffuse", False), image("Rough", True), image("nor_gl", True)
        if c and tint:
            x = n.new("ShaderNodeMix"); x.data_type = "RGBA"; x.blend_type = "MULTIPLY"; x.inputs[0].default_value = 1; x.inputs[7].default_value = (*tint, 1)
            l.new(c.outputs["Color"], x.inputs[6]); l.new(x.outputs[2], b.inputs["Base Color"])
        elif c: l.new(c.outputs["Color"], b.inputs["Base Color"])
        elif tint: b.inputs["Base Color"].default_value = (*tint, 1)
        if r: l.new(r.outputs["Color"], b.inputs["Roughness"])
        if g: k = n.new("ShaderNodeNormalMap"); k.inputs["Strength"].default_value = .6; l.new(g.outputs["Color"], k.inputs["Color"]); l.new(k.outputs["Normal"], b.inputs["Normal"])
    return m

def box(size, at, mat, bevel=.004, turn=0, parent=None):
    bpy.ops.mesh.primitive_cube_add(size=1, location=(at[0], at[1], at[2] + size[2] / 2), rotation=(0, 0, turn)); o = C.object; o.scale = size
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    if bevel: v = o.modifiers.new("b", "BEVEL"); v.width = bevel; v.segments = 3
    o.data.materials.append(mat); bpy.ops.object.shade_auto_smooth(angle=.6) if bevel else None
    if parent: o.parent = parent; o.matrix_parent_inverse = parent.matrix_world.inverted()
    return o
def tube(r, h, at, mat, r2=None, sides=48, lay=False):
    bpy.ops.mesh.primitive_cone_add(vertices=sides, radius1=r, radius2=r if r2 is None else r2, depth=h, location=(at[0], at[1], at[2] + (r if lay else h / 2)), rotation=(0, math.pi / 2, 0) if lay else (0, 0, 0))
    o = C.object; o.data.materials.append(mat); bpy.ops.object.shade_auto_smooth(angle=.6); return o
def words(text, size, at, mat, turn=(math.pi / 2, 0, 0)):
    c = D.curves.new("t", "FONT"); c.body = text; c.size = size; c.align_x = "CENTER"; c.align_y = "CENTER"; c.extrude = .0004
    for p in ("/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc", "/usr/share/fonts/truetype/fonts-japanese-gothic.ttf"):
        if os.path.exists(p): c.font = D.fonts.load(p, check_existing=True); break
    o = D.objects.new("t", c); o.location = at; o.rotation_euler = turn; c.materials.append(mat); C.collection.objects.link(o); return o

def bounds(objs):
    C.view_layer.update(); P = [o.matrix_world @ Vector(c) for o in objs if o.type == "MESH" for c in o.bound_box]
    return Vector(map(min, zip(*P))), Vector(map(max, zip(*P)))
def bring(path, at, turn=0, size=None):
    """Imports a model, stands it on `at`. size: its longest side in metres (the model's own size if None)."""
    before = set(D.objects)
    if path.endswith(".gltf"): bpy.ops.import_scene.gltf(filepath=path)
    else: bpy.ops.wm.obj_import(filepath=path, forward_axis="Y", up_axis="Z")
    new = [o for o in D.objects if o not in before]; hold = D.objects.new("hold", None); C.collection.objects.link(hold)
    for o in new:
        if o.parent is None: o.parent = hold
    lo, hi = bounds(new); s = size / max(hi - lo) if size else 1
    hold.scale = (s,) * 3; hold.rotation_euler = (0, 0, turn); lo, hi = bounds(new)
    hold.location = (at[0] - (lo.x + hi.x) / 2, at[1] - (lo.y + hi.y) / 2, at[2] - lo.z); C.view_layer.update(); return hold, new
def model(name, at, turn=0, size=None): return bring(f"{A}/models/{name}/{name}.gltf", at, turn, size)
def ycb(name, at, turn=0): return bring(f"{A}/ycb/{name}/google_16k/textured.obj", at, turn)
def top(objs): return bounds(objs)[1].z

# ---------------------------------------------------------------- things one can pick up
def bottle(at, turn, R):
    clear, water = material("pet", (.93, .97, 1), .03, glass=1), material("water", (.75, .9, 1), 0, glass=1)
    tube(.032, .15, at, clear); tube(.032, .035, (at[0], at[1], at[2] + .15), clear, .013); tube(.013, .015, (at[0], at[1], at[2] + .185), clear)
    tube(.029, .135, (at[0], at[1], at[2] + .004), water); tube(.0155, .018, (at[0], at[1], at[2] + .2), material("cap", (.95, .95, .98), .4)); tube(.0327, .06, (at[0], at[1], at[2] + .055), material("label", (.03, .2, .7), .35)); words("天然水", .02, (at[0], at[1] - .034, at[2] + .085), material("w", (1, 1, 1), .5))
def towel(color):
    def make(at, turn, R):
        m = material("towel", texture="fabric_pattern_07", scale=5, tint=color)
        for i in range(4): box((.24 - .006 * i, .17 - .004 * i, .021), (at[0] + R.uniform(-.004, .004), at[1], at[2] + i * .02), m, .01, turn + R.uniform(-.03, .03))
    return make
def paper(at, turn, R):
    """A folded newspaper: masthead, headlines, columns and photos on greyish paper."""
    m, ink, grey = material("news", (.62, .6, .54), .95), material("ink", (.02, .02, .02), .9), material("photo", (.16, .17, .17), .9)
    h = D.objects.new("h", None); C.collection.objects.link(h)
    for i in range(5): box((.30 - .003 * i, .215 - .002 * i, .0035), (R.uniform(-.003, .003), R.uniform(-.002, .002), .0036 * i), m, .0015, parent=h)
    z = .0186; flat = lambda t, s, x, y: setattr(words(t, s, (x, y, z), ink, (0, 0, 0)), "parent", h)
    flat("朝日町新聞", .034, -.06, .083); box((.28, .0015, .0003), (0, .062, z - .0004), ink, 0, parent=h); flat("駅前に新しい図書館", .024, -.04, .043)
    flat("12月26日", .012, .1, .085); box((.105, .075, .0003), (.085, .008, z - .0004), grey, 0, parent=h); box((.075, .05, .0003), (-.1, -.07, z - .0004), grey, 0, parent=h)
    for i in range(6): flat("町の人たちが集まり完成を祝った", .0098, -.063, .02 - i * .0125)
    for i in range(4): flat("天気は晴れのち曇り気温は平年なみで風は弱い見こみ", .0098, .05, -.05 - i * .0125)
    h.location = at; h.rotation_euler = (0, 0, turn)
def medicine(at, turn, R):
    """A brown glass pill bottle with a white cap in front of its box, as medicine usually stands about."""
    h = D.objects.new("h", None); C.collection.objects.link(h); white, red = material("pack", (.95, .95, .96), .35), material("red", (.75, .02, .04), .4)
    box((.12, .045, .085), (.03, .03, 0), white, .002, parent=h); box((.1204, .0454, .022), (.03, .03, .003), material("green", (.02, .4, .25), .35), 0, parent=h)
    for t, sz, x, y, z, m in (("かぜ薬", .03, .035, .0068, .06, red), ("錠剤 30錠", .013, .035, .0068, .034, material("k", (.05, .05, .05), .5))): setattr(words(t, sz, (x, y, z), m), "parent", h)
    glass = material("brown", (.35, .12, .02), .08, glass=.6)
    for r, H_, z, m, r2 in ((.024, .062, 0, glass, None), (.024, .01, .062, glass, .015), (.018, .02, .07, white, None), (.0245, .034, .012, white, None)): setattr(tube(r, H_, (-.05, -.02, z), m, r2), "parent", h)
    setattr(words("薬", .02, (-.05, -.0452, .029), red), "parent", h); h.location = at; h.rotation_euler = (0, 0, turn)
def remote(at, turn, R):
    h = D.objects.new("h", None); C.collection.objects.link(h); box((.048, .17, .016), (0, 0, 0), material("rc", (.015, .015, .018), .45), .005, parent=h); k = material("key", (.35, .35, .37), .5)
    for i in range(3):
        for j in range(7): box((.009, .009, .003), (-.014 + .014 * i, -.065 + .017 * j, .015), k, .001, parent=h)
    box((.011, .011, .003), (-.014, .066, .015), material("pw", (.75, .02, .02), .4), .001, parent=h); h.location = at; h.rotation_euler = (0, 0, turn)
THING = {"コップ": lambda at, t, R: ycb("025_mug", at, t), "りんご": lambda at, t, R: model("food_apple_01", at, t, .09), "段ボール箱": lambda at, t, R: model("cardboard_box_01", at, t, .5),
         "水のペットボトル": bottle, "赤いタオル": towel((.75, .03, .05)), "青いタオル": towel((.03, .15, .7)), "新聞": paper, "薬": medicine, "リモコン": remote}

# ---------------------------------------------------------------- rooms: x to the right, y away from the camera, origin in the middle of the front edge
W, L_, H = 4.4, 4.2, 2.5
def shell(floor, wall, scale=.6):
    f, w = material("floor", texture=floor, scale=scale), material("wall", texture="painted_plaster_wall", scale=.5, tint=wall); white = material("white", (.9, .9, .88), .5)
    box((W, L_, .1), (0, L_ / 2, -.1), f, 0)
    front = [((W / 2 - .5, .1, H), (-W / 4 - .25, -.05, 0)), ((W / 2 - .5, .1, H), (W / 4 + .25, -.05, 0)), ((1, .1, H - 2.1), (0, -.05, 2.1))] if HOME else [((W, .1, H), (0, -.05, 0))]
    for s, at in [((W, .1, H), (0, L_ + .05, 0)), ((.1, L_, H), (-W / 2 - .05, L_ / 2, 0)), ((.1, L_, H), (W / 2 + .05, L_ / 2, 0))] + front: box(s, at, w, 0)
    box((W, L_, .1), (0, L_ / 2, H), material("ceiling", (.9, .9, .88), .6), 0).name = "天井"
    for s, at in (((W, .02, .08), (0, L_ - .01, 0)), ((.02, L_, .08), (-W / 2 + .01, L_ / 2, 0)), ((.02, L_, .08), (W / 2 - .01, L_ / 2, 0))): box(s, at, white, .003)
def lamp(power, warm=1.0):
    l = D.lights.new("l", "AREA"); l.energy = power; l.size = 1.4; l.color = (1, .93 * warm, .84 * warm); o = D.objects.new("l", l); o.location = (0, 1.9, H - .03); C.collection.objects.link(o)
    s = D.lights.new("s", "AREA"); s.energy = power * .6; s.size = 1.6; s.color = (.85, .93, 1); o = D.objects.new("s", s); o.location = (0, .15, 2); o.rotation_euler = (math.radians(65), 0, 0); C.collection.objects.link(o)
def grid(x0, x1, y, z, n=6): return [(x0 + (x1 - x0) * i / max(1, n - 1), y, z) for i in range(n)]
def living(job, R):
    shell("rectangular_parquet", (.95, .92, .86)); lamp(95)
    box((2.6, 1.7, .012), (.1, 1.95, 0), material("rug", texture="quatrefoil_jacquard_fabric", scale=1.2, tint=(.7, .75, .8)), .005)
    model("sofa_02", (-.9, 3.45, 0), 0); _, t = model("modern_coffee_table_01", (.05, 2.05, 0), 0); lo, hi = bounds(t)
    _, c = model("modern_wooden_cabinet", (1.2, 3.85, 0), 0, 1.9); z = top(c); black = material("tv", (.01, .01, .012), .12); box((1.05, .04, .6), (1.2, 3.9, z + .07), black, .008); box((.3, .18, .07), (1.2, 3.88, z), black, .004)
    model("potted_plant_01", (-1.9, 3.8, 0)); return grid(lo.x + .16, hi.x - .16, (lo.y + hi.y) / 2 - .06, hi.z, 5) + grid(lo.x + .25, hi.x - .25, (lo.y + hi.y) / 2 + .16, hi.z, 4), [(1.6, 1.5, 0), (-1.6, 1.5, 0)]
def shelf(i): return (-1.68 + .19 * (i % 3), 3.72, .96 if i < 3 else 1.31)
def fridge(opened):
    body, steel, x, y = material("fridge", (.88, .89, .9), .28), material("steel", (.6, .6, .62), .25, 1), -1.5, 3.82
    if opened:
        for s, at in (((.7, .03, 1.75), (x, y + .3, 0)), ((.03, .62, 1.75), (x - .335, y, 0)), ((.03, .62, 1.75), (x + .335, y, 0)), ((.7, .62, .06), (x, y, 0)), ((.7, .62, .04), (x, y, 1.71)), ((.68, .6, .05), (x, y, .62))): box(s, at, body, 0)
        glass = material("shelf", (.9, .95, 1), .1, glass=.8)
        for h in (.95, 1.3): box((.63, .5, .01), (x, y + .02, h), glass, .002)
        l = D.lights.new("f", "AREA"); l.energy = 6; l.size = .4; o = D.objects.new("f", l); o.location = (x, y - .1, 1.69); C.collection.objects.link(o)
        box((.05, .68, 1.08), (x - .37, y - .66, .67), body, .015).name = "扉"; box((.7, .05, .6), (x, y - .33, .03), body, .015)
    else: box((.7, .66, .62), (x, y, .02), body, .015); box((.7, .66, 1.08), (x, y, .66), body, .015); box((.025, .03, .42), (x + .28, y - .35, .8), steel, .006); box((.025, .03, .3), (x + .28, y - .35, .28), steel, .006)
def kitchen(job, R):
    shell("grey_tiles", (.93, .95, .93), .5); lamp(110); door, stone, steel = material("door", (.86, .87, .85), .35), material("stone", (.28, .28, .3), .25), material("steel", (.6, .6, .62), .25, 1)
    for i in range(3): box((.62, .6, .82), (-.35 + i * .64, 3.86, .06), door, .006); box((.3, .015, .015), (-.35 + i * .64, 3.545, .78), steel, .004)
    box((1.96, .66, .04), (.29, 3.86, .88), stone, .006); box((.5, .36, .012), (.93, 3.86, .915), steel, .01); tube(.014, .3, (.93, 4.08, .92), steel)
    box((1.96, .012, .55), (.29, L_ - .012, .92), material("tile", texture="interior_tiles", scale=2), 0)
    for i in range(3): box((.62, .34, .62), (-.35 + i * .64, 4.0, 1.6), door, .006)
    model("electric_stove", (1.72, 3.84, 0), 0)
    if not HOME:
        fridge(job.get("fridge_open"))
        for i, n in enumerate(job.get("inside", [])): THING[n](shelf(i), 0, R)
    model("wall_clock", (-.95, L_ - .04, 1.8)); return grid(-.55, .55, 3.68, .92, 5) + grid(-.45, .5, 3.92, .92, 4), [(.9, 2.5, 0), (-.3, 2.4, 0)]
def entrance(job, R):
    shell("herringbone_parquet", (.94, .9, .84), .5); lamp(85); wood = material("dw", (.2, .09, .04), .4); steel = material("steel", (.6, .6, .62), .25, 1)
    box((1.02, .05, 2.12), (-1.0, L_ - .02, 0), material("frame", (.8, .78, .74), .5), .004); box((.9, .05, 2.04), (-1.0, L_ - .05, 0), wood, .006); box((.14, .05, .022), (-.68, L_ - .12, 1.0), steel, .006)
    for z in (.25, 1.15): box((.62, .02, .72), (-1.0, L_ - .078, z), wood, .01)
    box((1.0, .6, .015), (-1.0, 3.6, 0), material("mat", texture="fabric_pattern_07", scale=3, tint=(.25, .22, .2)), .004)
    _, c = model("drawer_cabinet", (.85, 3.8, 0), 0); lo, hi = bounds(c); model("rubber_boots", (-.15, 3.75, 0), .3); model("potted_plant_04", (1.95, 3.85, 0))
    C.view_layer.update(); _, at, *_ = C.scene.ray_cast(C.evaluated_depsgraph_get(), Vector(((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, 1.2)), Vector((0, 0, -1)))  # the board above the drawers
    return grid(lo.x + .16, hi.x - .16, (lo.y + hi.y) / 2 - .1, at.z, 5) + grid(lo.x + .2, hi.x - .2, (lo.y + hi.y) / 2 + .08, at.z, 4), [(1.35, 2.75, 0), (.1, 2.6, 0)]
def bedroom(job, R):
    shell("herringbone_parquet", (.88, .91, .96), .5); lamp(80); model("GothicBed_01", (-1.05, 2.9, 0), 0); model("wall_clock", (.7, L_ - .04, 1.75)); model("wicker_basket_01", (1.85, 3.7, 0))
    d = material("desk", texture="rectangular_parquet", scale=.8); box((1.35, .6, .035), (.85, 3.75, .7), d, .005)
    for x in (.22, 1.48):
        for y in (3.5, 4.0): box((.045, .045, .7), (x, y, 0), d, .003)
    return grid(.35, 1.35, 3.6, .735, 5) + grid(.45, 1.25, 3.85, .735, 4), [(1.2, 2.5, 0), (.3, 2.3, 0)]
ROOM = {"リビング": living, "キッチン": kitchen, "玄関": entrance, "寝室": bedroom}

def draw(job):
    bpy.ops.wm.read_factory_settings(use_empty=True); R = random.Random(job.get("seed", 0)); s = C.scene
    w = D.worlds.new("w"); s.world = w; w.use_nodes = True; w.node_tree.nodes["Background"].inputs[0].default_value = (.5, .55, .6, 1); w.node_tree.nodes["Background"].inputs[1].default_value = .3
    slots, ground = ROOM[job["room"]](job, R)
    small, big = [n for n in job["things"] if n != "段ボール箱"], [n for n in job["things"] if n == "段ボール箱"]
    # A thing keeps its place in a room as long as the seed is the same, whatever else comes or goes.
    order = [n for n in THING if n != "段ボール箱"]; R.shuffle(order); place = dict(zip(order, slots))
    for n in order:
        turn, dx, dy = R.uniform(-.35, .35), R.uniform(-.012, .012), R.uniform(-.012, .012)
        if n in small: THING[n]((place[n][0] + dx, place[n][1] + dy, place[n][2] + .001), turn, R)
    for n, at in zip(big, ground): THING[n](at, R.uniform(-.4, .4), R)
    camera(job, R, slots); quality(job); bpy.ops.render.render(write_still=True)
def camera(job, R, slots, base=None):
    o = C.scene.camera
    if not o: o = D.objects.new("カメラ", D.cameras.new("c")); C.collection.objects.link(o); C.scene.camera = o
    o.data.angle = math.radians(job.get("fov", 68))
    # "door": the whole room from where one enters. "near": the robot stands in front of the place where things lie.
    mid = Vector((sum(p[0] for p in slots) / len(slots), sum(p[1] for p in slots) / len(slots), slots[0][2])) if not job.get("fridge_open") else Vector((-1.25, 3.8, 1.05))
    if job.get("view") == "near": where, look = (mid.x + R.uniform(-.1, .1), mid.y - (1.6 if job.get("fridge_open") else 1.25), mid.z + .5), mid
    else: where, look = (R.uniform(-.25, .25), .35, 1.35), (.1, 3.2, .85)
    where, look = job.get("eye", where), job.get("look", look); o.location = where; o.rotation_euler = (Vector(look) - Vector(where)).to_track_quat("-Z", "Y").to_euler(); C.view_layer.update()
    if base: o.matrix_world = base @ o.matrix_world
def quality(job):
    s = C.scene; s.render.engine = "CYCLES"; s.cycles.samples = job.get("samples", 96); s.cycles.use_denoising = True; s.cycles.max_bounces = 7; s.render.resolution_x, s.render.resolution_y = job.get("size", (960, 720)); s.view_settings.view_transform = "AgX"; s.view_settings.exposure = job.get("exposure", .3)
    if job.get("gpu", True):
        p = C.preferences.addons["cycles"].preferences; p.compute_device_type = "OPTIX"; p.get_devices()
        for d in p.devices: d.use = d.type == "OPTIX"
        s.cycles.device = "GPU"
    s.render.image_settings.file_format = "JPEG"; s.render.image_settings.quality = 92; s.render.filepath = os.path.abspath(job["out"])

if __name__ == "__main__":
    what = sys.argv[sys.argv.index("--") + 1]
    if what != "-":
        for job in json.load(open(what)): draw(job)
    else:  # one job per line, for a program that needs the pictures as it goes
        for text in sys.stdin: draw(json.loads(text)); print("DRAWN", flush=True)
