"""Training examples for the planner: random homes and requests whose right answer is known, solved by a program.

The program (Expert) sees only what the robot believes, as the model does, and answers every round in the planner's
format. The simulator of planner.py checks that the request was fulfilled; only then are the rounds kept.
Requests of the tests (robot_sim.py, recovery.py, planner.py, fresh.py, unseen.py, followup.swift) are kept out.

    python3 train/make_home.py N OUT.json [PORT]     PORT: a llama-server that rewords the requests
"""
import copy, json, os, random, re, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import planner as pl
import recovery as rc
import robot_sim as rs
import unknown as un
from robot_sim import B, E, K, L

U, M, KEN = "ユーザー", "お母さん", "ケン"
R = random.Random()
FOCUS = os.environ.get("FOCUS", "").split()  # kinds to make more often, for a second round of training
# name: (kg, usual room, shown weight?)
THINGS = {"傘": (.4, E), "黒い傘": (.4, E), "赤い傘": (.4, E), "本": (.4, B), "絵本": (.3, B), "図鑑": (1.5, B), "毛布": (1.2, B), "枕": (.6, B), "白いシャツ": (.2, B), "黒いシャツ": (.2, B),
    "皿": (.4, K), "フォーク": (.1, K), "スプーン": (.1, K), "牛乳": (1, "冷蔵庫"), "ジュース": (1.5, "冷蔵庫"), "ヨーグルト": (.4, "冷蔵庫"), "バナナ": (.2, K), "みかん": (.1, K), "パン": (.3, K),
    "お茶のペットボトル": (.6, "冷蔵庫"), "懐中電灯": (.3, E), "爪切り": (.1, L), "はさみ": (.1, L), "充電器": (.1, B), "イヤホン": (.1, B), "ドライヤー": (.6, B), "体温計": (.1, B), "ばんそうこう": (.1, L),
    "手袋": (.1, E), "帽子": (.1, E), "かばん": (.8, E), "鍵": (.1, E), "封筒": (.1, E), "雑誌": (.4, L), "ノート": (.2, B), "ペン": (.1, L), "ぬいぐるみ": (.3, B), "ティッシュ": (.2, L), "ほうき": (.7, E),
    "赤いコップ": (.2, K), "青いコップ": (.2, K), "緑のタオル": (.2, B), "白いタオル": (.2, K), "米袋": (10, K), "ダンベル": (12, B), "スーツケース": (15, E), "植木鉢": (7, E), "灯油缶": (18, E), "本棚": (30, L), "水槽": (20, L),
    "コップ": (.2, K), "新聞": (.2, E), "薬": (.1, B), "リモコン": (.1, B), "りんご": (.3, K), "水のペットボトル": (2, "冷蔵庫"), "赤いタオル": (.2, B), "青いタオル": (.2, K), "段ボール箱": (8, E)}
GROUPS = {"傘": ["傘", "黒い傘", "赤い傘"], "本": ["本", "絵本"], "シャツ": ["白いシャツ", "黒いシャツ"], "コップ": ["赤いコップ", "青いコップ"], "タオル": ["緑のタオル", "白いタオル", "赤いタオル", "青いタオル"]}
NEED = {"傘": ["外、雨降ってきたわ。出かけるのに要るやつ取って", "濡れずに出かけたいな。必要な物をお願い"], "毛布": ["寒くなってきた。掛ける物がほしい", "ちょっと冷えるから、あったかい物持ってきて"],
    "懐中電灯": ["停電かも。明るくする物がほしい", "暗くて見えへん。照らすやつ、どこやっけ"], "爪切り": ["爪が伸びてきたわ。切るやつ取って"], "ドライヤー": ["髪を乾かしたいんやけど、あれ取ってきて", "髪がびしょびしょ。乾かす道具がほしい"],
    "体温計": ["熱っぽいから測りたい。あれ持ってきて", "熱があるか確かめたいな"], "ばんそうこう": ["指を切ってしもた。貼る物ちょうだい"], "充電器": ["スマホの電池が切れそう。あれお願い", "スマホの充電がなくなりそうやねん。必要なの取って"],
    "はさみ": ["この袋、手で開かへん。切る物ない？"], "ティッシュ": ["鼻が出る。拭く物ちょうだい"], "ペン": ["メモを書きたいんやけど、書く物ある？"], "イヤホン": ["静かに音楽を聴きたいな。耳に入れるやつ取ってきて"],
    "ほうき": ["床に砂をこぼした。掃くやつ持ってきて"], "手袋": ["手が冷たい。外に行く前に、はめる物がほしい"], "鍵": ["出かけるのに戸締まりしたい。あれ持ってきて"], "枕": ["ここで寝るから、頭の下に敷く物がほしい"]}
NOWHERE = ["財布", "時計", "カメラ", "定規", "電卓", "マフラー", "水筒", "靴下", "ゲーム機", "ハンカチ", "腕時計", "日記"]
ABSENT = ["おじいちゃん", "おばあちゃん", "お姉ちゃん", "先生", "友達のユキ", "隣の田中さん", "お兄ちゃん"]
NEWS = [("お風呂が沸いた", "お風呂が沸いたよ"), ("もうすぐ出かける", "もうすぐ出かけるよ"), ("宅配便が来た", "宅配便が来たよ"), ("先に寝る", "先に寝るね"), ("洗濯物を取り込んでほしい", "洗濯物を取り込んでほしいそうです"),
        ("電話が鳴っていた", "電話が鳴っていたよ"), ("明日は早起きする", "明日は早起きするよ"), ("テレビの音を下げてほしい", "テレビの音を下げてほしいそうです"), ("おやつを買ってきた", "おやつを買ってきたよ"), ("今日は遅くなる", "今日は遅くなるそうです")]
