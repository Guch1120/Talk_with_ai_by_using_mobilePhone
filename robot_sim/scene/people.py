"""The people of the home as jointed 3D figures, made with MPFB (MakeHuman for Blender). All of them are invented.

    BLENDER_USER_RESOURCES=... blender -b -P scene/people.py -- OUT.blend [PICTURE.jpg]     MPFB must be installed in that profile

A person is described by a few numbers, so more people, look-alikes or the same person in other clothes are one line each.
Figures, clothes and hair: MakeHuman community (CC0).
"""
import math, os, random, sys
import bpy, numpy as np
from mathutils import Matrix, Vector
HERE = os.path.dirname(os.path.abspath(__file__)); KIT = os.path.join(HERE, "assets", "people")
# man: 0 woman … 1 man. age: .5 young adult, .75 middle age. face: seed of the features, so the same number is the same face.
PEOPLE = {
    "ユーザー": dict(man=.5, age=.52, height=.5, weight=.48, face=3, skin="young_asian_male", hair="short04", hair_colour="#2a1d18", top=("toigo_fisherman_sweater", "#c23a4c"), bottom=("toigo_wool_pants", "#3b4256"), shoes="shoes04"),
    "お母さん": dict(man=0., age=.72, height=.46, weight=.55, face=11, skin="middleage_asian_female", hair="toigo_curled_under_bob_with_bangs", hair_colour="#3a241a", top=("toigo_fisherman_sweater", "#1c8374"), bottom=("toigo_wool_pants", "#6b5f55"), shoes="shoes01"),
    "ケン": dict(man=1., age=.5, height=.56, weight=.5, face=27, skin="young_asian_male", hair="short02", hair_colour="#1b1614", top=("namuhekam_male_polo_shirt", "#3f6fd1"), bottom=("cortu_cargo_pants", "#8a7a5c"), shoes="shoes05"),
}
def rgb(h): return np.array([int(h[i:i + 2], 16) / 255 for i in (1, 3, 5)])
def dye(ob, colour):
    """Keeps the weave and the folds of the cloth and gives it another colour."""
    for m in ob.data.materials:
        node = next((l.from_node for n in m.node_tree.nodes if n.type == "BSDF_PRINCIPLED" for l in n.inputs["Base Color"].links), None)
        while node and node.type != "TEX_IMAGE": node = next((l.from_node for i in node.inputs for l in i.links if l.from_node.type in ("TEX_IMAGE", "MIX", "MIX_RGB", "GROUP")), None)
        if not node: print("no picture to dye", ob.name); continue
        old = node.image; p = np.empty(len(old.pixels), np.float32); old.pixels.foreach_get(p); p = p.reshape(-1, 4)
        light = p[:, :3].mean(1); mid = np.median(light[p[:, 3] > .5]) if (p[:, 3] > .5).any() else .5
        p[:, :3] = np.clip(rgb(colour) * np.clip(light / max(mid, .02), .25, 1.9)[:, None], 0, 1)
        new = bpy.data.images.new(old.name + colour, *old.size, alpha=True); new.pixels.foreach_set(p.ravel()); new.pack(); node.image = new
def features(seed):
    """Small changes of head, eyes, nose, mouth and chin: what makes two faces differ."""
    r, out = random.Random(seed), {}
    for part, names in dict(head=["head-scale-horiz", "head-scale-vert", "head-fat"], nose=["nose-scale-horiz", "nose-scale-vert", "nose-scale-depth", "nose-point-width"], mouth=["mouth-scale-horiz", "mouth-scale-vert"], chin=["chin-width", "chin-height"]).items():
        for n in names: v = r.uniform(-.8, .8); out[part, n + ("-incr" if v > 0 else "-decr")] = abs(v)
    for n in ("eye-scale", "eye-height2"):
        v = r.uniform(-.45, .45)
        for side in "lr": out["eyes", f"{side}-{n}{'-incr' if v > 0 else '-decr'}"] = abs(v)
    return out
