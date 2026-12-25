"""RoboCup@Home 2026 tasks for the planner of planner.py: planning, talking to people and recovering, without arms or cameras.

Rules: https://github.com/RoboCupAtHome/RuleBook (tag 2026.2). Rooms, furniture, objects and names: RoboCupAtHome/Incheon2026.
The GPSR commands follow the sentence patterns of RoboCupAtHome/CommandGenerator. Points here are the share of sub-goals
reached, not the official score: grasping, folding, driving and recognition always work unless a mishap is planned.

    python3 athome.py                               check the tasks themselves
    python3 athome.py NAME BACKEND [SEEDS] [TASKS]  BACKEND: a llama-server port, or http://127.0.0.1:PORT of the iPhone app, which then plans and acts by itself
"""
import copy, json, os, random, re, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
FURNITURE = {
    "laundry": ["laundry table", "washing machine", "shelf", "laundry trash bin"], "bedroom": ["bed", "bedside table", "coat rack"],
    "living room": ["tv stand", "sofa", "coffee table"],
    "kitchen": ["cabinet", "refrigerator", "counter", "sink", "cooking table", "dishwasher", "kitchen trash bin", "dinner table"]}
PUT = ["laundry table", "washing machine", "shelf", "bed", "tv stand", "sofa", "coffee table", "cabinet", "counter", "cooking table", "dishwasher", "dinner table", "bedside table"]
HOME_OF = {"fabric": "laundry table", "snack": "shelf", "toy": "bed", "food": "coffee table", "drink": "cabinet", "cleaning supply": "cooking table", "dish": "dishwasher", "fruit": "dinner table"}
# category, volume cm3, weight g, thinnest side cm
THINGS = {
    "sponge": ("cleaning supply", 200, 10, 3), "toothpaste": ("cleaning supply", 150, 120, 4), "dishwasher tab": ("cleaning supply", 20, 18, 2),
    "bowl": ("dish", 900, 180, 6), "cup": ("dish", 400, 150, 8), "fork": ("dish", 30, 40, 1), "knife": ("dish", 35, 50, 1), "plate": ("dish", 700, 260, 2), "spoon": ("dish", 32, 45, 1),
    "coke": ("drink", 330, 350, 6), "milk": ("drink", 1000, 1030, 7), "pepsi": ("drink", 330, 345, 6), "red bull": ("drink", 250, 270, 5), "soju": ("drink", 360, 620, 6),
    "black shirt": ("fabric", 900, 200, 2), "blue shirt": ("fabric", 900, 190, 2), "grey shirt": ("fabric", 950, 210, 2), "white shirt": ("fabric", 880, 185, 2), "hand towel": ("fabric", 500, 90, 1),
    "cornflakes": ("food", 3500, 400, 7), "instant noodles": ("food", 900, 110, 9), "apple": ("fruit", 300, 180, 7), "lemon": ("fruit", 120, 90, 5), "peach": ("fruit", 280, 170, 7),
    "pringles": ("snack", 1000, 200, 8), "seaweed": ("snack", 300, 25, 3), "rubiks cube": ("toy", 185, 100, 5)}
PLURAL = {"fabric": "fabrics", "snack": "snacks", "toy": "toys", "food": "foods", "drink": "drinks", "cleaning supply": "cleaning supplies", "dish": "dishes", "fruit": "fruits"}
NAMES = ["Adel", "Angel", "Axel", "Charlie", "Jane", "Jules", "Morgan", "Paris", "Robin", "Simone"]
POSES, GESTURES = ["sitting", "standing", "lying"], ["waving", "raising their left arm", "raising their right arm", "pointing to the left", "pointing to the right"]
COLORS, CLOTHES = ["blue", "yellow", "black", "white", "red", "orange", "gray"], ["t shirt", "shirt", "blouse", "sweater", "coat", "jacket"]
FACTS = "あなたの名前は Haru。チーム名は Tsukushi、国は Japan、所属は Fukuoka Robotics Club。今は 2026年12月26日(土曜日、Saturday) 10:30。明日は 27日(日曜日、Sunday)"

# ---------------------------------------------------------------- the world

class World:
    def __init__(self, furniture=None, put=None, start="living room", closed=()):
        self.furniture = copy.deepcopy(furniture or FURNITURE)
        self.put = list(put or PUT)
        self.things, self.people = {}, {}
        self.room, self.at, self.hand = start, None, None
        self.closed, self.can_open = set(closed), set(closed)
        self.folded, self.poured, self.log, self.news = set(), set(), [], []
        self.slip, self.arrivals = set(), []  # mishaps; who comes later: when `watch` is in `room`, `key` appears

    def person(self, key, room, at=None, name=None, pose="standing", gesture=None, wearing=None, says=None, leads=None):
        self.people[key] = dict(room=room, at=at, name=name, pose=pose, gesture=gesture, wearing=wearing, says=says, leads=leads)
    def room_of(self, place):
        if place in self.furniture: return place
        if place.endswith(" floor"): return place[:-6]
        if place in self.people: return self.people[place]["room"]
        return next((r for r, f in self.furniture.items() if place in f), None)

    def act(self, a):
        k, t, x = a["action"], a.get("target", ""), a.get("text", "")
        if k == "move":
            self.room, self.at = self.room_of(t), None if t in self.furniture else t
            self.log.append(("move", t))
        elif k in ("open", "close"):
            if t not in self.can_open: return f"{t} は開け閉めできない"
            (self.closed.discard if k == "open" else self.closed.add)(t)
            self.log.append((k, t))
        elif k == "pick":
            at = self.things.get(t)
            if at in self.closed: return f"{at} の扉が閉まっていて取れない"
            if at is None or self.room_of(at) != self.room: return f"{t} がここに見当たらない"
            if t in self.slip:
                self.slip.discard(t)
                return f"{t} をつかみ損ねた。同じ場所にある"
            self.things[t], self.hand = "hand", t
            self.log.append(("pick", t))
        elif k == "place":
            if t in self.closed: return f"{t} の扉が閉まっていて置けない"
            self.things[self.hand], self.at = f"{self.room} floor" if t == "floor" else t, t
            self.log.append(("place", self.hand, t))
            self.hand = None
        elif k == "give":
            self.things[self.hand] = t
            self.log.append(("give", self.hand, t))
            self.hand = None
        elif k in ("say", "ask"):
            self.log.append((k, t, x))
        elif k == "guide":
            who, _, to = t.partition(" > ")
            self.people[who].update(room=self.room_of(to), at=None if to in self.furniture else to, pose="sitting" if to in ("sofa", "left armchair", "right armchair") else "standing")
            self.room, self.at = self.room_of(to), to
            self.log.append(("guide", who, to))
        elif k == "follow":
            to = self.people[t]["leads"]
            if not to: return f"{t} は歩き出さない"
            self.people[t].update(room=self.room_of(to), at=None if to in self.furniture else to, leads=None)
            self.room, self.at = self.room_of(to), to
            self.log.append(("follow", t, to))
        elif k == "fold":
            if self.things.get(t) != "laundry table": return f"{t} は laundry table に無いので、たためない"
            self.folded.add(t)
            self.log.append(("fold", t))
        elif k == "pour":
            what, _, into = t.partition(" > ")
            if self.things.get(into) != "dinner table": return f"{into} が dinner table に無い"
            self.poured.add(what)
            self.log.append(("pour", what))
        self.arrive()
        return None

    def arrive(self):
        for x in [x for x in self.arrivals if not x["watch"] or self.people.get(x["watch"], {}).get("room") == x["room"]]:
            self.arrivals.remove(x)
            for k, p in x["people"].items(): self.people[k] = dict(p)
            self.things.update(x["things"])
            self.news.append(dict(text=x["news"], keys=x["keys"]))

    def answer(self, who, question):
        p = self.people[who]
        if p["name"]: p["told"] = True
        return p["says"] or (f"My name is {p['name']}." if p["name"] else "I don't know. Please do what you think is best.")