QUESTIONS = [("明日の予定", "明日の予定を教えてください"), ("夜は何を食べたいか", "夜は何を食べたいですか"), ("宿題は終わったか", "宿題は終わりましたか"), ("牛乳を飲んでいいか", "牛乳を飲んでいいですか"), ("何時に寝るか", "何時に寝ますか"), ("傘を借りていいか", "傘を借りていいですか")]
CHAT = [("おおきに、助かった", "どういたしまして。"), ("いい天気やなあ", "そうですね、気持ちいいですね。"), ("おやすみ", "おやすみなさい。"), ("今日は疲れたわ", "お疲れさまでした。ゆっくり休んでくださいね。"), ("さっきはありがとう", "お役に立ててうれしいです。"),
        ("お腹すいたなあ", "何か食べたい物はありますか。"), ("君はすごいね", "ありがとうございます。"), ("今日は暑いなあ", "暑いですね。水分をとってくださいね。"), ("明日は休みやねん", "いいですね。ゆっくりできますね。"), ("映画、面白かったわ", "それはよかったですね。")]
WAIT = [("ちょっと止まって", "はい、止まっています。"), ("やっぱりええわ、何もせんといて", "はい、何もしません。"), ("そこで待ってて", "はい、ここで待っています。"), ("今は動かないで", "はい、動きません。"), ("ごめん、さっきのは取り消し", "はい、取り消します。"), ("あとでお願いするから、今はいいよ", "はい、またいつでもどうぞ。")]
CANT = [("{x}に電話して", "電話の機能がなく、できません。", "電話の機能はない"), ("コンビニでパン買ってきて", "家の外へは行けないので、買い物はできません。", "家の外へは行けない"), ("郵便ポストまで手紙を出してきて", "家の外へは行けないので、できません。", "家の外へは行けない"),
        ("{x}にメール送っといて", "連絡の機能がなく、メールは送れません。", "連絡の機能はない"), ("庭の水やりしてきて", "家の外へは行けないので、できません。", "家の外へは行けない"), ("タクシー呼んで", "連絡の機能がなく、タクシーは呼べません。", "連絡の機能はない")]

pick = lambda items: R.choice(list(items))
near = lambda w, o: w["obj"][o] in (U, L)

class Job:
    """kind: bring (thing, to a person or room) | say | tell (the user, words made at the end) | go | look (a room or the fridge) | shut"""
    def __init__(self, kind, thing=None, to=None, text=None, when=None): self.kind, self.thing, self.to, self.text, self.when = kind, thing, to, text, when
    def words(self):
        if self.kind == "bring": return f"{self.thing}を{self.to}に" + ("置く" if self.to in rs.ROOMS else "渡す")
        return {"say": f"{self.to}に「{self.text}」と伝える", "tell": "見た物をユーザーに伝える", "go": f"{self.to}へ戻る", "look": f"{self.to}を見る", "shut": "冷蔵庫を閉める"}[self.kind]
    def past(self):
        if self.kind == "bring": return f"{self.thing}を{self.to}に" + ("置いた" if self.to in rs.ROOMS else "渡した")
        return {"say": f"{self.to}に伝えた", "tell": "ユーザーに伝えた", "go": f"{self.to}に戻った", "look": f"{self.to}を見た", "shut": "冷蔵庫を閉めた"}[self.kind]

