"""Downloads what the rooms are built from into scene/assets (about 0.5 GB, not in git).

Furniture, textures and light: Poly Haven (CC0). Scanned objects: the YCB object set (CC BY 4.0, https://www.ycbbenchmarks.com).
"""
import io, json, os, tarfile, urllib.request
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "assets")
MODELS = """sofa_02 modern_coffee_table_01 modern_wooden_cabinet dining_table dining_chair_02 GothicBed_01 ClassicNightstand_01 painted_wooden_cabinet painted_wooden_shelves
 drawer_cabinet electric_stove cardboard_box_01 food_apple_01 potted_plant_01 potted_plant_04 hanging_picture_frame_01 hanging_picture_frame_02 throw_pillows_01 rubber_boots modern_ceiling_lamp_01
 side_table_01 wicker_basket_01 decorative_book_set_01 mid_century_lounge_chair wall_clock vintage_microwave""".split()
TEXTURES = "rectangular_parquet herringbone_parquet grey_tiles interior_tiles painted_plaster_wall white_plaster_02 fabric_pattern_07 quatrefoil_jacquard_fabric".split()
YCB = "013_apple 014_lemon 015_peach 024_bowl 025_mug 029_plate 030_fork 031_spoon 032_knife 026_sponge 077_rubiks_cube 003_cracker_box 005_tomato_soup_can 021_bleach_cleanser".split()
def get(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "asset-fetch/1.0"}), timeout=120).read()
def save(path, url):
    if os.path.exists(path): return 0
    os.makedirs(os.path.dirname(path), exist_ok=True)
    data = get(url)
    with open(path, "wb") as f: f.write(data)
    return len(data)
def model(name):
    d = json.loads(get(f"https://api.polyhaven.com/files/{name}"))["gltf"]
    d = d.get("1k") or d["2k"]
    d = d["gltf"]
    return sum([save(f"{HERE}/models/{name}/{name}.gltf", d["url"])] + [save(f"{HERE}/models/{name}/{os.path.normpath(p).lstrip('./')}", x["url"]) for p, x in d["include"].items() if ".." not in p])
def texture(name):
    d = json.loads(get(f"https://api.polyhaven.com/files/{name}"))
    return sum(save(f"{HERE}/textures/{name}/{k}.jpg", d[k]["2k"]["jpg"]["url"]) for k in ("Diffuse", "nor_gl", "Rough") if k in d)
def ycb(name):
    if os.path.exists(f"{HERE}/ycb/{name}"): return 0
    data = get(f"https://ycb-benchmarks.s3.amazonaws.com/data/google/{name}_google_16k.tgz")
    with tarfile.open(fileobj=io.BytesIO(data)) as t: t.extractall(f"{HERE}/ycb", filter="data")
    return len(data)
def hdri(name): return save(f"{HERE}/{name}.hdr", json.loads(get(f"https://api.polyhaven.com/files/{name}"))["hdri"]["1k"]["hdr"]["url"])
if __name__ == "__main__":
    jobs = [(model, x) for x in MODELS] + [(texture, x) for x in TEXTURES] + [(ycb, x) for x in YCB] + [(hdri, "kloofendal_48d_partly_cloudy_puresky")]
    def one(j):
        try: return j[1], j[0](j[1])
        except Exception as e: return j[1], repr(e)[:90]
    with ThreadPoolExecutor(6) as pool: got = list(pool.map(one, jobs))
    print(f"{sum(n for _, n in got if isinstance(n, int)) / 1e6:.0f} MB", [x for x in got if isinstance(x[1], str)])