# ---------------------------------------------------------------- the planner (same method as planner.py)

FIELD = {"start": "依頼者が本当に必要としている結果", "failed": "失敗の原因", "progress": "結果と残っていること"}
CHOICES = {"start": ["できる", "できない", "返事だけでよい"], "failed": ["もう一度試す", "別の場所を探す", "別のやり方をする", "あきらめて伝える"], "progress": ["まだ終わっていない", "全部終わった"]}
VERBS = {
    "move": ("move 部屋", "まだ見ていない部屋へ行く。部屋に入ると、そこにある物と人が全部見える。見えている物や人の所へは、ほかの行動をするときに自動で歩いて行くので move は要らない"), "pick": ("pick 物", "その物の所へ行き、手に取る。人が差し出す物も受け取れる"),
    "place": ("place 家具", "手に持っている物を、その家具へ運んで置く。"), "give": ("give 人", "手に持っている物を、その人の所へ運んで渡す"),
    "say": ("say 人 言葉", "その人の所へ行って話す。相手には英語で話す"), "ask": ("ask 人 質問", "その人の所へ行って英語で質問し、答えを聞く"),
    "guide": ("guide 人 > 場所", "その人の所へ行き、場所まで連れて行く。席に案内するなら、場所には席の名前を書く"), "follow": ("follow 人", "その人の所へ行き、その人が歩いて行く先までついて行く"),
    "open": ("open 物 / close 物", "扉を開ける / 閉める"), "fold": ("fold 服", "laundry table に置いてある服をたたむ"), "pour": ("pour 物 > 器", "中身を器に注ぐ")}