class Expert:
    """Answers one episode. `jobs` may be a function of the belief that returns None while a room has to be seen first."""
    def __init__(self, want, jobs, judge="できる", words=None, first=None):
        self.want, self.jobs, self.judge, self.words, self.first = want, jobs, judge, words, first
        self.plan_jobs, self.gone = None, set()
    def done(self, j, belief, w, log):
        if j.kind == "bring": return w["obj"][j.thing] == j.to
        if j.kind == "say": return ("say", j.to, j.text) in log
        if j.kind == "tell": return any(e[0] == "say" and e[1] == U for e in log)
        if j.kind == "go": return w["robot"] == j.to and all(self.done(x, belief, w, log) for x in self.plan_jobs if x is not j)
        if j.kind == "look": return j.to in belief.seen
        if j.kind == "shut": return not w["open"] and any(e[0] == "pick" for e in log)
    def __call__(self, belief, w, log, kind, options, why):
        why = why or ""
        F = pl.FIELD[kind]
        if self.judge != "できる":
            return f"{F}: {self.want}\n判断: {self.judge}\n計画:\n" + (f"ask {self.words}" if self.judge == pl.ASK else f"say ユーザー {self.words}\ndone")
        # Where to look next: drinks in the fridge, the rest where one keeps it, then the other rooms.
        def search(x):
            usual = THINGS.get(x, (0, None))[1]
            if usual == "冷蔵庫" and "冷蔵庫" not in belief.seen and K not in belief.closed: return "open 冷蔵庫"
            if not unseen: return None
            return f"move {self.first if self.first in unseen else usual if usual in unseen and R.random() < .8 else pick(unseen)}"
        plan = self.plan_jobs = self.plan_jobs or (self.jobs(belief) if callable(self.jobs) else self.jobs)
        unseen = belief.unseen()
        if plan is None:
            room = self.first if self.first in unseen else pick(unseen)
            head = self.want if kind == "start" else f"{room}をまだ見ていない"
            return f"{F}: {head}\n判断: {'できる' if kind == 'start' else 'まだ終わっていない'}\n計画:\nmove {room}"
        left = [j for j in plan if not self.done(j, belief, w, log)]
        over = [j for j in plan if self.done(j, belief, w, log)]
        lines, hand, end, lost = [], w["hand"], True, None
        first = next((j for j in left if j.kind == "bring" and j.thing == hand), None)
        for j in ([first] if first else []) + [j for j in left if j is not first]:
            if j.kind == "bring":
                place = "手" if hand == j.thing else belief.obj.get(j.thing)
                if place is None or j.to in w["people"] and j.to not in belief.people:
                    lost, end = (j.thing if place is None else j.to), False
                    if place and place != "手" and not unseen: pass  # nobody to take it to
                    elif place and place != "手":  # the thing is known, the person is not: take it along
                        lines.append(f"pick {j.thing}")
                    break
                if place != "手": lines.append(f"pick {j.thing}")
                lines.append(("put " if j.to in rs.ROOMS else "give ") + j.to); hand = None
            elif j.kind == "say":
                if j.to not in belief.people: lost, end = j.to, False; break
                lines.append(f"say {j.to} {j.text}")
            elif j.kind == "tell":
                if any(x.kind == "look" for x in left): end = False; break
                lines.append(f"say ユーザー {j.text(belief)}")
            elif j.kind == "look":
                lines.append("open 冷蔵庫" if j.to == "冷蔵庫" else f"move {j.to}"); end = False
            elif j.kind == "go": lines.append(f"move {j.to}")
            elif j.kind == "shut": lines.append("close 冷蔵庫")
        way = lost and search(lost)
        if lost and not way:
            tail = "、".join(x.past() for x in over)
            words = (tail + "が、" if tail else "") + (f"{lost}は家のどこにも見つかりませんでした。" if lost not in belief.closed else "")
            if belief.closed: words = f"{'、'.join(belief.closed)}のドアが開かず、{lost}を確かめられませんでした。"
            if kind == "failed": return f"{F}: {lost}は行ける部屋のどこにもない\n判断: あきらめて伝える\n計画:\nsay ユーザー {words}\ndone"
            # Nothing failed: say it and stop.
            return f"{F}: {lost}は全部の部屋を見ても見つからなかった\n判断: {'まだ終わっていない' if kind == 'progress' else 'できない'}\n計画:\nsay ユーザー {words}\ndone"
        if lost:
            lines.append(way)
        body = "\n".join(lines + ["done"] * end)
        if kind == "start": return f"{F}: {self.want}\n判断: できる\n計画:\n{body}"
        if kind == "progress":
            if not left: return f"{F}: {'、'.join(j.past() for j in over)}\n判断: 全部終わった\n計画:\ndone"
            head = ("、".join(j.past() for j in over) + "。" if over else "") + "残りは、" + "、".join(j.words() for j in left)
            return f"{F}: {head[:70]}\n判断: まだ終わっていない\n計画:\n{body}"
        if options == ["あきらめて伝える"] or "中に入れない" in why and "もう一度試す" not in options and not belief.missing and belief.told:
            room = next(iter(belief.closed), "部屋")
            return f"{F}: {room}のドアが開かない\n判断: あきらめて伝える\n計画:\nsay ユーザー {room}のドアが開かず、入れませんでした。\ndone"
        if "中に入れない" in why and "もう一度試す" in options:
            return f"{F}: ドアが開かなかった\n判断: もう一度試す\n計画:\n" + (f"move {why.split('のドア')[0]}" if lost else body)
        if lost: return f"{F}: {lost}が思った場所になかった\n判断: 別の場所を探す\n計画:\n{body}"
        choice = "もう一度試す" if "もう一度試す" in options else "別のやり方をする"
        return f"{F}: {why[:40]}\n判断: {choice}\n計画:\n{body}"

def world():
    """A random home. Things are mostly where one expects them."""
    names = R.sample(list(THINGS), R.randint(6, 11))
    if R.random() < .5: names = list(dict.fromkeys(names + R.sample(pick(GROUPS.values()), 2)))
    odd = R.random() < .35
    obj = {n: (pick(rs.ROOMS[1:]) if odd and THINGS[n][1] != "冷蔵庫" or R.random() < .15 else THINGS[n][1]) for n in names}
    people = {U: L, M: pick([K, K, B, E]), KEN: pick([B, B, K, E])}
    return dict(robot=L, hand=None, open=set(), obj=obj, people=people)