def tuck(under, over, far=.035):
    """Removes what the clothes cover, so that nothing pokes through when the figure moves."""
    from mathutils.bvhtree import BVHTree
    deps = bpy.context.evaluated_depsgraph_get()
    trees = [BVHTree.FromObject(o, deps) for o in over]
    seen = under.evaluated_get(deps); full = under.data
    shape = np.empty(len(full.vertices) * 3, np.float32)
    # shape keys hold the figure: read the mix of them, not the base mesh
    if full.shape_keys:
        base = np.empty_like(shape); full.shape_keys.key_blocks[0].data.foreach_get("co", base); shape[:] = base
        for k in full.shape_keys.key_blocks[1:]:
            if k.value: v = np.empty_like(shape); k.data.foreach_get("co", v); shape += (v - base) * k.value
    else: full.vertices.foreach_get("co", shape)
    shape = shape.reshape(-1, 3); normal = np.zeros_like(shape)
    for f in full.polygons:
        i = list(f.vertices); n = np.cross(shape[i[2]] - shape[i[0]], shape[i[-1]] - shape[i[1]]); normal[i] += n
    normal /= np.linalg.norm(normal, axis=1, keepdims=True) + 1e-9
    hid = np.zeros(len(shape), bool)
    for t in trees:
        for i in np.where(~hid)[0]:
            at, n = Vector(shape[i]), Vector(normal[i]); out = t.ray_cast(at - n * .012, n, far)
            hid[i] = out[0] is not None
    # the edge of the clothes keeps one ring of skin below it
    keep = np.zeros(len(shape), bool)
    for e in full.edges:
        a, b = e.vertices
        if not hid[a] or not hid[b]: keep[a] = keep[b] = True
    g = under.vertex_groups.new(name="covered"); g.add([int(i) for i in np.where(hid & ~keep)[0]], 1, "REPLACE")
    m = under.modifiers.new("covered", "MASK"); m.vertex_group = "covered"; m.invert_vertex_group = True
def make(name, p):
    from bl_ext.user_default.mpfb.services.humanservice import HumanService as H
    from bl_ext.user_default.mpfb.services.targetservice import TargetService as T
    from bl_ext.user_default.mpfb.services.locationservice import LocationService as Loc
    macro = T.get_default_macro_info_dict(); macro.update(gender=p["man"], age=p["age"], height=p["height"], weight=p["weight"], muscle=.5, proportions=.55, race=dict(asian=.9, caucasian=.1, african=0.))
    body = H.create_human(macro_detail_dict=macro, feet_on_ground=True)
    mix = features(p["face"])
    if "like" in p: near = features(p["like"]); mix = {k: .8 * near.get(k, 0) + .2 * mix.get(k, 0) for k in {*near, *mix}}   # a look-alike
    for (part, target), v in mix.items():
        path = os.path.join(Loc.get_mpfb_data("targets"), part, target + ".target.gz")
        if os.path.exists(path): T.load_target(body, path, weight=v)
        else: print("no target", part, target)
    kit = lambda *x: os.path.join(KIT, *x)
    H.set_character_skin(kit("skins", p["skin"], p["skin"] + ".mhmat"), body, skin_type="GAMEENGINE")
    rig = H.add_builtin_rig(body, "game_engine"); rig.name = "人 " + name
    wear = lambda kind, n, folder: H.add_mhclo_asset(kit(folder, n, n + ".mhclo"), body, asset_type=kind, subdiv_levels=0, material_type="GAMEENGINE")
    wear("Eyes", "high-poly", "eyes"); wear("Eyebrows", "eyebrow" + p.get("brow", "001"), "eyebrows"); wear("Eyelashes", "eyelashes01", "eyelashes")
    dye(wear("Hair", p["hair"], "hair"), p["hair_colour"]); bottom, top, shoes = (wear("Clothes", n, "clothes") for n in (p["bottom"][0], p["top"][0], p["shoes"]))
    dye(bottom, p["bottom"][1]); dye(top, p["top"][1]); bpy.context.view_layer.update()
    tuck(body, [bottom, top, shoes]); tuck(bottom, [top], .05)
    rig["person"] = name; return rig