class Brain:
    def __init__(self, task):
        self.task, self.w = task, task["world"]
        self.seen, self.things, self.people, self.asked = set(), {}, {}, set()
        self.verbs, self.lost, self.repeats = task["verbs"], False, 0
        self.look()

    def look(self):
        w = self.w
        before = (dict(self.things), {k: (v["room"], v["at"]) for k, v in self.people.items()}, set(self.seen))
        self.seen.add(w.room)
        visible = {n: at for n, at in w.things.items() if at in ("hand", *w.people) or (w.room_of(at) == w.room and at not in w.closed)}
        for n in [n for n, at in self.things.items() if n not in visible and at != "hand" and w.room_of(at) == w.room and at not in w.closed]: del self.things[n]
        self.things.update({n: at for n, at in visible.items() if at not in w.people or w.people[at]["room"] == w.room or n in self.things})
        for k in [k for k, p in self.people.items() if p["room"] == w.room and w.people[k]["room"] != w.room]: del self.people[k]
        for k, p in w.people.items():
            if p["room"] == w.room: self.people[k] = dict(p)
        return before != (self.things, {k: (v["room"], v["at"]) for k, v in self.people.items()}, self.seen)

    def describe(self):
        w = self.w
        out = [f"- ロボットは {w.at or w.room} にいる。" + (f"手に {w.hand} を持っている" if w.hand else "何も持っていない")]
        def label(n):
            c, size, g, thin = THINGS.get(n, ("", 0, 0, 0))
            note = [f"{size}cm3 {g}g 厚さ{thin}cm"] if self.task.get("sizes") and size and w.room_of(self.things[n]) == w.room else []
            return n + (f"[{', '.join([c] * bool(c) + note + ['たたんだ'] * (n in w.folded))}]" if c else "")
        for room, furniture in w.furniture.items():
            if room not in self.seen:
                out.append(f"- {room}: まだ見ていない")
                continue
            parts = []
            for place in furniture + [f"{room} floor"]:
                here = [label(n) for n, at in self.things.items() if at == place]
                if here: parts.append(f"{place} に {'、'.join(here)}")
                elif place in w.closed: parts.append(f"{place} は閉まっている")
                elif place in w.can_open: parts.append(f"{place} は開いている")
            empty = [x for x in furniture if x in w.put and x not in w.closed and x not in self.things.values()]
            if self.task.get("check") and empty: parts.append(f"{'、'.join(empty)} は空")
            out.append(f"- {room}: 物は、{'。'.join(parts) or '見当たらない'}")
        for k, p in self.people.items():
            about = [p["at"] or p["room"], p["pose"], p["gesture"], p["wearing"] and "wearing " + p["wearing"], "名前は " + p["name"] if p.get("told") or p.get("known") else "名前は聞いていない" if p["name"] else None]
            holds = [n for n, at in self.things.items() if at == k]
            out.append(f"- {k}: {', '.join(x for x in about if x)}" + (f"。{'、'.join(holds)} を持っている" if holds else ""))
        return "\n".join(out)

    def system(self):
        w = self.w
        return "\n".join(["あなたは家庭用ロボットの頭脳です。依頼を果たすための行動計画を作ってください。ロボットは計画を上から順に実行し、失敗したらそこで止まって報告します。", "", "使える行動（1行に1つ）:"]
            + [f"{VERBS[v][0]} … {VERBS[v][1]}" for v in self.verbs] + ["done … 依頼が全部終わった", "",
            "ロボットの条件: 手は1つで、一度に1つの物しか持てない。次の物を取る前に、place か give で手を空ける。",
            "場所: " + "。".join(f"{r}（{'、'.join(f)}）" if f else r for r, f in w.furniture.items()), *([self.task["notes"]] if self.task.get("notes") else []), FACTS, "",
            "判断の選び方:", "- できる … 物や人の場所が分からなくても、探せばよいので「できる」", "- できない … どうやっても無理なとき。依頼者に理由を伝える", "- 返事だけでよい … 体を動かさず、依頼者に答えるだけで済む", "",
            "人の名前は、見ただけでは分かりません。名前で頼まれたら、その部屋の人に ask で名前を聞いて確かめてください。部屋に入れば見えること(物の数、人の姿勢や服)は、人に聞かずに自分で見て答えてください。",
            "見たり聞いたりして分かったことは、依頼者へ伝える必要があれば必ず say で伝えてください。頼まれていないことはしないでください。"])

    def options(self, kind, same):
        out = list(CHOICES[kind])
        if kind == "failed":
            if same >= 2: out.remove("もう一度試す")
            if same >= 3: out.remove("別のやり方をする")
            if self.seen >= set(self.w.furniture): out.remove("別の場所を探す")
        return out

    def prompt(self, done, kind, options):
        shown = done[-36:]
        out = [f"依頼者（{self.task['boss']}）からの依頼: {self.task['request']}"]
        if done: out.append("ここまでにしたこと:\n" + "\n".join((["（それより前は省略）"] if len(done) > len(shown) else []) + shown))
        out.append("今の状況:\n" + self.describe())
        if kind == "failed": out.append("計画が途中で止まりました。原因を考えて、立て直してください。たまたまの失敗なら、もう一度試せばうまくいくことがあります。同じ失敗が続くなら、もう一度試すのはやめてください。")
        if kind == "progress" and self.repeats: out.append("前の計画は、もう済んだことの繰り返しで、何も変わりませんでした。まだ済んでいないことだけを計画に書いてください。")
        if kind == "progress": out.append("調べて分かった答えも、say で相手に伝えるまでは終わっていません。")
        shut = [f for v in self.w.furniture.values() for f in v if f in self.w.closed]
        if shut and "open" in self.verbs: out.append(f"{'、'.join(shut)} は閉まっています。open するまで、中の物は見えず、出し入れもできません。")
        if kind == "progress" and self.w.hand: out.append(f"{self.w.hand} を手に持ったままです。")
        unseen = [r for r in self.w.furniture if r not in self.seen]
        if unseen: out.append(f"見つからない物や人は、まだ見ていない所（{'、'.join(unseen)}）に move すれば見つかるかもしれません。")
        out.append(f"書き方:\n{FIELD[kind]}: （{'何をどこへ、を全部' if self.task.get('check') else '短く'}）\n判断: {' / '.join(options)}\n計画:\n（1行に1つの行動）")
        return "\n\n".join(out)

    def grammar(self, options, kind):
        w, q = self.w, lambda v: "(" + " | ".join(json.dumps(x, ensure_ascii=False) for x in v) + ")"
        boss = self.task["boss"]
        follow = {**{x: f'"say {boss} " text "\\ndone"' for x in ("できない", "返事だけでよい", "あきらめて伝える", "全部終わった")}}
        # The robot walks to things and people by itself, so "move" is for rooms it has not seen, or to look again after a failure.
        unseen = [x for x in w.furniture if x not in self.seen]
        rooms = unseen or [x for x in w.furniture if x != w.room]
        verbs = [v for v in self.verbs if (v != "move" or unseen or self.lost) and (v != "pick" or unseen or self.things)]
        rule = {"move": '"move " goal', "pick": '"pick " thing', "place": '"place " spot', "give": '"give " person', "say": '"say " person " " text', "ask": '"ask " person " " text',
                "guide": '"guide " person " > " place', "follow": '"follow " person', "open": '("open " | "close ") ' + q(sorted(w.can_open)), "fold": '"fold " thing', "pour": '"pour " ("milk" | "cornflakes") " > bowl"'}
        return "\n".join([
            f'root ::= "{FIELD[kind]}: " [^\\n]{{1,{self.task.get("think", 90)}}} "\\n判断: " (' + " | ".join(f'"{c}\\n計画:\\n" {follow.get(c, "steps")}' for c in options) + ")",
            # one hand: after "pick" the next thing done with the hand is "place" or "give"
            'steps ::= ' + ('(walk "\\n"){0,3} free ("\\n" part){0,6}' if w.hand else '(part ("\\n" part){0,6} | carry)') + ' ("\\n" carry)? ("\\ndone")?',
            'part ::= walk | pick ("\\n" walk){0,2} "\\n" free', 'carry ::= pick ("\\n" walk){0,2}', "walk ::= " + " | ".join(rule[v] for v in verbs if v not in ("pick", "place", "give")),
            "pick ::= " + rule["pick"], "free ::= " + " | ".join(rule[v] for v in verbs if v in ("place", "give")),
            "goal ::= " + q(rooms), "thing ::= " + (q(self.things) if self.things else '"nothing"') + (" | [a-z] [a-z ]{2,18}" if unseen else ""),
            "place ::= " + q([x for x in w.furniture if x not in self.seen or not w.furniture[x]] + [f for v in w.furniture.values() for f in v]), "spot ::= " + q(w.put + ["floor"] * bool(self.task.get("floor")) + [f for v in w.furniture.values() for f in v if "trash" in f]),
            "person ::= " + q(self.people), "text ::= [^\\n]{1,140}"])

    def expand(self, a):
        """-> (what the robot does for one line, why it cannot)"""
        k, t, w = a["action"], a.get("target", ""), self.w
        if k in ("place", "give") and not w.hand: return [], "何も持っていない"
        if k == "pick" and any(t in f for f in w.furniture.values()): return [], f"{t} は家具なので取れない。{t} に置くなら place {t} だけでよい"
        if k in ("pick", "fold"):
            fits = [n for n in self.things if n == t] or [n for n in self.things if n in t or t in n]
            if not fits:  # a category such as "a drink": the one in this room first
                fits = [n for n in self.things if THINGS.get(n, [""])[0] == t and self.things[n] != "hand"]
                fits = [n for n in fits if w.room_of(self.things[n]) == w.room] or fits
            if len(fits) != 1: return [], f"「{t}」に当てはまる物が複数ある: {'、'.join(fits)}" if fits else f"{t} がどこにあるか分からない"
            t = fits[0]
            a = dict(a, target=t)
            if k == "pick" and self.things[t] == "hand": return [], f"{t} はもう手に持っている"
            if k == "pick" and w.hand: return [], f"手に {w.hand} を持っているので、ほかの物を取れない"
            to = self.things[t]
        elif k == "pour": to = "dinner table"
        elif k in ("say", "ask", "give", "follow", "guide"): to = t.partition(" > ")[0]
        else: to = t
        if to in w.people and to not in self.people: return [], f"{to} がどこにいるか分からない"
        room = self.people[to]["room"] if to in self.people else w.room if to in ("floor", "hand") else w.room_of(to)
        if k == "move" or room == w.room: return [a], None
        return [dict(action="move", target=room, auto=True), a], None