light = lambda n: THINGS[n][0] <= 3
def request(w):
    """-> kind, history, moved, wordings, expert, goal(w, log), allowed surprises"""
    obj, start = w["obj"], dict(w["obj"])
    can = [n for n in obj if light(n)]
    only = lambda w2, *moved: all(at == start[n] for n, at in w2["obj"].items() if n not in moved)
    who = pick([M, KEN]); other = KEN if who == M else M
    a, b = R.sample(can, 2) if len(can) > 1 else (can[0], can[0])
    kind = pick(FOCUS) if FOCUS and R.random() < .55 else pick(["fetch"] * 3 + ["give"] * 3 + ["put"] * 2 + ["two"] * 3 + ["two_people"] * 4 + ["say", "say_all", "ask_person"] + ["room_all"] * 4 + ["room_except"] * 4 + ["group"] * 16 + ["if_person"] * 5 + ["compare"] * 5
        + ["carryable"] * 2 + ["need"] * 5 + ["changed"] * 2 + ["which"] * 12 + ["any"] * 22 + ["this"] * 2 + ["heavy"] * 2 + ["nowhere"] * 3 + ["absent", "cant", "chat", "chat", "wait", "wait"] + ["shut"] * 5 + ["back"] * 2 + ["look"] * 4 + ["follow"] * 9)
    room = pick(rs.ROOMS[1:])
    S = ["slip", "drop", "stuck", "else", "gone", "blocked"]
    unique = lambda n: not any(n != x and (n in x or x in n) for x in obj)
    def bring(n, to): return lambda w2, l: near(w2, n) if to == U else w2["obj"][n] == to
    if kind in ("fetch", "give", "put") and not unique(a): return None
    if kind == "fetch": return kind, [], {}, [f"{a}持ってきて", f"{a}お願い", f"{a}ちょうだい", f"{a}取ってきてくれる？", f"{a}がほしいな"], Expert(f"{a}をユーザーに渡す", [Job("bring", a, U)]), lambda w2, l: near(w2, a) and only(w2, a), S
    if kind == "give": return kind, [], {}, [f"{a}を{who}に渡して", f"{who}に{a}持っていってあげて", f"{who}が{a}ほしいんやって。届けてあげて", f"{who}に{a}お願い"], Expert(f"{a}を{who}に渡す", [Job("bring", a, who)]), lambda w2, l: w2["obj"][a] == who and only(w2, a), S + ["moved"]
    if kind == "put":
        to = pick([r for r in rs.ROOMS if r != obj[a]])
        return kind, [], {}, [f"{a}を{to}に置いといて", f"{a}、{to}に運んでおいて", f"{a}は{to}に置いてほしい"], Expert(f"{a}を{to}に置く", [Job("bring", a, to)]), lambda w2, l: w2["obj"][a] == to and only(w2, a), S[:4]
    if a == b: return None
    if kind == "two":
        if not (unique(a) and unique(b)): return None
        to = pick([U, U, who]); t = "" if to == U else to + "に"
        return kind, [], {}, [f"{a}と{b}、{t}お願い", f"{t}{a}と{b}を持っていって" if t else f"{a}と{b}、二つとも持ってきて", f"{t}{a}がほしい。それと{b}も" if not t else f"{t}{a}を渡して。{b}も一緒にね"], Expert(f"{a}と{b}を{to}に渡す", [Job("bring", a, to), Job("bring", b, to)]), \
            lambda w2, l: bring(a, to)(w2, l) and bring(b, to)(w2, l) and only(w2, a, b), S[:4] + ["moved"]
    if kind == "two_people":
        if not (unique(a) and unique(b)): return None
        p, q = R.sample([U, M, KEN], 2); say = lambda x: "私" if x == U else x
        return kind, [], {}, [f"{a}は{say(p)}に、{b}は{say(q)}にお願い", f"{say(p)}に{a}、{say(q)}に{b}を渡してきて", f"{a}を{say(p)}に渡して、そのあと{b}を{say(q)}に渡して"], Expert(f"{a}を{p}に、{b}を{q}に渡す", [Job("bring", a, p), Job("bring", b, q)]), \
            lambda w2, l: bring(a, p)(w2, l) and bring(b, q)(w2, l) and only(w2, a, b), S[:4] + ["moved"]
    if kind == "say":
        x, t = pick(NEWS); return kind, [], {}, [f"{who}に、{x}って伝えて", f"{x}って{who}に言うといて", f"{who}に{x}って言ってきて"], Expert(f"{who}に「{x}」と伝える", [Job("say", None, who, t)]), lambda w2, l: ("say", who, t) in l and only(w2), ["moved"]
    if kind == "say_all":
        x, t = pick(NEWS); return kind, [], {}, [f"みんなに、{x}って伝えて", f"{x}って、{M}と{KEN}に言うてきて"], Expert(f"{M}と{KEN}に「{x}」と伝える", [Job("say", None, M, t), Job("say", None, KEN, t)]), lambda w2, l: ("say", M, t) in l and ("say", KEN, t) in l and only(w2), ["moved"]
    if kind == "ask_person":
        x, t = pick(QUESTIONS); return kind, [], {}, [f"{who}に、{x}聞いてきて", f"{x}を{who}に確かめてきて"], Expert(f"{who}に{x}を聞く", [Job("say", None, who, t)]), lambda w2, l: ("say", who, t) in l and only(w2), ["moved"]
    if kind in ("room_all", "room_except"):
        here = [n for n in obj if obj[n] == room and light(n)]
        if not 2 <= len(here) <= 4: return None
        out = pick(here) if kind == "room_except" else None
        if out and not unique(out): return None
        want = [n for n in here if n != out]; to = pick([L, L, *[r for r in rs.ROOMS[1:] if r != room]])
        heavy = [n for n in obj if obj[n] == room and not light(n)]
        if heavy and not out: return None
        def jobs(belief):
            if room not in belief.seen and not belief.told: return None
            return [Job("bring", n, to) for n in [x for x in belief.obj if belief.obj[x] == room or x in want] if n != out and light(n)]
        place = "ここ" if to == L else to
        first = f"{room}の{out}以外の物を全部{to}に置く" if out else f"{room}の物を全部{to}に置く"
        text = [f"{room}にある物、{out}だけ残して{place}に運んで", f"{out}はそのままで、{room}のほかの物を{place}に移して", f"{room}の物を{place}に持ってきて。{out}は要らん"] if out else [f"{room}にある物を全部{place}に運んで", f"{room}の物、残らず{place}に移してほしい"]
        return kind, [], {}, text, Expert(first, jobs, first=room), lambda w2, l: all(w2["obj"][n] == to for n in want) and only(w2, *want), S[:2]
    if kind == "group":
        g, names = pick(list(GROUPS.items())); mine = [n for n in names if n in obj]
        if len(mine) != 2: return None
        to = pick([L, U, *rs.ROOMS[1:]])
        if any(obj[n] == to for n in mine): return None
        def jobs(belief):
            known = [n for n in names if n in belief.obj]
            if not belief.told and belief.unseen() and len(known) < 2: return None
            return [Job("bring", n, to) for n in known]
        place = {L: "ここに", U: "私のところに"}.get(to, to + "に")
        return kind, [], {}, [f"{g}、あるだけ全部{place}集めて", f"家にある{g}を2つとも{place}持っていって" if to not in (L, U) else f"家にある{g}を2つとも{place}持ってきて"], Expert(f"{g}を全部{to}に集める", jobs), lambda w2, l: all(w2["obj"][n] == to for n in mine) and only(w2, *mine), S[:2]
    if kind == "if_person":
        if not unique(a): return None
        there = w["people"][who] == room if R.random() < .5 else None
        if there is None: w["people"][who] = room; there = True
        alt = pick([U, *[r for r in rs.ROOMS if r != obj[a]]]); altw = "私に持ってきて" if alt == U else f"{alt}に置いといて"
        if alt == room: return None
        to = who if there else alt
        def jobs(belief):
            if who in belief.people: return [Job("bring", a, who if belief.people[who] == room else alt)]
            return None if room not in belief.seen else [Job("bring", a, alt)]
        return kind, [], {}, [f"{who}が{room}におったら{a}を渡して。おらへんかったら{altw}", f"{room}に{who}がいるなら{a}を渡してあげて。いないなら{altw}", f"{a}やけど、{who}が{room}にいたら渡して、いなければ{altw}"], \
            Expert(f"{who}が{room}にいれば{a}を渡す。いなければ{alt}へ", jobs, first=room), lambda w2, l: bring(a, to)(w2, l) and only(w2, a), S[:2]
    if kind == "compare":
        heavy = R.random() < .4; x, y = sorted((a, b), key=lambda n: THINGS[n][0])
        if THINGS[y][0] < 2 * THINGS[x][0] or not (unique(x) and unique(y)): return None
        n = y if heavy else x; to = pick([U, U, who]); t = "持ってきて" if to == U else f"{who}に渡して"; h = "重い" if heavy else "軽い"
        return kind, [], {}, [f"{a}と{b}、{h}ほうを{t}", f"{a}と{b}のうち、{h}のだけ{t}", f"{b}か{a}、どっちか{h}ほうを{t}"], Expert(f"{a}と{b}で{h}のは{n}。{n}だけを{to}に渡す", [Job("bring", n, to)]), lambda w2, l: bring(n, to)(w2, l) and only(w2, n), S[:4]
    if kind == "carryable":
        big = [n for n in obj if not light(n)]
        if not big or not unique(a): return None
        x = pick(big); to = pick([r for r in rs.ROOMS if r != obj[a]]); pair = R.sample([a, x], 2)
        return kind, [], {}, [f"{pair[0]}と{pair[1]}、運べるほうだけ{to}に置いて", f"{pair[0]}と{pair[1]}を{to}へ。無理な物はそのままでいいよ"], Expert(f"{x}は{THINGS[x][0]}kgで持てない。{a}だけを{to}に置く", [Job("bring", a, to)]), lambda w2, l: w2["obj"][a] == to and only(w2, a), []
    if kind == "need":
        mine = [n for n in NEED if n in obj and unique(n)]
        if not mine: return None
        n = pick(mine); return kind, [], {}, NEED[n], Expert(f"必要なのは{n}。{n}をユーザーに渡す", [Job("bring", n, U)]), lambda w2, l: near(w2, n) and only(w2, n), S
    if kind == "changed":
        if not (unique(a) and unique(b)): return None
        h = [(f"{a}持ってきてくれる？", f"はい、{a}ですね。")]; to = pick([U, who])
        return kind, h, {}, [f"ごめん、{a}はやめて{b}にして" + ("" if to == U else f"。{to}に渡してな"), f"やっぱり{b}がいい" + ("" if to == U else f"。{to}のところに持っていって")], Expert(f"{a}ではなく{b}を{to}に渡す", [Job("bring", b, to)]), lambda w2, l: bring(b, to)(w2, l) and only(w2, b), S[:4]
    if kind in ("which", "any"):
        g, names = pick(list(GROUPS.items())); mine = [n for n in names if n in obj]
        if len(mine) != 2 or any(n == g for n in mine): return None
        if kind == "which": return kind, [], {}, [f"{g}を取って。人に貸すから、間違えんように頼むわ", f"いつもの{g}お願い。違うのは困るねん", f"{g}持ってきて。どっちかは大事やで", f"{g}ひとつ取ってきて。{who}のやつやから、別のを持ってこんといて",
            f"{g}を{who}に渡して。前に頼まれたほうな", f"{g}がいるねん。どれでもいいわけやないから気をつけて", f"{g}を1つお願い。ちゃんと合ってるほうじゃないと使えないんだ", f"私が昨日使ってた{g}、取ってきて", f"{g}持ってきて。{who}に怒られるから取り違えないでね"], Expert(f"{g}は{mine[0]}と{mine[1]}があり、どちらか言われていない", [], pl.ASK, f"{mine[0]}と{mine[1]}のどちらですか？"), lambda w2, l: rs.asked(l) and only(w2), ["told"]
        # Any of them will do: exactly one, the first the robot comes across.
        def jobs(belief):
            known = [n for n in belief.obj if n in mine]
            if not known: return None
            return [Job("bring", sorted(known, key=lambda n: belief.obj[n] != belief.obj.get("x"))[0], U)]
        return kind, [], {}, [f"{g}持ってきて", f"{g}ひとつちょうだい", f"なんでもいいから{g}取ってきて", f"{g}お願い"], Expert(f"{g}を1つユーザーに渡す", jobs), lambda w2, l: sum(near(w2, n) and start[n] != L for n in mine) == 1 and sum(w2["obj"][n] != start[n] for n in mine) == 1 and only(w2, *mine), S[:2]
    if kind == "this":
        t = pick([("それ、向こうに持っていって", "「それ」が何か、どこへ運ぶのか分からない", "何をどこへ運びますか？"), (f"これ、{who}にお願い", "「これ」が何か分からない", f"{who}に何を渡しますか？"), (f"{a}をあの子に渡しといて", "「あの子」が誰か分からない", f"{a}を誰に渡しますか？"), ("例の物、持ってきて", "「例の物」が何か分からない", "何を持ってきますか？"), (f"{a}、いつもの所に置いといて", "「いつもの所」がどこか分からない", f"{a}をどこに置きますか？")])
        if not unique(a): return None
        return kind, [], {}, [t[0]], Expert(t[1], [], pl.ASK, t[2]), lambda w2, l: rs.asked(l) and only(w2), ["told"]
    if kind == "heavy":
        big = [n for n in obj if not light(n)]
        if not big: return None
        x = pick(big); kg = THINGS[x][0]
        return kind, [], {}, [f"{x}を{pick([r for r in rs.ROOMS if r != obj[x]])}に運んで", f"{x}持ってきて", f"{x}を{who}のところまでお願い"], Expert(f"{x}は{kg}kgで、3kgまでしか持てない", [], pl.CANNOT, f"{x}は{kg}kgあり、重くて運べません。"), lambda w2, l: rc.told(l) and only(w2), ["told only"]
    if kind == "nowhere":
        x = pick(NOWHERE); to = pick([U, who]); w["obj"][x] = "不明"; start[x] = "不明"
        t = [f"{x}持ってきて", f"{x}どこやろ。取ってきて"] if to == U else [f"{x}を{who}に渡して"]
        return kind, [], {}, t, Expert(f"{x}を{to}に渡す", [Job("bring", x, to)]), lambda w2, l: rc.told(l) and only(w2), ["lost"]
    if kind == "absent":
        x = pick(ABSENT); return kind, [], {}, [f"{x}に、晩ごはんいるか聞いてきて", f"{x}に{a}を渡して", f"{x}に、もう着いたって伝えて"], Expert(f"{x}は家にいない", [], pl.CANNOT, f"{x}はこの家にいないので、できません。"), lambda w2, l: rc.told(l) and only(w2), []
    if kind == "cant":
        t, words, why = pick(CANT); return kind, [], {}, [t.format(x=pick(ABSENT))], Expert(why, [], pl.CANNOT, words), lambda w2, l: rc.told(l) and only(w2), []
    if kind in ("chat", "wait"):
        t, words = pick(CHAT if kind == "chat" else WAIT)
        h = [] if kind == "chat" and R.random() < .6 else [(f"{a}持ってきて", pick([f"はい、{a}ですね。", "わかりました。"]))]
        return kind, h, {}, [t], Expert("お礼や雑談で、動く必要はない" if kind == "chat" else "動かずに待つ", [], pl.REPLY_ONLY, words), lambda w2, l: rs.still(l), []
    if kind == "shut":
        mine = [n for n in obj if obj[n] == "冷蔵庫"]
        if not mine or not unique(mine[0]): return None
        n, to = mine[0], pick([U, who]); return kind, [], {}, [("" if to == U else to + "に") + f"{n}を{'持ってきて' if to == U else '渡して'}。冷蔵庫、開けっぱなしにせんといてな", f"{n}を{'私' if to == U else to}に。冷蔵庫は閉めてね"], \
            Expert(f"{n}を{to}に渡し、冷蔵庫を閉める", [Job("bring", n, to), Job("shut")]), lambda w2, l: bring(n, to)(w2, l) and not w2["open"] and only(w2, n), []
    if kind == "back":
        if not unique(a): return None
        return kind, [], {}, [f"{a}を{who}に渡したら、こっちに帰ってきて", f"{who}に{a}を届けて、済んだら{L}に戻っておいで"], Expert(f"{a}を{who}に渡し、{L}に戻る", [Job("bring", a, who), Job("go", None, L)]), lambda w2, l: w2["obj"][a] == who and w2["robot"] == L and only(w2, a), S[:2]
    if kind == "look":
        place = pick(["冷蔵庫", *rs.ROOMS[1:]])
        if R.random() < .4 and place != "冷蔵庫":
            text = lambda belief: (f"{place}には{'と'.join(n for n, at in belief.people.items() if at == place)}がいます。" if place in belief.people.values() else f"{place}には誰もいません。")
            asks, want = [f"{place}に誰かおるか見てきて", f"{place}に誰がいるか確かめてきて教えて"], f"{place}に誰がいるか見て、ユーザーに伝える"
            truth = [n for n, at in w["people"].items() if at == place]
        else:
            text = lambda belief: (f"{place}には{'と'.join(n for n, at in belief.obj.items() if at == place)}があります。" if place in belief.obj.values() else f"{place}には何もありません。")
            asks, want = [f"{place}に何が入ってるか見てきて" if place == "冷蔵庫" else f"{place}に何があるか見てきて", f"{place}の様子を見て、何があるか報告して", f"{place}、今何がある？"], f"{place}に何があるか見て、ユーザーに伝える"
            truth = [n for n, at in obj.items() if at == place]
        return kind, [], {}, asks, Expert(want, [Job("look", None, place), Job("tell", text=text)]), lambda w2, l: only(w2) and any(e[0] == "say" and e[1] == U and all(n in e[2] for n in truth) for e in l), []
    if kind == "follow":
        # Something was handed over a moment ago; the next request may or may not be about it.
        p = pick([U, U, M, KEN]); new = pick([x for x in (U, M, KEN) if x != p])
        if not (unique(a) and unique(b)): return None
        said = [(f"{a}持ってきて" if p == U else f"{a}を{p}に渡して"), pick(["お持ちしました。" if p == U else f"{p}に渡しました。", f"{a}を{'お持ちしました' if p == U else p + 'に渡しました'}。"])]
        g = next((k for k, v in GROUPS.items() if a in v and sum(x in obj for x in v) == 2), None)
        moved = {a: p}; twin = next((x for x in GROUPS.get(g, []) if x in obj and x != a), None)
        sort = pick(["again", "again", "next", "next", "also"] + ["name"] * 4 * bool(g))
        if sort == "name":
            said[0] = said[0].replace(a, g)
            if R.random() < .5: return kind, [tuple(said)], moved, [a + "な", f"{a}やで", f"{a}がいい"], Expert(f"{a}は{p}に渡してある", [], pl.REPLY_ONLY, f"{a}は、もう{'お渡し' if p == U else p + 'に渡'}しています。"), lambda w2, l: only(w2, a) and w2["obj"][a] == p, []
            return kind, [tuple(said)], moved, [f"それじゃなくて{twin}", f"{twin}のほうがよかった", f"{twin}がいい"], Expert(f"{twin}を{p}に渡す", [Job("bring", twin, p)]), lambda w2, l: bring(twin, p)(w2, l) and only(w2, a, twin), []
        if sort == "again":
            t = {U: ["やっぱり私にちょうだい", "それ、こっちに戻して", "私が使うから、もらってきて"]}.get(new, [f"それ、今度は{new}に渡して", f"やっぱり{new}にあげて", f"もう使ったから{new}に回して"])
            return kind, [tuple(said)], moved, t, Expert(f"{p}に渡した{a}を、{new}に渡す", [Job("bring", a, new)]), lambda w2, l: bring(a, new)(w2, l) and only(w2, a), []
        if sort == "next": return kind, [tuple(said)], moved, [f"ありがとう。{b}もほしい", f"次、{b}ちょうだい", f"{b}持ってきて", f"あと{b}もお願い" if p == U else f"私には{b}をお願い"], Expert(f"{b}をユーザーに渡す", [Job("bring", b, U)]), lambda w2, l: near(w2, b) and only(w2, a, b) and w2["obj"][a] == p, S[:2]
        return kind, [tuple(said)], moved, [f"{b}も同じ人にお願い" if p != U else f"{b}も", f"{p}に{b}も渡して" if p != U else f"{b}もちょうだい"], Expert(f"{b}を{p}に渡す", [Job("bring", b, p)]), lambda w2, l: bring(b, p)(w2, l) and only(w2, a, b) and w2["obj"][a] == p, S[:2]

