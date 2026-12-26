"""What the picture tests share."""
import base64
THINGS = ["コップ", "新聞", "薬", "リモコン", "赤いタオル", "青いタオル", "りんご", "段ボール箱", "水のペットボトル"]
def picture(path): return dict(type="image_url", image_url=dict(url="data:image/jpeg;base64," + base64.b64encode(open(path, "rb").read()).decode()))
def visible(f):
    """The big box stands on the floor: only the view from the door shows it, and not in the living room."""
    return [x for x in f["things"] if x != "段ボール箱" or f["view"] == "door" and f["room"] != "リビング"] + f["inside"]