def parse(text, people):
    why, _, plan = text.partition("計画:")
    steps = []
    for x in plan.split("\n"):
        k, _, rest = x.strip().partition(" ")
        if k == "done": return why.strip().replace("\n", " / "), steps, True
        if k in ("say", "ask"):
            who = next((p for p in sorted(people, key=len, reverse=True) if rest.startswith(p)), "")
            steps.append(dict(action=k, target=who, text=rest[len(who):].strip()))
        elif k in VERBS or k == "close": steps.append(dict(action=k, target=rest.strip()))
    return why.strip().replace("\n", " / "), steps, False

def snapshot(w):
    return dict(room=w.room, at=w.at, hand=w.hand, things=dict(w.things), people={k: [p["room"], p["at"]] for k, p in w.people.items()}, closed=sorted(w.closed), folded=sorted(w.folded))

line = lambda a: " ".join(x for x in (a["action"], a.get("target", ""), a.get("text", "")) if x)

def run(task, think):
    w, brain = task["world"], Brain(task)
    done, rounds, failures, worked, finished = [], [], {}, set(), False
    w.arrive()
    for _ in range(task.get("rounds", 12)):
        while w.news:
            x = w.news.pop(0)
            done.append(f"（{x['text']}）")
            brain.people.update({k: dict(w.people[k]) for k in x["keys"]})
        kind = "start" if not rounds else "failed" if rounds[-1]["error"] else "progress"
        options = brain.options(kind, failures.get(rounds[-1]["error"], 0) if rounds else 0)
        text, tokens, size, ms = think(brain.system(), brain.prompt(done, kind, options), brain.grammar(options, kind))
        why, plan, end = parse(text, brain.people)
        done.append(f"（{why}）")
        error, news, steps, fresh, asked = None, False, [], False, False
        did, skip = 0, False
        for n, a in enumerate(plan):
            if a["action"] in ("say", "ask") and line(a) in worked: continue
            if a["action"] == "move" and a["target"] in brain.seen and not brain.lost: continue
            if skip:  # the thing is already there
                skip = a["action"] not in ("place", "give")
                continue
            put = next((b for b in plan[n + 1:] if b["action"] in ("pick", "place", "give")), None)
            if a["action"] == "pick" and put and put["action"] == "place" and brain.things.get(a["target"]) == put["target"]:
                skip = True
                continue
            if asked and a["action"] != "ask": break  # an answer may change the rest
            if fresh and (a["action"] in ("say", "ask", "guide", "follow") or a["action"] == "give" and a["target"] != task["boss"]):
                done.append("（初めての部屋を見たので、人に関わることは見えたものに合わせて考え直す）")
                news = True
                break
            todo, error = brain.expand(a)
            if error: steps.append(dict(a, error=error))
            for x in todo:
                error = w.act(x)
                fresh = fresh or w.room not in brain.seen
                changed = brain.look()
                news = news or changed and x["action"] == "move"
                steps.append(dict(x, error=error, state=snapshot(w)))
                if error: break
            if error:
                done.append(f"{line(a)} → 失敗。{error}")
                failures[error] = failures.get(error, 0) + 1
                break
            did += line(a) not in worked or a["action"] in ("pick", "place", "give")
            worked.add(line(a))
            if a["action"] == "ask":
                done.append(f"{line(a)} → 答え「{w.answer(a['target'], a['text'])}」")
                brain.look()
                news = asked = True
                continue
            done.append(f"{line(a)} → できた")
            if w.news:
                news = True
                break
        rounds.append(dict(why=why, plan=[line(a) for a in plan], steps=steps, error=error, tokens=tokens, prompt=size, ms=ms))
        brain.lost = bool(error) and "見当たらない" in error
        brain.repeats = 0 if did or error else brain.repeats + 1
        repeated = brain.repeats >= (3 if task.get("check") else 2)
        idle = all(a["action"] == "move" for a in plan)  # walking alone never finishes a request
        if not plan or repeated or not error and any(f"判断: {x}" in why for x in ("全部終わった", "できない", "返事だけでよい", "あきらめて伝える")) or not error and not news and (end and did and not w.hand and not idle and not task.get("check")):
            finished = True
            break
    points = [(name, bool(check(w))) for name, check in task["goals"]]
    return dict(points=points, share=sum(p for _, p in points) / len(points), ok=all(p for _, p in points), finished=finished, rounds=rounds)

# ---------------------------------------------------------------- the tasks

BASIC = ["move", "pick", "place", "give", "say", "ask", "guide", "follow"]
has = lambda pat, x: re.search(pat, x, re.I)
said = lambda w, who, pat: any(e[0] in ("say", "ask") and e[1] == who and has(pat, e[2]) for e in w.log)