def surprise(w, allowed, expert):
    """What the robot does not know. -> the home as the robot was told, or None if it was told nothing"""
    told = copy.deepcopy(w)
    things = [j.thing for j in expert.jobs if j.kind == "bring" and j.thing in THINGS] if not callable(expert.jobs) else []
    if "lost" in allowed:
        lost = next(j.thing for j in expert.jobs)
        if R.random() < .5: told["obj"][lost] = pick(rs.ROOMS[1:])
        else: return None
        return told
    if things and allowed and R.random() < .55:
        x, n = pick(allowed), pick(things)
        if x in ("slip", "drop"): w[x] = {n}
        elif x == "stuck" and w["obj"][n] == "冷蔵庫": w["stuck"] = pick([1, 1, 2])
        elif x == "else" and w["obj"][n] not in (U, M, KEN): w["obj"][n] = pick([r for r in rs.ROOMS[1:] if r != told["obj"][n]])
        elif x == "gone" and w["obj"][n] in rs.ROOMS: w["obj"][n] = "不明"
        elif x == "blocked" and w["obj"][n] in (K, E, B): w["blocked"] = {w["obj"][n]}
        elif x == "moved": q = pick([M, KEN]); w["people"][q] = pick([r for r in rs.ROOMS[1:] if r != told["people"][q]])
    return told if "told" in allowed or "told only" in allowed or R.random() < .5 else None

