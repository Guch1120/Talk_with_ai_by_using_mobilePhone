"""Makes a GLB small enough for the page: pictures at most SIDE pixels, JPEG unless they have holes.   python3 scene/shrink.py IN.glb OUT.glb [SIDE]"""
import io, json, struct, sys
from PIL import Image
src, out, side = sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 512
b = open(src, "rb").read(); n = struct.unpack_from("<I", b, 12)[0]; g = json.loads(b[20:20 + n]); data = b[28 + n:]; views = g["bufferViews"]
part = [data[v.get("byteOffset", 0):v.get("byteOffset", 0) + v["byteLength"]] for v in views]
for i in g.get("images", []):
    im = Image.open(io.BytesIO(part[i["bufferView"]])); im.thumbnail((side, side), Image.LANCZOS); f = io.BytesIO()
    holes = im.mode in ("RGBA", "LA", "PA") and im.convert("RGBA").getchannel("A").getextrema()[0] < 250
    if holes: im.convert("RGBA").save(f, "PNG", optimize=True)
    else: im.convert("RGB").save(f, "JPEG", quality=82)
    i["mimeType"] = "image/png" if holes else "image/jpeg"; part[i["bufferView"]] = f.getvalue()
body = b""
for v, p in zip(views, part): v["byteOffset"], v["byteLength"] = len(body), len(p); body += p + b"\0" * (-len(p) % 4)
g["buffers"] = [dict(byteLength=len(body))]; j = json.dumps(g, ensure_ascii=False, separators=(",", ":")).encode(); j += b" " * (-len(j) % 4)
open(out, "wb").write(struct.pack("<4sII", b"glTF", 2, 28 + len(j) + len(body)) + struct.pack("<I4s", len(j), b"JSON") + j + struct.pack("<I4s", len(body), b"BIN\0") + body)
pics = sum(len(part[i["bufferView"]]) for i in g.get("images", [])); print(f"{out}: {(28 + len(j) + len(body)) / 1e6:.1f}MB（画像{pics / 1e6:.1f} 形{(len(body) - pics) / 1e6:.1f}）", len(g.get("images", [])), "枚")