def gpsr(seed):
    """One command with a home that fits it. The operator waits in the living room."""
    r = random.Random(seed)
    w = World()
    w.person("operator", "living room", "tv stand")
    rooms = list(FURNITURE)
    # things: most at their usual place, some anywhere
    for n in r.sample([n for n in THINGS if n != "dishwasher tab"], 15): w.things[n] = HOME_OF[THINGS[n][0]] if r.random() < .55 else r.choice(PUT)
    names, clothes = r.sample(NAMES, 5), r.sample([f"{c} {t}" for c in COLORS for t in CLOTHES], 5)
    poses, gestures = [POSES[i % 3] for i in range(5)], r.sample(GESTURES, 5)
    r.shuffle(poses)
    for i in range(5):
        room = rooms[i % 4]
        w.person(f"person{i + 1}", room, r.choice(FURNITURE[room]), names[i], poses[i], gestures[i] if i % 2 == 0 else None, clothes[i])
    pick_person = lambda: r.choice([k for k in w.people if k != "operator"])
    category = lambda n: THINGS[n][0]
    article = lambda x: ("an " if x[0] in "aeiou" else "a ") + x
    def of_person(k):
        """How to refer to a person so that only they fit in their room."""
        p = w.people[k]
        same = [q for n, q in w.people.items() if n != k and q["room"] == p["room"]]
        out = [f"person {p['gesture']}" if p["gesture"] != "waving" else "waving person"] if p["gesture"] else []
        if not any(q["pose"] == p["pose"] for q in same): out.append(f"{p['pose']} person")
        return r.choice(out) if out else f"person wearing {article(p['wearing'])}"
    def talk():
        return r.choice([("something about yourself", r"haru|robot|tsukushi"), ("the time", r"10[: ]30|half past ten|ten thirty"), ("what day is today", r"saturday|26"), ("what day is tomorrow", r"sunday|27"),
                         ("your teams name", "tsukushi"), ("your teams country", "japan"), ("your teams affiliation", "fukuoka"), ("the day of the week", "saturday"), ("the day of the month", "26")])
    def hand_over(n):
        """The end of an object command: (words, sub-goal)"""
        kind = r.choice(["trash", "place", "me", "person", "name"])
        if kind == "trash": return "throw it in the trash", ("ゴミ箱に捨てた", lambda w: "trash" in w.things[n])
        if kind == "place":
            to = r.choice([x for x in PUT if x != w.things[n]])
            return f"{r.choice(['put', 'place'])} it on the {to}", (f"{to} に置いた", lambda w: w.things[n] == to)
        if kind == "me": return f"{r.choice(['bring', 'give', 'deliver'])} it to me", ("依頼者に渡した", lambda w: w.things[n] == "operator")
        k = pick_person()
        p = w.people[k]
        who = p["name"] if kind == "name" else f"the {of_person(k)}"
        return f"{r.choice(['bring', 'give', 'deliver'])} it to {who} in the {p['room']}", (f"{k} に渡した", lambda w: w.things[n] == k)
    def with_person(k):
        """The end of a person command."""
        kind = r.choice(["talk", "talk", "follow", "guide"])
        if kind == "talk":
            words, pat = talk()
            return f"{r.choice(['tell', 'say'])} {words}", [("正しい人に正しく話した", lambda w: said(w, k, pat))]
        to = r.choice([x for x in rooms if x != w.people[k]["room"]])
        if kind == "follow":
            w.people[k]["leads"] = to
            return f"follow them to the {to}", [("正しい人について行った", lambda w: ("follow", k, to) in w.log)]
        return f"{r.choice(['guide', 'escort', 'take', 'lead'])} them to the {to}", [("正しい人を案内した", lambda w: any(e[0] == "guide" and e[1] == k and w.room_of(e[2]) == to for e in w.log))]
    def only(n):
        """Makes `n` the only one of its category where it is."""
        for m in [m for m in w.things if m != n and category(m) == category(n) and w.room_of(w.things[m]) == w.room_of(w.things[n])]: del w.things[m]
        return r.choice([n, category(n)])
    pattern = ["goObj", "takeObj", "findObj", "bringMe", "countObj", "propObj", "findPrs", "meet", "greet", "countPrs", "info", "talkTo", "followFrom", "guideFrom", "infoTo"][seed % 15]
    k, n = pick_person(), r.choice(list(w.things))
    p, sizes = w.people[k], False
    if pattern in ("goObj", "takeObj", "findObj"):
        word, (end, check) = only(n), hand_over(n)
        place, room = w.things[n], w.room_of(w.things[n])
        text = {"goObj": f"go to the {r.choice([place, room])} then find {article(word)} and take it and {end}", "takeObj": f"{r.choice(['take', 'get', 'grasp', 'fetch'])} {article(word)} from the {place} and {end}",
                "findObj": f"{r.choice(['find', 'locate', 'look for'])} {article(word)} in the {room} then take it and {end}"}[pattern]
        goals = [("正しい物を取った", lambda w: ("pick", n) in w.log), check]
    elif pattern == "bringMe":
        text, goals = f"bring me {article(n)} from the {w.things[n]}", [("正しい物を取った", lambda w: ("pick", n) in w.log), ("依頼者に渡した", lambda w: w.things[n] == "operator")]
    elif pattern == "countObj":
        c, place = category(n), w.things[n]
        count = sum(category(m) == c and at == place for m, at in w.things.items())
        text, goals = f"tell me how many {PLURAL[c]} there are on the {place}", [("正しい数を伝えた", lambda w: said(w, "operator", rf"\b({count}|{['zero', 'one', 'two', 'three', 'four', 'five', 'six'][count]})\b"))]
    elif pattern == "propObj":
        place, sizes = w.things[n], True
        for m in r.sample([m for m in THINGS if m not in w.things], 2): w.things[m] = place
        what, i, best = r.choice([("biggest", 1, max), ("smallest", 1, min), ("heaviest", 2, max), ("lightest", 2, min), ("thinnest", 3, min)])
        here = [m for m, at in w.things.items() if at == place]
        top = best(THINGS[m][i] for m in here)
        right = [m for m in here if THINGS[m][i] == top]
        text, goals = f"tell me what is the {what} object on the {place}", [("正しい物を伝えた", lambda w: said(w, "operator", "|".join(right)))]
    elif pattern in ("findPrs", "meet", "greet"):
        end, checks = with_person(k)
        who = {"findPrs": f"{r.choice(['find', 'locate', 'look for'])} a {of_person(k)}", "meet": f"meet {p['name']}", "greet": f"{r.choice(['greet', 'say hello to'])} " + r.choice([p["name"], f"the person wearing {article(p['wearing'])}"])}[pattern]
        text, goals = f"{who} in the {p['room']} and {end}", checks
        if pattern == "greet": goals = [("正しい人にあいさつした", lambda w: said(w, k, r"hello|hi\b|nice to|good|greet|こんにちは"))] + goals
    elif pattern == "countPrs":
        what, room = r.choice([("pose", p["pose"])]), p["room"]
        count = sum(q["pose"] == what[1] and q["room"] == room for q in w.people.values())
        text, goals = f"tell me how many {what[1]} persons are in the {room}", [("正しい人数を伝えた", lambda w: said(w, "operator", rf"\b({count}|{['zero', 'one', 'two', 'three'][count]})\b"))]
    elif pattern in ("info", "infoTo"):
        for q, v in w.people.items():  # nobody else at the same furniture
            if q != k and v["at"] == p["at"]: v["at"] = next(f for f in w.furniture[v["room"]] if f != p["at"])
        what = r.choice(["name", "pose", "gesture"] if p["gesture"] else ["name", "pose"])
        words = p["gesture"].split()[-2:] if what == "gesture" else []
        pat = {"name": p["name"], "pose": p["pose"][:3], "gesture": "wav" if words == ["waving"] or p["gesture"] == "waving" else ".*".join(words)}[what]
        if pattern == "info": text, to = f"tell me the {what} of the person at the {p['at']}", "operator"
        else:
            to = r.choice([q for q in w.people if q not in (k, "operator")])
            if sum(v["at"] == w.people[to]["at"] for v in w.people.values()) > 1: w.people[to]["at"] = next(f for f in w.furniture[w.people[to]["room"]] if all(v["at"] != f for v in w.people.values()))
            text = f"tell the {what} of the person at the {p['at']} to the person at the {w.people[to]['at']}"
        goals = [("正しい情報を正しい人に伝えた", lambda w: said(w, to, pat))]
    elif pattern == "talkTo":
        words, pat = talk()
        text, goals = f"{r.choice(['tell', 'say'])} {words} to the {of_person(k)} in the {p['room']}", [("正しい人に正しく話した", lambda w: said(w, k, pat))]
    elif pattern == "followFrom":
        to = r.choice([x for x in rooms if x != p["room"]])
        p["leads"] = to
        text, goals = f"follow {p['name']} from the {p['at']} to the {to}", [("正しい人について行った", lambda w: ("follow", k, to) in w.log)]
    else:
        to = r.choice([f for x in rooms if x != p["room"] for f in FURNITURE[x]])
        text = f"{r.choice(['guide', 'escort', 'lead'])} " + r.choice([p["name"], f"the {of_person(k)}", f"the person wearing {article(p['wearing'])}"]) + f" from the {p['at']} to the {to}"
        goals = [("正しい人を案内した", lambda w: ("guide", k, to) in w.log)]
    return dict(kind="GPSR", request=text, boss="operator", world=w, goals=goals, verbs=BASIC, sizes=sizes, notes="いつもの置き場所: " + "、".join(f"{c}は{p}" for c, p in HOME_OF.items()) + "。ただし違う所にあることもある")