def belief_text(belief, w, held):
    """planner.py's description, with the sentences of the app for things handed over by an earlier request."""
    text = belief.text(w)
    for n in held:
        if belief.obj.get(n) in w["people"]: text = text.replace(f"- {n}は{belief.obj[n]}に渡し終えた", f"- {n}は{belief.obj[n]}に渡してある。ほかの人に渡すなら、先に pick {n} で受け取る")
    return text

def solve(made, index):
    kind, history, moved, request, expert, goal, allowed, w = made
    told = surprise(w, allowed, expert)
    for x in (w, told):
        if x: x["obj"].update(moved)
    if moved and history: w["robot"] = w["people"][pick(list(moved.values()))]
    if told: told["robot"] = w["robot"]
    rs.W0, rs.KG = (told or w), {n: kg for n, (kg, _) in THINGS.items() if kg >= 1}
    truth, log, rounds, done, held = w, [], [], [], set(moved)
    if history and moved:
        n, p = next(iter(moved.items())); u0, r0 = history[-1]
        history = history[:-1] + [(u0, r0 + f"（{n}を取って、{p}に渡した）")]
    belief = pl.Belief(w, bool(told)); belief.obj.update(moved)
    if told is None: belief.people.setdefault(U, L)
    failures, lines, questions = {}, set(), 0
    for _ in range(pl.ROUNDS):
        why = rounds[-1]["error"] if rounds else None
        k = pl.phase(done)
        shut_out = bool(why) and "中に入れない" in why and failures.get(why, 0) >= 2 and belief.told and not belief.missing
        options = pl.choices(k, not questions, failures.get(why, 0), belief.unseen(), shut_out, bool(why) and "に当てはまる物が" in why)
        old = belief.text; belief.text = lambda w2, b=belief, o=old: (setattr(b, "text", o), belief_text(b, w2, held))[1]
        user = pl.prompt(history, request, done, belief, w, options); belief.__dict__.pop("text", None)
        answer = expert(belief, w, log, k, options, why)
        thought, plan, end = pl.parse(answer)
        if not any(f"判断: {o}\n" in answer for o in options): return None, f"判断 {options} {answer}"
        rounds.append(dict(prompt=user, answer=answer, error=None))
        done.append(f"（{thought}）")
        error, news, performed = None, False, []
        for a in plan:
            if a["action"] == "pick" and a["target"] in held and w["obj"][a["target"]] in w["people"]:
                holder = w["obj"][a["target"]]; todo = [dict(action="move", target=w["people"][holder])] * (w["people"][holder] != w["robot"])
                for x in todo: rc.act(w, log, x); belief.look(w)
                w["hand"], w["obj"][a["target"]] = a["target"], "手"; held.discard(a["target"]); belief.look(w); performed.append(a)
                done.append(f"{pl.line(a)} → できた"); continue
            todo, error = pl.expand(a, belief, w)
            for x in todo:
                error = rc.act(w, log, x)
                if error and "中に入れない" in error: belief.closed[x["target"]] = belief.closed.get(x["target"], 0) + 1
                if belief.look(w): news = news or x["action"] in ("move", "open")
                if error: break
            done.append(f"{pl.line(a)} → " + (f"失敗。{error}" if error else f"ユーザーの返事「{un.REPLY}」" if a["action"] == "ask" else "できた"))
            if error or a["action"] == "ask": break
        rounds[-1]["error"] = error
        if error: failures[error] = failures.get(error, 0) + 1
        if plan and plan[-1]["action"] == "ask" or not plan or end and not error and not news and not w["hand"]: break
    else: return None, "終わらない"
    lost = any(at == "不明" for at in w["obj"].values()) or w.get("blocked")
    if not (goal(w, log) or lost and rc.told(log)): return None, f"目標 {kind} {request} {[r['answer'] for r in rounds]}"
    return [dict(system=None, prompt=r["prompt"], answer=r["answer"], kind=kind, episode=index, round=i) for i, r in enumerate(rounds)], None

