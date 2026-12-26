"""Is it worth asking the model about this picture? Compares it with the picture that was last asked about, from about the same place.

No two camera pictures are equal, so the comparison first undoes a small shift and a change of light, then looks at blocks: a change must be stronger than the
noise of the picture and must cover a few blocks next to each other.

    python3 scene/glance.py OUT_DIR      (walks of sequences.py: the near views, first time and on coming back; noise, exposure and shake are added here)
"""
import json, sys
import cv2, numpy as np
W, H, B = 400, 300, 10
def small(img): return cv2.GaussianBlur(cv2.resize(img, (W, H), interpolation=cv2.INTER_AREA), (0, 0), 1.2).astype(np.float32)
def changed(old, new):
    """-> (size of the largest changed patch in blocks, its box in the new picture as fractions)"""
    a, b = small(old), small(new); ga, gb = (cv2.cvtColor(x, cv2.COLOR_BGR2GRAY) for x in (a, b)); M = np.eye(2, 3, dtype=np.float32)
    try: _, M = cv2.findTransformECC(ga, gb, M, cv2.MOTION_EUCLIDEAN, (cv2.TERM_CRITERIA_EPS | cv2.TERM_CRITERIA_COUNT, 40, 1e-4), None, 5)
    except cv2.error: return 999, (0, 0, 1, 1)
    b = cv2.warpAffine(b, M, (W, H), flags=cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP, borderMode=cv2.BORDER_REPLICATE)
    for c in range(3):  # exposure and white balance: the line that fits most pixels
        x, y = a[..., c].ravel()[::7], b[..., c].ravel()[::7]; k = np.median(y / np.maximum(x, 8)); b[..., c] /= max(k, .2)
        # slow differences over the picture are light, not things
        b[..., c] -= cv2.medianBlur(np.clip(b[..., c] - a[..., c] + 128, 0, 255).astype(np.uint8), 99).astype(np.float32) - 128
    # an edge that moved by a pixel is no change: the least difference within a pixel around
    d = np.min([np.abs(np.roll(b, s, (0, 1)) - a).max(2) for s in ((0, 0), (0, 1), (0, -1), (1, 0), (-1, 0))], 0)
    k = cv2.resize(d, (W // B, H // B), interpolation=cv2.INTER_AREA)[1:-1, 1:-1]; noise = np.median(k); on = (k > max(5, 5 * noise)).astype(np.uint8)
    n, _, stat, _ = cv2.connectedComponentsWithStats(on, connectivity=8)
    if n < 2: return 0, None
    x, y, w, h, size = max(stat[1:], key=lambda s: s[4]); return int(size), ((x + 1) * B / W, (y + 1) * B / H, (x + 1 + w) * B / W, (y + 1 + h) * B / H)
def camera(img, rng):
    """What a real camera would add: shake, exposure, colour of the light, noise, JPEG."""
    h, w = img.shape[:2]; M = cv2.getRotationMatrix2D((w / 2, h / 2), rng.normal(0, .5), 1 + rng.normal(0, .004)); M[:, 2] += rng.normal(0, 4, 2); x = cv2.warpAffine(img, M, (w, h), borderMode=cv2.BORDER_REFLECT).astype(np.float32)
    x = x * rng.uniform(.82, 1.18) * rng.uniform(.96, 1.04, 3) + rng.normal(0, 5, x.shape); return cv2.imdecode(cv2.imencode(".jpg", np.clip(x, 0, 255).astype(np.uint8), [1, 80])[1], 1)
def main(folder):
    rng = np.random.default_rng(1); S = json.load(open(f"{folder}/truth.json")); same, real = [], []
    for walk in S:
        last = {}
        for f in walk:
            if f["view"] != "near" or f["fridge_open"]: continue
            img = cv2.imread(f"{folder}/{f['out']}")
            for _ in range(2): same.append((changed(camera(img, rng), camera(img, rng)), f["out"], ""))
            if f["room"] in last:
                g, old = last[f["room"]]; diff = set(f["things"]) ^ set(g["things"])
                (real if diff - {"段ボール箱"} else same).append((changed(camera(old, rng), camera(img, rng)), f["out"], "、".join(diff)))
            last[f["room"]] = (f, img)
    print("同じ景色", len(same), "組、物が変わった", len(real), "組")
    raw = [float((np.abs(small(camera(cv2.imread(f"{folder}/{o}"), rng)) - small(camera(cv2.imread(f"{folder}/{o}"), rng))).max(2) > 5).mean()) for _, o, _ in same[:20]]; print("補正なしで『違う』ピクセル 中央値", round(float(np.median(raw)), 2))
    for t in (1, 2, 3, 4, 6): print(f"{t}区画以上で呼ぶ: 変化に気づく {sum(r[0][0] >= t for r in real)}/{len(real)} 無駄に呼ぶ {sum(r[0][0] >= t for r in same)}/{len(same)}")
    print("気づかない", [(r[1], r[2], r[0][0]) for r in real if r[0][0] < 2])
if __name__ == "__main__": main(sys.argv[1])