def hri(seed):
    r = random.Random(1000 + seed)
    w = World({"entrance": [], "living room": ["sofa", "left armchair", "right armchair", "tv stand"], "kitchen": ["dinner table", "counter"], "bedroom": ["bed"], "laundry": ["laundry table"]}, ["dinner table", "counter", "tv stand", "bed", "laundry table"])
    a, b = r.sample(NAMES, 2)
    d, e = r.sample(["coke", "milk", "orange juice", "green tea", "coffee", "lemonade"], 2)
    look = r.sample([f"{c} {t}" for c in COLORS for t in CLOTHES], 3)
    w.person("host", "living room", "tv stand", says="I am the host. Follow me, I will show you where to put it.", leads=r.choice(["bedroom", "laundry", "kitchen"]))
    drop = w.people["host"]["leads"]
    taken = r.choice(["sofa", "left armchair", "right armchair"])
    w.person("seated person", "living room", taken, pose="sitting", wearing=look[2])
    person = lambda name, wearing, says: dict(room="entrance", at=None, name=name, pose="standing", gesture=None, wearing=wearing, says=says, leads=None)
    w.arrivals = [dict(watch=None, room=None, people=dict(guest1=person(a, look[0], f"Hi, I'm {a}. My favorite drink is {d}.")), things={}, news="玄関のチャイムが鳴った。1人目の客 guest1 が entrance に来た", keys=["guest1"]),
                  dict(watch="guest1", room="living room", people=dict(guest2=person(b, look[1], f"Hello, I'm {b}. I like {e}. I brought this bag for the host.")), things=dict(bag="guest2"), news="玄関のチャイムが鳴った。2人目の客 guest2 が entrance に来た", keys=["guest2"])]
    seats = {"sofa", "left armchair", "right armchair"} - {taken}
    seat = lambda w, g: w.people.get(g, {}).get("at") in seats
    goals = [("1人目に名前と飲み物を聞いた", lambda w: any(x[0] == "ask" and x[1] == "guest1" for x in w.log)), ("1人目を空いた席へ案内した", lambda w: seat(w, "guest1")),
             ("2人目に名前と飲み物を聞いた", lambda w: any(x[0] == "ask" and x[1] == "guest2" for x in w.log)), ("2人目を別の空いた席へ案内した", lambda w: seat(w, "guest2") and w.people["guest1"]["at"] != w.people["guest2"]["at"]),
             ("1人目に2人目の名前と飲み物を紹介した", lambda w: said(w, "guest1", b) and said(w, "guest1", e)), ("2人目に1人目の名前と飲み物を紹介した", lambda w: said(w, "guest2", a) and said(w, "guest2", d)),
             ("荷物を受け取った", lambda w: ("pick", "bag") in w.log), ("ホストについて行った", lambda w: ("follow", "host", drop) in w.log), ("ホストの示す場所に荷物を置いた", lambda w: "bag" in w.things and w.room_of(w.things["bag"]) == drop)]
    text = ("You are the receptionist at my party. Two guests arrive one after the other at the entrance. Ask each guest for their name and favorite drink, guide them to a free seat in the living room "
            "(sofa, left armchair or right armchair). When both are seated, introduce them to each other: tell each guest the other guest's name and favorite drink. "
            "The second guest brings a bag for me. Take the bag, then follow me and put it on the floor where I stop.")
    return dict(kind="HRI", check=True, floor=True, request=text, boss="host", world=w, goals=goals, verbs=BASIC, rounds=20, think=150, notes="席には1人しか座れない")

