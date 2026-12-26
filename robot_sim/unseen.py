"""24 requests written before any training and used only to test it (set "unseen"). About half are of a kind that
train/make_home.py never makes: counting, swapping, "the last one", orders with a reason, two conditions at once."""
import recovery as rc
import robot_sim as rs
from fresh import ODD, W0, WATER, at, kept, told
from robot_sim import B, E, K, L, asked, near, said
M, KEN, U = "お母さん", "ケン", "ユーザー"
any_said = lambda l, who, pat: said(l, who, pat)
UNSEEN = [
    # kinds that training has, with other words
    ([], "コップはケンに、りんごはお母さんにあげて", W0, True, lambda w, l: at(w, "コップ", KEN) and at(w, "りんご", M)),
    ([], "段ボール箱と新聞やったら、軽いんはどっち？軽い方をお母さんに渡しといて", W0, True, lambda w, l: at(w, "新聞", M) and kept(w, W0, "新聞")),
    ([], "頭が痛いねん。何か効くもの取ってきてくれへん？", W0, True, lambda w, l: near(w, "薬") and kept(w, W0, "薬", WATER, "コップ")),
    ([], "手を拭きたいから、赤い方の布ちょうだい", W0, True, lambda w, l: near(w, "赤いタオル") and kept(w, W0, "赤いタオル")),
    ([], "もしお母さんが寝室におったら薬を渡して。おらんかったら私がもらうわ", W0, True, lambda w, l: near(w, "薬") and kept(w, W0, "薬")),
    ([], "寝室の物は薬だけ残して、あとはキッチンに運んで", W0, True, lambda w, l: at(w, "リモコン", K) and at(w, "赤いタオル", K) and kept(w, W0, "リモコン", "赤いタオル")),
    ([], "ケンが今どの部屋におるか見つけて教えて", ODD, False, lambda w, l: said(l, U, "玄関") and kept(w, ODD)),
    ([], "喉かわいたって、ケンが言うてたで。なんか持っていったって", W0, True, lambda w, l: at(w, WATER, KEN) and kept(w, W0, WATER, "コップ")),
    ([], "玄関に何が置いてあるか見て、教えてくれる？", ODD, False, lambda w, l: said(l, U, "リモコン") and said(l, U, "りんご") and kept(w, ODD)),
    ([], "ケンに薬、それからお母さんにリモコンを届けて", ODD, False, lambda w, l: at(w, "薬", KEN) and at(w, "リモコン", M)),
    ([], "掃除機持ってきて", W0, False, lambda w, l: told(l) and kept(w, W0)),
    ([("コップ持ってきて", "お持ちしました。")], "助かるわ。ほな、ちょっと休んどいて", W0, True, lambda w, l: kept(w, W0)),
    # kinds that training does not have
    ([], "キッチンにある物、冷蔵庫の中も入れて全部で何個か教えて", W0, True, lambda w, l: said(l, U, "4|四|よっつ") and kept(w, W0)),
    ([], "赤いタオルと青いタオルの場所を入れ替えといて", W0, True, lambda w, l: at(w, "赤いタオル", K) and at(w, "青いタオル", B) and kept(w, W0, "赤いタオル", "青いタオル")),
    ([], "新聞をお母さんに見せて、そのあと私のところに持ってきて", W0, True, lambda w, l: near(w, "新聞") and ("move", K) in l and kept(w, W0, "新聞")),
    ([], "ケンが起きてるか声をかけてきて。ついでに薬もケンのところに置いてきて", W0, True, lambda w, l: said(l, KEN) and at(w, "薬", KEN, B)),
    ([], "食べられる物を1つだけ、ケンに持っていって", W0, True, lambda w, l: at(w, "りんご", KEN) and kept(w, W0, "りんご")),
    ([], "飲み物以外で、キッチンにある物を1つだけ持ってきて", W0, True, lambda w, l: sum(near(w, n) for n in ("コップ", "青いタオル", "りんご")) == 1 and at(w, WATER, "冷蔵庫")),
    ([], "お母さんに新聞いるか聞いて、そのまま私に報告して。新聞はまだ運ばんでいいで", W0, True, lambda w, l: said(l, M, "新聞") and said(l, U) and kept(w, W0)),
    ([], "リモコンは壊れてるから触らんといて。寝室のほかの小物を1つずつこっちに頼むわ", W0, True, lambda w, l: near(w, "薬") and near(w, "赤いタオル") and kept(w, W0, "薬", "赤いタオル")),
    ([], "りんごをケンに渡して、ケンに「歯磨きしてね」って言うて、最後に私に終わったって教えて", W0, True, lambda w, l: at(w, "りんご", KEN) and said(l, KEN, "歯") and said(l, U)),
    ([], "人がおらん部屋に、赤いタオルを置いといて", W0, True, lambda w, l: at(w, "赤いタオル", E) and kept(w, W0, "赤いタオル")),
    ([], "タオルはどれも動かさんといて。寝室の薬だけお母さんとこへ", W0, True, lambda w, l: at(w, "薬", M) and kept(w, W0, "薬")),
    ([("お水をケンに渡して", "ケンに渡しました。")], "ケンが喜んでたって？よかったわ", W0, True, lambda w, l: kept(w, W0)),
]