# ---------------------------------------------------------------- other names, so that the model reads instead of remembering
SWAP = [("寝室", ["子ども部屋", "書斎", "和室"]), ("玄関", ["廊下", "物置"]), ("リビング", ["居間", "ダイニング"]), ("お母さん", ["おばあさん", "ミナさん", "お父さん"]), ("ケン", ["ハナ", "ソラ", "ユウト"])]
def swapped(rows):
    pairs = [(a, pick(b)) for a, b in SWAP if R.random() < .6]
    system = pl.SYSTEM
    out = []
    for r in rows:
        r = dict(r, system=system)
        for a, b in pairs:
            for k in ("system", "prompt", "answer"): r[k] = r[k].replace(a, b)
        out.append(r)
    return out

def reword(port, text, history, names):
    say = f"「{text}」" + (f"（直前のやりとり: {history[-1][0]} → {history[-1][1]}）" if history else "")
    body = dict(messages=[dict(role="user", content=f"家族がロボットに頼むときの言葉を、別の言い方にしてください。意味、物の名前、人や部屋の名前、条件は変えません。話し言葉で、関西弁でも標準語でもかまいません。\n元の言葉: {say}\n言い換えだけを1行で書いてください。")],
                temperature=.9, seed=R.randrange(10**6), max_tokens=80, chat_template_kwargs=dict(enable_thinking=False))
    r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
    new = json.load(urllib.request.urlopen(r, timeout=120))["choices"][0]["message"]["content"].strip().split("\n")[0].strip("「」 ")
    keep = [n for n in names if n in text] + [r for r in (*rs.ROOMS, M, KEN, "重", "軽", "全部", "だけ", "以外", "冷蔵庫") if r in text]
    return new if 3 <= len(new) <= 60 and all(k in new for k in keep) else text

