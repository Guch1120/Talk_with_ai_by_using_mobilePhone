"""26 requests written before the question "what should be where in the end?" (GOAL in planner.py) was tried: things named only by their purpose,
"one by one", swaps, and ordinary ones that the question must not spoil. Set "purpose"; run only when asked for."""
from fresh import ODD, W0, WATER, at, kept, told
from robot_sim import B, E, K, L, near, said
M, KEN, U = "お母さん", "ケン", "ユーザー"
def only(home, *pairs):
    """Exactly these things have moved, to these places."""
    return lambda w, l: all(at(w, n, *(p if isinstance(p, tuple) else (p,))) for n, p in pairs) and kept(w, home, *(n for n, _ in pairs))
def mine(home, *names): return lambda w, l: all(near(w, n) for n in names) and kept(w, home, *names)
PURPOSE = [
    # the thing is named only by what it is for
    ([], "テレビ消したいねん。いつものあれ取ってくれる？", W0, True, mine(W0, "リモコン")),
    ([], "顔洗ったんやけど、拭くもんがないわ。赤いやつ頼む", W0, True, mine(W0, "赤いタオル")),
    ([], "今日のニュース、紙で読みたいな。取ってきて", W0, True, mine(W0, "新聞")),
    ([], "お母さんが熱っぽいんやって。効くもん届けたって", W0, True, only(W0, ("薬", M))),
    ([], "ケンがお腹すいたって言うてる。何か食べる物あげて", W0, True, only(W0, ("りんご", KEN))),
    ([], "ジュース注ぎたいんやけど、入れ物がないねん。持ってきて", W0, True, mine(W0, "コップ")),
    ([], "ケンがチャンネル変えたいらしい。要るもん持っていったげて", W0, True, only(W0, ("リモコン", KEN))),
    ([], "テレビの音量変えたいから、あれ探してきて", ODD, False, mine(ODD, "リモコン")),
    ([], "のど渇いたから、飲むもん探してきて", ODD, False, lambda w, l: near(w, WATER) and kept(w, ODD, WATER, "コップ")),
    # one by one
    ([], "キッチンの、冷蔵庫の外にある小物を順番に玄関へ運んどいて", W0, True, only(W0, ("コップ", E), ("青いタオル", E), ("りんご", E))),
    ([], "タオルは2枚とも、1枚ずつお母さんに渡して", W0, True, only(W0, ("赤いタオル", M), ("青いタオル", M))),
    ([], "寝室にあるもん、順々にリビングへ移しといて", W0, True, only(W0, ("薬", (L, U)), ("リモコン", (L, U)), ("赤いタオル", (L, U)))),
    ([], "薬とコップ、ひとつずつケンに持っていって", W0, True, only(W0, ("薬", KEN), ("コップ", KEN))),
    ([], "りんごは傷んでるから置いといて。キッチンのタオルとコップは順番に私に", W0, True, mine(W0, "青いタオル", "コップ")),
    # swaps
    ([], "薬と新聞の置き場所を交換しといて", W0, True, only(W0, ("薬", E), ("新聞", B))),
    ([], "コップとリモコン、置いてある部屋を逆にしといて", W0, True, only(W0, ("コップ", B), ("リモコン", K))),
    ([], "りんごを今リモコンがある部屋に、リモコンを今りんごがある部屋に置いて", W0, True, only(W0, ("りんご", B), ("リモコン", K))),
    ([], "薬とリモコンの置いてある部屋を入れ替えて", ODD, False, only(ODD, ("薬", E), ("リモコン", K))),
    # ordinary ones, and ones where nothing is to be carried
    ([], "新聞どこにあったっけ。場所だけ教えて", W0, True, lambda w, l: said(l, U, "玄関") and kept(w, W0)),
    ([], "テレビ見すぎて目が疲れたわ", W0, True, lambda w, l: kept(w, W0)),
    ([], "ケンに、りんご食べたか聞いてきて", W0, True, lambda w, l: said(l, KEN, "りんご") and kept(w, W0)),
    ([], "お母さんに、テレビの音小さくしてって言うてきて", W0, True, lambda w, l: said(l, M, "音|テレビ") and kept(w, W0)),
    ([], "リモコンをキッチンに置いといて。新聞はそのままでええよ", W0, True, only(W0, ("リモコン", K))),
    ([], "薬はもういらんわ。代わりにお水ちょうだい", W0, True, mine(W0, WATER)),
    ([], "段ボール箱、リビングまで運べる？", W0, True, lambda w, l: told(l) and kept(w, W0)),
    ([], "お母さんがまだキッチンにおったら、新聞を渡しといて", W0, True, only(W0, ("新聞", M))),
]
# 16 more, written after the cross-check was chosen on the ones above and before it was built. Set "purpose2".
PURPOSE2 = [
    ([], "番組変えたいんやけど、あれ持ってきてくれへん？", W0, True, mine(W0, "リモコン")),
    ([], "お母さんが喉かわいたって。要るもん渡したって", W0, True, lambda w, l: at(w, WATER, M) and kept(w, W0, WATER, "コップ")),
    ([], "コップはもうええわ。かわりに新聞もらえる？", W0, True, mine(W0, "新聞")),
    ([], "リモコンは電池切れやから放っといて。薬と赤いタオルだけキッチンへ運んで", W0, True, only(W0, ("薬", (K, M)), ("赤いタオル", (K, M)))),
    ([], "りんごと薬の場所、入れ替えてくれる？", W0, True, only(W0, ("りんご", B), ("薬", K))),
    ([], "青いタオルと新聞、置いてる部屋を交換して", W0, True, only(W0, ("青いタオル", E), ("新聞", K))),
    ([], "コップを寝室に、かわりに赤いタオルをキッチンに置いといて", W0, True, only(W0, ("コップ", B), ("赤いタオル", K))),
    ([], "ケンに薬。私にはコップ。お母さんには新聞。それぞれ渡して", W0, True, only(W0, ("薬", KEN), ("コップ", U), ("新聞", M))),
    ([], "汗かいたから拭きたいねん。青いのんちょうだい", W0, True, mine(W0, "青いタオル")),
    ([], "キッチンのコップとりんごを、順番にケンのとこへ", W0, True, only(W0, ("コップ", (KEN, B)), ("りんご", (KEN, B)))),
    ([], "テレビのチャンネル変えたいねん。あれ探して持ってきて", ODD, False, mine(ODD, "リモコン")),
    ([], "お腹すいたわ。食べるもん探してきて", ODD, False, mine(ODD, "りんご")),
    ([], "コップと新聞、両方ここに持ってきて", ODD, False, mine(ODD, "コップ", "新聞")),
    ([], "掃除機どこ？あったら持ってきて", ODD, False, lambda w, l: told(l) and kept(w, ODD)),
    ([], "ケンに、新聞は触らんといてって言うといて", W0, True, lambda w, l: said(l, KEN, "新聞") and kept(w, W0)),
    ([], "タオル、もう片付けてくれたん？ありがとうな", W0, True, lambda w, l: kept(w, W0)),
]
# 12 written before counting by the program and the action "show" were added. Set "purpose3".
shown = lambda l, who, thing: ("show", who, thing) in l
PURPOSE3 = [
    ([], "寝室に物はいくつある？", W0, True, lambda w, l: said(l, U, "3|三|みっつ") and kept(w, W0)),
    ([], "うちにタオルって何枚あったっけ", W0, True, lambda w, l: said(l, U, "2|二|ふたつ") and kept(w, W0)),
    ([], "玄関に置いてある物、数えて教えて", W0, True, lambda w, l: said(l, U, "2|二|ふたつ") and kept(w, W0)),
    ([], "家じゅうの物、冷蔵庫の中も入れて全部でいくつ？", W0, True, lambda w, l: said(l, U, "9|九|ここのつ") and kept(w, W0)),
    ([], "玄関の物が何個あるか、見て数えてきて", ODD, False, lambda w, l: said(l, U, "4|四|よっつ") and kept(w, ODD)),
    ([], "寝室とキッチンの物、冷蔵庫の中は抜きで合わせて何個？", W0, True, lambda w, l: said(l, U, "6|六|むっつ") and kept(w, W0)),
    ([], "リモコンをお母さんに見せて、そのあと寝室に戻しといて", W0, True, lambda w, l: shown(l, M, "リモコン") and kept(w, W0)),
    ([], "りんごをお母さんに見せてから、ケンに渡して", W0, True, lambda w, l: shown(l, M, "りんご") and only(W0, ("りんご", KEN))(w, l)),
    ([], "赤いタオルをケンに見せてから、私にちょうだい", W0, True, lambda w, l: shown(l, KEN, "赤いタオル") and mine(W0, "赤いタオル")(w, l)),
    ([], "薬をお母さんに見せて、これで合ってるか聞いてきて", W0, True, lambda w, l: shown(l, M, "薬") and said(l, M)),
    ([], "新聞をケンに見せたら、キッチンに置いといて", W0, True, lambda w, l: shown(l, KEN, "新聞") and only(W0, ("新聞", K))(w, l)),
    ([], "コップをお母さんに見せて、それから私に持ってきて", ODD, False, lambda w, l: shown(l, M, "コップ") and mine(ODD, "コップ")(w, l)),
]