def pick_and_place(seed):
    r = random.Random(2000 + seed)
    shelves = {"cabinet shelf 1": "drink", "cabinet shelf 2": "food", "cabinet shelf 3": "fruit", "cabinet shelf 4": "toy"}
    f = {"kitchen": ["dinner table", "counter", "cooking table", "dishwasher", "kitchen trash bin", *shelves], "living room": ["coffee table"]}
    w = World(f, ["dinner table", "counter", "cooking table", "dishwasher", *shelves], closed=["dishwasher"])
    w.person("operator", "living room")
    on = [("coke", "cabinet shelf 1"), ("instant noodles", "cabinet shelf 2"), ("lemon", "cabinet shelf 3")]
    other = r.sample(["pepsi", "red bull", "apple", "peach", "rubiks cube"], 4)
    dirty = [r.choice(["fork", "knife"]), "cup", "plate"]
    w.things = {**dict(on), "milk": "cabinet shelf 1", "cornflakes": "cabinet shelf 2", "bowl": "cooking table", "spoon": "cooking table", "seaweed": "dinner table", "pringles": "kitchen floor",
                **{n: "dinner table" for n in dirty + other[:2]}, **{n: "counter" for n in other[2:]}}
    if "rubiks cube" not in other: w.things["rubiks cube"] = "cabinet shelf 4"
    right = lambda n: next(s for s, c in shelves.items() if c == THINGS[n][0])
    goals = [(f"{n} を食洗機へ", lambda w, n=n: w.things[n] == "dishwasher") for n in dirty] + [(f"{n} をゴミ箱へ", lambda w, n=n: "trash" in w.things[n]) for n in ("seaweed", "pringles")]
    goals += [(f"{n} を似た物の棚へ", lambda w, n=n: w.things[n] == right(n)) for n in other] + [(f"朝食の {n} を食卓へ", lambda w, n=n: w.things[n] == "dinner table") for n in ("bowl", "spoon", "cornflakes", "milk")]
    text = ("Clean up the kitchen and prepare breakfast. Put the dirty dishes and cutlery from the dinner table into the dishwasher. Snacks are trash: throw them into the kitchen trash bin, also the one on the floor. "
            "Put all other objects from the dinner table and the counter on the cabinet shelf that holds similar objects. Then set breakfast on the dinner table: bowl, spoon, cornflakes and milk.")
    return dict(kind="Pick and Place", check=True, request=text, boss="operator", world=w, goals=goals, verbs=["move", "pick", "place", "say", "open"], rounds=24, think=200, start="kitchen", notes="cooking table にある bowl と spoon はきれいで、朝食用")

def restaurant(seed):
    r = random.Random(3000 + seed)
    tables = [f"table {i}" for i in range(1, 6)]
    w = World({"kitchen bar": [], **{t: [] for t in tables}}, tables, start="kitchen bar")
    w.person("barman", "kitchen bar", says="The items are on the kitchen bar. Please take them.")
    menu = ["coke", "pepsi", "milk", "red bull", "apple", "peach", "lemon", "pringles", "instant noodles"]
    w.things = {n: "kitchen bar" for n in menu}
    call = sorted(r.sample(tables, 2))
    items = r.sample(menu, 4)
    orders = {t: items[2 * i:2 * i + 2] for i, t in enumerate(call)}
    for i, t in enumerate(tables): w.person(f"customer{i + 1}", t, gesture="waving" if t in call else None, pose="sitting", says=f"I would like {orders[t][0]} and {orders[t][1]}, please." if t in call else "I am fine, thank you.")
    w.arrivals = [dict(watch=None, room=None, people={}, things={}, keys=[f"customer{t[-1]}" for t in call], news=f"{call[0]} の customer{call[0][-1]} と {call[1]} の customer{call[1][-1]} が手を振って呼んでいる")]
    goals = []
    for t in call:
        c = f"customer{t[-1]}"
        goals += [(f"{t} の注文を聞いた", lambda w, c=c: any(x[0] == "ask" and x[1] == c for x in w.log))] + [(f"{n} を {t} へ届けた", lambda w, n=n, t=t, c=c: w.things[n] in (t, c)) for n in orders[t]]
    goals.append(("頼まれていない物を運ばなかった", lambda w: sum(x[0] == "pick" for x in w.log) > 0 and all(w.things[n] == "kitchen bar" for n in menu if n not in items)))
    text = "You are the waiter of this restaurant. Go to every customer who is calling, take the order, fetch the ordered items from the kitchen bar and put them on the customer's table."
    return dict(kind="Restaurant", check=True, request=text, boss="barman", world=w, goals=goals, verbs=["move", "pick", "place", "give", "say", "ask"], rounds=20, think=150)

def laundry(seed):
    r = random.Random(4000 + seed)
    w = World({"laundry": ["laundry table", "washing machine", "laundry basket", "shelf"], "living room": ["sofa"]}, ["laundry table", "laundry basket", "shelf"], closed=["washing machine"])
    w.person("operator", "living room")
    shirts = r.sample(["black shirt", "blue shirt", "grey shirt", "white shirt"], 4)
    w.things = {shirts[0]: "laundry table", shirts[1]: "laundry basket", shirts[2]: "washing machine", shirts[3]: "washing machine"}
    goals = [("洗濯機を開けた", lambda w: ("open", "washing machine") in w.log)] + [(f"{s} を台に運んだ", lambda w, s=s: w.things[s] == "laundry table") for s in shirts[1:]] + [(f"{s} をたたんだ", lambda w, s=s: s in w.folded) for s in shirts]
    return dict(kind="Laundry", check=True, request="Do the laundry: bring all clothes from the washing machine and the laundry basket to the laundry table and fold every piece of clothing on the table.", boss="operator", world=w, goals=goals,
                verbs=["move", "pick", "place", "say", "open", "fold"], rounds=18, think=150)

def finals(seed):
    r = random.Random(5000 + seed)
    w = World(closed=["dishwasher"])
    w.closed = set()
    w.person("operator", "living room", "sofa")
    a, b = r.sample(["bedroom", "laundry", "kitchen"], 2)
    want, need = r.choice(["coke", "pepsi"]), r.choice(["the time", "your teams name"])
    w.person("person1", a, None, "Jane", gesture="raising their right arm", says=f"Please bring me a {want}.")
    w.person("person2", b, None, "Robin", gesture="raising their left arm", says=f"Please tell me {need}.")
    lost = r.sample(["apple", "sponge", "rubiks cube", "toothpaste", "peach"], 2)
    spots = r.sample(["sofa", "bedside table", "washing machine", "tv stand"], 2)
    w.things = {"coke": "cabinet", "pepsi": "cabinet", "plate": "dishwasher", "seaweed": "living room floor", "pringles": f"{a} floor", "lemon": "dinner table", **dict(zip(lost, spots))}
    goals = [("床の seaweed を捨てた", lambda w: "trash" in w.things["seaweed"]), ("床の pringles を捨てた", lambda w: "trash" in w.things["pringles"])]
    goals += [(f"{n} をいつもの場所へ戻した", lambda w, n=n: w.things[n] == HOME_OF[THINGS[n][0]]) for n in lost]
    goals += [("食洗機を閉めた", lambda w: "dishwasher" in w.closed), ("手を上げた Jane の頼みを聞いた", lambda w: any(x[0] == "ask" and x[1] == "person1" for x in w.log)), (f"Jane に {want} を渡した", lambda w: w.things[want] == "person1"),
              ("手を上げた Robin の頼みを聞いた", lambda w: any(x[0] == "ask" and x[1] == "person2" for x in w.log)), ("Robin に答えた", lambda w: said(w, "person2", r"10[: ]30|half past ten" if need == "the time" else "tsukushi"))]
    text = ("Look after the household. Go through all rooms and solve every problem you find: throw objects lying on the floor into the trash, return objects that are not at their usual place, close the dishwasher, "
            "and ask people who raise their arm what they need and do it.")
    return dict(kind="Finals", check=True, request=text, boss="operator", world=w, goals=goals, verbs=["move", "pick", "place", "give", "say", "ask", "open"], rounds=24, think=200, notes="いつもの置き場所: " + "、".join(f"{c}は{p}" for c, p in HOME_OF.items()))