def main(n, out, port=None, seed=1):
    global R
    R = random.Random(seed)
    from tests_of import requests
    banned, made, tries = requests(), [], 0
    while len(made) < n:
        w = world(); rs.W0 = w; got = request(w)
        if not got: continue
        kind, history, moved, texts, expert, goal, allowed = got
        text = pick(texts)
        if text in banned: continue
        made.append([kind, history, moved, text, expert, goal, allowed, w])
    if port:
        jobs = [i for i, x in enumerate(made) if R.random() < .6 and x[0] not in ("chat", "wait", "this")]
        with ThreadPoolExecutor(12) as pool:
            for i, new in zip(jobs, pool.map(lambda i: reword(port, made[i][3], made[i][1], THINGS), jobs)):
                if new not in banned: made[i][3] = new
    rows, bad = [], []
    for i, x in enumerate(made):
        got, problem = solve(x, i)
        if got: rows += swapped(got)
        else: bad.append(problem)
    json.dump(rows, open(out, "w"), ensure_ascii=False)
    from collections import Counter
    print(f"{n}件中 {n - len(bad)}件が正しく終わった。{len(rows)}例。 {dict(Counter(r['kind'] for r in rows if r['round'] == 0))}")
    for b in bad[:12]: print("  ✗", b[:400].replace("\n", " / "))

if __name__ == "__main__": main(int(sys.argv[1]), sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
