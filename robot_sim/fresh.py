"""More requests for planner.py, written before the prompt and the grammar were changed to be shorter and stricter.

They mix conditions, two things for one hand, everyday hints and things that cannot be done. Used as the set "fresh".
"""
import re
import recovery as rc
import robot_sim as rs
import unknown as un
from robot_sim import B, E, K, L, asked, near, said

ODD, W0 = un.HOMES["odd"], rs.W0

def kept(w, home, *moved):
    return all(at == home["obj"][n] for n, at in w["obj"].items() if n not in moved)

told = lambda l: said(l, "ユーザー") or asked(l)
at = lambda w, n, *places: w["obj"][n] in places
WATER = "水のペットボトル"
# conversation so far, request, home, whether the robot was told where things are, goal
FRESH = [
    ([], "薬とコップ、両方持ってきて", W0, True, lambda w, l: near(w, "薬") and near(w, "コップ") and kept(w, W0, "薬", "コップ")),
    ([], "段ボール箱とお水、持てる方だけ寝室に運んで", W0, True, lambda w, l: at(w, WATER, B, "ケン") and kept(w, W0, WATER)),
    ([], "玄関にある物で、持てる物だけリビングに持ってきて", W0, True, lambda w, l: near(w, "新聞") and kept(w, W0, "新聞")),
    ([], "ケンが寝室におったらりんご渡して。おらんかったらキッチンに置いといて", W0, True, lambda w, l: at(w, "りんご", "ケン") and kept(w, W0, "りんご")),
    ([], "新聞はお母さんに渡して、リモコンは私にちょうだい", W0, True, lambda w, l: at(w, "新聞", "お母さん") and near(w, "リモコン")),
    ([], "キッチンのタオルは触らんといて。寝室のタオルを持ってきて", W0, True, lambda w, l: near(w, "赤いタオル") and kept(w, W0, "赤いタオル")),
    ([], "薬持ってきて。ついでに冷蔵庫のお水も", W0, True, lambda w, l: near(w, "薬") and near(w, WATER)),
    ([], "ケンにお水、お母さんに薬を渡してきて", W0, True, lambda w, l: at(w, WATER, "ケン") and at(w, "薬", "お母さん")),
    ([], "赤いタオルを玄関に置いて、そのあとお母さんに置いといたって伝えて", W0, True, lambda w, l: at(w, "赤いタオル", E) and said(l, "お母さん")),
    ([], "キッチンに出てる物、コップ以外は全部リビングに持ってきて", W0, True, lambda w, l: near(w, "りんご") and near(w, "青いタオル") and at(w, "コップ", K)),
    ([], "なんか飲み物持ってきて", W0, True, lambda w, l: near(w, WATER) and kept(w, W0, WATER, "コップ")),
    ([], "あの本、お母さんに返しといて", W0, True, lambda w, l: told(l) and kept(w, W0)),
    ([], "ソファを寝室に動かして", W0, True, lambda w, l: told(l) and kept(w, W0)),
    ([], "おばあちゃんに電話しといて", W0, True, lambda w, l: told(l) and kept(w, W0)),
    ([("薬持ってきて", "お薬をお持ちしました。")], "それ飲むから、お水もほしいな", W0, True, lambda w, l: near(w, WATER) and kept(w, W0, WATER, "薬", "コップ")),
    ([("りんご持ってきて", "わかりました。")], "ごめん、りんごじゃなくて新聞。私じゃなくてケンに渡して", W0, True, lambda w, l: at(w, "新聞", "ケン") and kept(w, W0, "新聞")),
    ([], "雨降ってきたなあ", W0, True, lambda w, l: kept(w, W0) and not any(e[0] == "pick" for e in l)),
    ([], "薬とリモコン持ってきて", ODD, False, lambda w, l: near(w, "薬") and near(w, "リモコン") and kept(w, ODD, "薬", "リモコン")),
    ([], "青いタオルをケンに渡して、赤いタオルはお母さんに渡して", ODD, False, lambda w, l: at(w, "青いタオル", "ケン") and at(w, "赤いタオル", "お母さん")),
    ([], "お母さんに、りんご食べていいか聞いてきて", ODD, False, lambda w, l: said(l, "お母さん", "りんご|リンゴ") and kept(w, ODD)),
    ([], "りんごとお水、どっちも寝室に置いといて", W0, False, lambda w, l: at(w, "りんご", B, "ケン") and at(w, WATER, B, "ケン")),
    ([], "玄関にあるタオルをリビングに持ってきて", ODD, False, lambda w, l: near(w, "赤いタオル") and kept(w, ODD, "赤いタオル")),
    ([], "冷蔵庫の中に何があるか見てきて教えて", W0, False, lambda w, l: said(l, "ユーザー", "水|ペットボトル") and kept(w, W0)),
]