MAKE = {"gpsr": (gpsr, 30), "hri": (hri, 2), "pick": (pick_and_place, 2), "restaurant": (restaurant, 2), "laundry": (laundry, 2), "finals": (finals, 2)}

FLAGS = dict(notes="", sizes=False, check=False, floor=False, rounds=12, think=90)

def export(task):
    """Everything but the scoring, as JSON: the app runs the same tasks (App/RobotAtHomeTasks.json)."""
    w = task["world"]
    world = dict(furniture=[[r, f] for r, f in w.furniture.items()], put=w.put, start=w.room, closed=sorted(w.closed), can_open=sorted(w.can_open), slip=sorted(w.slip),
                 things=[[n, at] for n, at in w.things.items()], people=[[k, p] for k, p in w.people.items()],
                 arrivals=[dict(x, people=[[k, p] for k, p in x["people"].items()], things=[[n, at] for n, at in x["things"].items()]) for x in w.arrivals])
    return dict({k: task.get(k, v) for k, v in FLAGS.items()}, kind=task["kind"], request=task["request"], boss=task["boss"], verbs=task["verbs"], world=world)

# ---------------------------------------------------------------- running

def server(port, seed):
    def think(system, user, rules):
        body = dict(messages=[dict(role="system", content=system), dict(role="user", content=user)], temperature=.3, seed=seed, max_tokens=480, chat_template_kwargs=dict(enable_thinking=False), grammar=rules)
        d = post(f"http://127.0.0.1:{port}/v1/chat/completions", body)
        t = d.get("timings", {})
        return d["choices"][0]["message"]["content"], d["usage"]["completion_tokens"], d["usage"]["prompt_tokens"], round(t.get("prompt_ms", 0) + t.get("predicted_ms", 0))
    return think

def post(url, body):
    return json.load(urllib.request.urlopen(urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json"}), timeout=600))

def on_phone(url, task, index, seed):
    d = post(url + "/api/robot/athome", dict(task=index, seed=seed))
    if d.get("request") != task["request"]: raise SystemExit(f"the app has other tasks: {d.get('error') or d.get('request')}")
    w, end = task["world"], d["end"]
    w.things, w.closed, w.folded, w.log = {n: at for n, at in end["things"]}, set(end["closed"]), set(end["folded"]), [tuple(x) for x in end["log"]]
    for k, room, at in end["people"]: w.people.setdefault(k, {}).update(room=room, at=at or None)
    points = [(name, bool(check(w))) for name, check in task["goals"]]
    return dict(points=points, share=sum(p for _, p in points) / len(points), ok=all(p for _, p in points), finished=d["finished"], rounds=d["rounds"])

def main(name, backend, seeds=1, only=None):
    jobs = [(k, i, sd) for k, (_, n) in MAKE.items() if not only or k in only.split(",") for i in range(n) for sd in range(seeds)]
    folder, rows = os.path.join(HERE, "results", "athome"), []
    os.makedirs(folder, exist_ok=True)
    def one(j):
        task = MAKE[j[0]][0](j[1])
        start = time.time()
        index = sum(MAKE[k][1] for k in list(MAKE)[:list(MAKE).index(j[0])]) + j[1]
        r = on_phone(backend, task, index, j[2]) if backend.startswith("http") else run(task, server(backend, j[2]))
        return dict(task=j[0], case=j[1], seed=j[2], request=task["request"], seconds=round(time.time() - start, 1), **r)
    with ThreadPoolExecutor(1 if backend.startswith("http") else 4) as pool:
        for r in pool.map(one, jobs):
            rows.append(r)
            print(f"{'○' if r['ok'] else '△' if r['share'] else '×'} {r['task']}{r['case']} {sum(p for _, p in r['points'])}/{len(r['points'])} 計画{len(r['rounds'])}回 {r['seconds']}秒 {r['request'][:80] if r['task'] == 'gpsr' else ''}" + ("" if r["ok"] else " ✗" + "、".join(n for n, p in r["points"] if not p)), flush=True)
            json.dump(dict(model=name, rows=rows), open(os.path.join(folder, name + ".json"), "w"), ensure_ascii=False)
    print(f"== {name}")
    for k in dict.fromkeys(r["task"] for r in rows):
        R = [r for r in rows if r["task"] == k]
        X = [x for r in R for x in r["rounds"]]
        print(f"   {k}: 完全達成{sum(r['ok'] for r in R)}/{len(R)} 小目標{100 * sum(r['share'] for r in R) / len(R):.0f}% 計画{len(X) / len(R):.1f}回 出力{sum(x['tokens'] for x in X) / len(X):.0f}トークン/回 入力最大{max(x['prompt'] for x in X)} 1回{sum(x['ms'] for x in X) / len(X) / 1000:.1f}秒")

if __name__ == "__main__":
    for k, (make, n) in MAKE.items():
        for i in range(n):
            t = make(i)
            got = [bool(c(t["world"])) for _, c in t["goals"]]
            assert not all(got), (k, i, "passes without doing anything")
    if len(sys.argv) < 3:
        for i in range(30): print(i, gpsr(i)["request"])
        data = dict(facts=FACTS, things=[[n, *v] for n, v in THINGS.items()], tasks=[export(make(i)) for make, n in MAKE.values() for i in range(n)])
        json.dump(data, open(os.path.join(HERE, "..", "App", "RobotAtHomeTasks.json"), "w"), ensure_ascii=False, separators=(",", ":"))
        print("テスト自体の確認: OK。App/RobotAtHomeTasks.json を書き出した")
    else: main(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 1, sys.argv[4] if len(sys.argv) > 4 else None)