def stand(rig):
    """From the A pose of the model to arms that hang and feet below the hips."""
    bpy.context.view_layer.update()
    for side, s in (("l", 1), ("r", -1)):
        b = rig.pose.bones[f"upperarm_{side}"]; swing(rig, b, 86 - math.degrees(math.atan2(-(b.tail - b.head).z, abs((b.tail - b.head).x))), s)
        t = rig.pose.bones[f"thigh_{side}"]; f = rig.pose.bones[f"foot_{side}"].head; swing(rig, t, math.degrees(math.atan2(abs(f.x) - .085, t.head.z - f.z)), s); swing(rig, rig.pose.bones[f"foot_{side}"], -4, s)
def swing(rig, b, degrees, s):
    h = b.head.copy(); b.matrix = Matrix.Translation(h) @ Matrix.Rotation(math.radians(degrees) * s, 4, "Y") @ Matrix.Translation(-h) @ b.matrix; bpy.context.view_layer.update()
def main(out, picture=None):
    bpy.ops.wm.read_factory_settings(use_empty=True); bpy.ops.preferences.addon_enable(module="bl_ext.user_default.mpfb")
    for i, (n, p) in enumerate(PEOPLE.items()):
        rig = make(n, p); stand(rig); rig.location.x = i * .8 - .8
    bpy.context.view_layer.update()
    for o in bpy.data.objects: print("OBJ", o.name, o.type, len(o.data.polygons) if o.type == "MESH" else "", [round(x, 2) for x in o.dimensions])
    if picture:
        s = bpy.context.scene; w = bpy.data.worlds.new("w"); s.world = w; w.use_nodes = True; w.node_tree.nodes["Background"].inputs[0].default_value = (.75, .78, .82, 1); w.node_tree.nodes["Background"].inputs[1].default_value = .55
        l = bpy.data.objects.new("l", bpy.data.lights.new("l", "AREA")); l.data.energy = 130; l.data.size = 2; l.location = (1.5, -2.5, 2.8); l.rotation_euler = (Vector((0, 0, 1)) - l.location).to_track_quat("-Z", "Y").to_euler(); s.collection.objects.link(l)
        c = bpy.data.objects.new("c", bpy.data.cameras.new("c")); c.location = (0, -3.3, 1.2); c.rotation_euler = (math.radians(84), 0, 0); s.collection.objects.link(c); s.camera = c; c.data.lens = 42
        s.render.engine = "CYCLES"; s.cycles.samples = 48; s.cycles.use_denoising = True; s.render.resolution_x, s.render.resolution_y = 1200, 1000; s.render.image_settings.file_format = "JPEG"; s.render.filepath = os.path.abspath(picture); bpy.ops.render.render(write_still=True)
    bpy.ops.wm.save_as_mainfile(filepath=os.path.abspath(out))
    # For the page: smaller pictures, the shape settled, the joints kept.
    for rig in [o for o in bpy.data.objects if o.type == "ARMATURE"]: rig.location.x = 0
    for i in bpy.data.images:
        big = max(i.size)
        if big > 1024: i.scale(int(i.size[0] * 1024 / big), int(i.size[1] * 1024 / big)); i.pack()
    from bl_ext.user_default.mpfb.services.targetservice import TargetService as T
    for o in bpy.data.objects:
        if o.type != "MESH": continue
        if o.data.shape_keys: T.bake_targets(o)
        bpy.context.view_layer.objects.active = o
        for m in list(o.modifiers):
            if m.type == "MASK": bpy.ops.object.modifier_apply(modifier=m.name)
            elif m.type == "SUBSURF": o.modifiers.remove(m)
            elif m.type == "ARMATURE": bpy.ops.object.modifier_apply(modifier=m.name)   # the hanging arms become the rest position
    for rig in [o for o in bpy.data.objects if o.type == "ARMATURE"]:
        bpy.context.view_layer.objects.active = rig; bpy.ops.object.mode_set(mode="POSE"); bpy.ops.pose.armature_apply(selected=False); bpy.ops.object.mode_set(mode="OBJECT")
        for o in rig.children_recursive:
            if o.type == "MESH": m = o.modifiers.new("rig", "ARMATURE"); m.object = rig
    bpy.ops.export_scene.gltf(filepath=os.path.splitext(os.path.abspath(out))[0] + ".glb", export_format="GLB", export_image_format="WEBP", export_image_quality=82, export_skins=True, export_animations=False, export_morph=False, export_extras=True, export_yup=True)
if __name__ == "__main__": main(*sys.argv[sys.argv.index("--") + 1:])
