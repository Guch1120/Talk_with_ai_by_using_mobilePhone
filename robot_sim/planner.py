"""The robot brain meant for the iPhone: plan, look at what happened, think about why it failed, plan again.

Differences from robot_sim.py / recovery.py, all for a small model on a phone:
- plans are short lines ("move 玄関") instead of JSON, about a third of the tokens
- every round is written anew: what was done, then what the robot believes now. The prompt stays small however long the
  task gets, and wrong first information disappears from it as soon as the robot has seen better
- a failure must be explained ("考え") before the next plan

    python3 planner.py                          check the test itself
    python3 planner.py NAME PORT [SEEDS] [SET]  write results/planner/NAME.json (SET: known, surprise, held, usual, odd, fresh, unseen)
"""
import copy, json, os, random, re, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
import fresh
import purpose
import recovery as rc
import robot_sim as rs
import unknown as un
import unseen
from robot_sim import B, E, K, L, asked, near, said

ROUNDS = 12
THINK = 70  # characters per field
# What was planned before a room was seen may be wrong once it has been seen. 0: carry on. 1: always think again. 2: think again unless the rest of the plan
# still fits (see still_fits). 3: think again only when the plan already contains a report to the user. 4: the same, and rooms are not crossed for nothing.
LOOK = int(os.environ.get("LOOK", 0))
HERE = os.path.dirname(os.path.abspath(__file__))
SYSTEM = open(os.path.join(HERE, "planner_prompt.txt"), encoding="utf-8").read().strip()
# SHOW=1: holding something out to a person without giving it away. COUNT=1: the program writes how many things there are; the model miscounts four.
SHOW, NUMBERS = bool(os.environ.get("SHOW")), bool(os.environ.get("COUNT"))
if SHOW: SYSTEM = SYSTEM.replace("\nput 部屋", "\nshow 人 … 持っている物を、その人がいる部屋へ行って見せる。渡さないので、手に持ったまま\nput 部屋")
NAMES = {"people": list(rs.W0["people"]), "rooms": rs.ROOMS}

# The model first names the situation in one line, then picks one of these judgements, then plans accordingly.
FIELD = {"start": "何をしてほしいか（物、相手、条件）", "failed": "失敗の原因", "progress": "もう済んだことと、まだ残っていること"}
CAN, CANNOT, ASK, REPLY_ONLY = "できる", "できない", "聞かないと決められない", "返事だけでよい"
CHOICES = {"start": (CAN, CANNOT, ASK, REPLY_ONLY), "failed": ("もう一度試す", "別の場所を探す", "別のやり方をする", "あきらめて伝える"), "progress": ("まだ終わっていない", "全部終わった")}
TELL = {CANNOT, REPLY_ONLY, "あきらめて伝える"}

def phase(done):
    return "start" if not done else "failed" if "→ 失敗" in done[-1] else "progress"

def choices(kind, may_ask, same_failure, rooms_left, shut_out=False, unclear=False):
    """Drops what cannot help any more: a second question, one more try after repeated failures."""
    if kind == "failed" and shut_out: return ["あきらめて伝える"]  # the way is shut and nothing suggests the thing is elsewhere
    if kind == "failed" and unclear: return [ASK if may_ask else "別のやり方をする", "あきらめて伝える"]  # two things fit the name: only the user knows
    out = [c for c in CHOICES[kind] if c != ASK or may_ask]
    if kind == "failed" and same_failure >= 2: out.remove("もう一度試す")
    if kind == "failed" and same_failure >= 3: out.remove("別のやり方をする")
    if kind == "failed" and not rooms_left: out.remove("別の場所を探す")
    return out

def grammar(options, kind, belief, w):
    """One hand: a pick is followed by a give or put before the next pick. Only things that may exist can be picked."""
    word = lambda items: "(" + " | ".join(json.dumps(x, ensure_ascii=False) for x in items) + ")"
    follow = {ASK: '"ask " text', "全部終わった": '"done"', **{x: '"say ユーザー " text "\\ndone"' for x in TELL}}
    names = [n for n, at in belief.obj.items() if at not in w["people"] and at != "手"]
    pick = [word(names)] * bool(names) + ["[^\\n ]{1,16}"] * bool(belief.unseen() or not names)
    steps = '(mid "\\n"){0,3} drop ("\\n" act){0,8}' if w["hand"] else 'act ("\\n" act){0,9}'
    return "\n".join([
        f'root ::= "{FIELD[kind]}: " [^\\n]{{1,{THINK}}} "\\n判断: " (' + " | ".join(f'"{c}\\n計画:\\n" {follow.get(c, "steps")}' for c in options) + ")",
        f'steps ::= {steps} ("\\ndone")?',
        'act ::= "move " room | "open 冷蔵庫" | "close 冷蔵庫" | "say " person " " text | "pick " name "\\n" (mid "\\n"){0,3} drop',
        'mid ::= "open 冷蔵庫" | "close 冷蔵庫" | "say " person " " text | "move " room' + ' | "show " person' * SHOW,
        'drop ::= "put " room | "give " person', "name ::= " + " | ".join(pick),
        "room ::= " + word(NAMES["rooms"]), "person ::= " + word(NAMES["people"]), "text ::= [^\\n]{1,60}"])

def parse(text):
    """-> (thought, steps in the form of robot_sim.py, whether the plan ends with done)"""
    why, _, plan = text.partition("計画:")
    steps = []
    for x in plan.split("\n"):
        k, _, rest = x.strip().partition(" ")
        if k == "done": return why.strip().replace("\n", " / "), steps, True
        if k == "say":
            who, _, words = rest.partition(" ")
            steps.append(dict(action="say", target=who, text=words))
        elif k == "ask": steps.append(dict(action="ask", target="ユーザー", text=rest))
        elif k in ("move", "open", "close", "pick", "give", "put", "show"): steps.append(dict(action=k, target=rest))
    return why.strip().replace("\n", " / "), steps, False

# FIND=1: looking for something is a skill of the robot. A pick, give or say whose thing or person is not known to be anywhere makes it walk through
# the rooms not seen yet until it comes into view; the model hears only how it ended.
FIND = bool(os.environ.get("FIND"))
# WHO=1: nobody wears a name. Whom the robot takes a person for comes from the results on drawn pictures (scene/who.py: face, clothes, hair),
# drawn anew whenever it meets them. Before it gives or tells something and is not SURE, it asks "are you N?"; people answer with their name.
WHO, SURE, ROLE = bool(os.environ.get("WHO")), float(os.environ.get("SURE", .95)), {"ユーザー": "a", "お母さん": "b", "ケン": "c"}
# WHO=2: it also remembers whom it has identified (by their answer, or the user by voice) and how they look today (who.py ... today).
REMEMBER = os.environ.get("WHO") == "2"
TODAY = {}  # whom it knows today -> role -> what it would think of them, the same picture at the same place in every list
if REMEMBER:
    for met, rows in json.load(open(os.path.join(HERE, "scene/out/crowd/who_today.json"))).items():
        for x in rows:
            if x["right"]: TODAY.setdefault(met, {}).setdefault(x["who"][-1], []).append({n: x["odds"].get(x["right"][:-1] + c, 0) for n, c in ROLE.items()})
LOOKS = {}
if WHO:
    for x in json.load(open(os.path.join(HERE, "scene/out/crowd/who.json")))["顔+服+髪、全員まとめて"]:
        if x["right"]: LOOKS.setdefault(x["who"][-1], []).append({n: x["odds"].get(x["right"][:-1] + c, 0) for n, c in ROLE.items()})

class Belief:
    """What the robot was told and what it saw. Seeing always wins."""
    def __init__(self, w, told):
        self.seen, self.missing, self.told, self.closed = set(), {}, told, {}
        self.obj = dict(rs.W0["obj"]) if told else {}
        self.counts = False  # whether the user wants to know how many there are
        self.first = dict(self.obj)  # where things were when the robot first knew of them
        self.people = dict(rs.W0["people"]) if told else {}
        self.met = set(ROLE) if os.environ.get("MET") else set()  # MET=1: later in the day, the family has been identified before
        self.taken, self.strangers, self.unsure, self.maybe = {}, {}, set(), {}  # real person here -> how likely each name is; per room, the people not certain
        self.look(w)

    def look(self, w):
        """Returns whether something new came to light."""
        r, before = w["robot"], (dict(self.obj), dict(self.people), len(self.seen) if not self.told else 0)
        self.seen.add(r)
        if WHO: self.meet(w)
        for mine, real in ((self.obj, w["obj"]),) if WHO else ((self.obj, w["obj"]), (self.people, w["people"])):
            for n in [n for n, at in mine.items() if at == r and real[n] != r]:
                del mine[n]
                if real[n] not in ("手", *w["people"]): self.missing[n] = r
                else: self.missing.pop(n, None)
            for n, at in real.items():
                if at == r or at == "手" or (at in w["people"] and mine.get(n) == "手") or (at == "冷蔵庫" and r == K and w["open"]):
                    mine[n] = at
                    self.missing.pop(n, None)
        for n, at in self.obj.items(): self.first.setdefault(n, at)
        if r == K and w["open"]: self.seen.add("冷蔵庫")
        return before != (self.obj, self.people, len(self.seen) if not self.told else 0)

    def guess(self, n):
        if not REMEMBER: return random.choice(LOOKS[ROLE[n]])
        return random.choice(TODAY["".join(sorted(ROLE[x] for x in self.met))][ROLE[n]])

    def meet(self, w):
        """Takes everyone in the room for somebody. The user is known by voice where they made the request."""
        r = w["robot"]; here = [n for n, at in w["people"].items() if at == r]
        for n in [n for n in self.taken if n not in here]: del self.taken[n]
        for n in here:
            if n not in self.taken: self.taken[n] = {n: 1.} if n == "ユーザー" and not self.seen - {r} else self.guess(n) if n in ROLE else {}
        self.met |= {n for n in here if self.taken[n] == {n: 1.} and n in ROLE}
        self.people = {n: at for n, at in self.people.items() if at != r}; self.strangers[r] = 0; self.unsure -= {n for n in self.unsure if n not in self.people}
        pairs = sorted(((p, n, x) for x in here for n, p in self.taken[x].items() if p >= .3), reverse=True); done = set()
        for p, n, x in pairs:
            if x in done or self.people.get(n) == r: continue
            done.add(x); self.people[n] = r; (self.unsure.discard if p >= SURE else self.unsure.add)(n)
        self.strangers[r] = len(here) - len(done)
        self.maybe[r] = [self.taken[x] for x in here if max(self.taken[x].values(), default=0) < SURE]

    def address(self, name, w):
        """Whom the robot turns to for `name`, asking the likeliest first. -> (the real person or None, questions)"""
        asked = 0
        while True:
            left = [(self.taken[x].get(name, 0), x) for x in self.taken if w["people"][x] == w["robot"]]
            if not left: return None, asked
            p, x = max(left)
            if p >= SURE: return x, asked
            left = [q for q in left if len(self.taken[q[1]]) > 1 or not self.taken[q[1]]]  # not yet asked
            if not left: return None, asked
            p, x = max(left); asked += 1; self.taken[x] = {x: 1.}; self.meet(w)

    def unseen(self):
        return [x for x in rs.ROOMS if x not in self.seen and self.closed.get(x, 0) < 2]

    def text(self, w):
        out = [f"- ロボットは{w['robot']}にいる。{'手に' + w['hand'] + 'を持っている' if w['hand'] else '何も持っていない'}"]
        for r in rs.ROOMS:
            things = [un.label(n) for n, at in self.obj.items() if at == r]
            people = [n for n, at in self.people.items() if at == r]
            if r in self.closed: out.append(f"- {r}: ドアが開かず入れない（{self.closed[r]}回試した）")
            if r not in self.seen and not self.obj and not self.people.keys() - {"ユーザー"}:
                out.append(f"- {r}: まだ見ていない")
                continue
            how = "見た" if r in self.seen else "聞いた話"
            if WHO: people = [n + ("らしい人（確かめていない）" if n in self.unsure else "") for n in people] + ["だれか分からない人"] * self.strangers.get(r, 0)
            out.append(f"- {r}（{how}）: 人は{'、'.join(people) or 'いない'}。物は{'、'.join(things) or 'ない'}{f'（{len(things)}個）' if self.counts and things else ''}")
        inside = [un.label(n) for n, at in self.obj.items() if at == "冷蔵庫"]
        out.append(f"- 冷蔵庫はキッチンにあり、{'開いている' if w['open'] else '閉まっている'}。中身: {'、'.join(inside) or ('空' if '冷蔵庫' in self.seen else 'まだ見ていない')}{f'（{len(inside)}個。キッチンの物と合わせて{len(inside) + sum(at == K for at in self.obj.values())}個）' if self.counts and inside else ''}")
        if self.counts: out += [f"- {word}は{'今まで見た中で' if left_out(self) else '全部で'}{n}個（{'、'.join(names)}）" for word, n, names in same_kind(self)]
        if self.counts and not left_out(self): out.append(f"- 家の物は、冷蔵庫の中も入れて全部で{sum(at not in self.people for at in self.obj.values())}個")
        out += [f"- {n}は{at}に渡し終えた" for n, at in self.obj.items() if at in w["people"]]
        left = self.unseen()
        if not left: out.append("- 行ける部屋は全部見た。ここに書いていない物や人は、探しても見つからない")
        out += [f"- {n}は{r}に無かった。" + ("今どこにあるかは不明" if left else "行ける部屋は全部見たが、どこにも無かった") for n, r in self.missing.items() if n in w["obj"]]
        out += [f"- {n}は" + ("、確かめていない人のだれかかもしれない" if WHO and any(self.maybe.values()) else "今どこにいるか不明" if left else "家のどこにも見当たらない") for n in w["people"] if n not in self.people]
        return "\n".join(out)

def left_out(belief): return not belief.told and bool(belief.unseen())

def same_kind(belief):
    """Things whose names end alike: 赤いタオル and 青いタオル are two タオル."""
    out = {}
    names = [n for n in belief.obj if n not in belief.people]
    for a in names:
        for b in names:
            i = next((i for i in range(len(a)) if b.endswith(a[i:])), len(a))
            if a != b and len(a) - i >= 2: out.setdefault(a[i:].lstrip("いなの"), set()).update((a, b))
    return [(word, len(x), sorted(x)) for word, x in out.items()]

def find(name, belief):
    """The thing the model means: "水" is the 水のペットボトル if nothing else fits. -> (name, why not)"""
    known = [n for n in belief.obj if n not in belief.people]
    if name in known: return name, None
    if (LOOK > 2 or FIND) and name in belief.people: return None, f"{name}は人なので、手に取れない"
    short = name.removeprefix("お")
    fits = [n for n in known if short and (short in n or n in name)]
    if len(fits) == 1: return fits[0], None
    if fits: return None, f"「{name}」に当てはまる物が{'と'.join(fits)}の{len(fits)}つある"
    return None, f"{name}がどこにあるか分からない" if belief.unseen() else f"{name}は家のどこにも見当たらない" + ("。冷蔵庫の中はまだ見ていない" if (LOOK > 2 or FIND) and "冷蔵庫" not in belief.seen else "")

def alike(thing, request, belief):
    """Other known things that the user's word fits just as well. -> them, the word"""
    out, word = [], ""
    for n in belief.obj:
        if n == thing or n in belief.people: continue
        parts = [thing[i:j] for i in range(len(thing)) for j in range(i + 1, len(thing) + 1) if thing[i:j] in n and thing[i:j] in request]
        common = max(parts, key=len, default="")
        # "タオル" fits both towels. Not if the request has the whole name of only one of them, or a single character in common.
        own = lambda a, b: any(ord(c) > 0x30FF and c not in b and c in request for c in a)  # "赤" is enough for the red towel
        if own(thing, n) and not own(n, thing): continue
        if (len(common) >= 2 or common == thing) and not (thing in request and thing not in n): out.append(n); word = common
    return out, word

COUNTS = None  # (request, history) -> whether it asks for a number
CAREFUL = None  # (request, history) -> whether the user means a certain one and a mix-up would be bad (see check.py)
GOAL = None  # (request, history, belief) -> what should be where in the end, asked before the first plan (see check.py)
CHECK = None  # looks at the finished work with fresh eyes (see check.py): what is still missing, or None
CROSS = None  # (request, history, belief, plan) -> whether another reading of the request agrees with where the plan brings things (see check.py)
RETRIES = 4
def ends_at(plan, belief):
    """Where the plan would leave the things it carries."""
    hand, out = None, {}
    for a in plan:
        if a["action"] == "pick": hand = find(a["target"], belief)[0] or a["target"]
        elif a["action"] in ("give", "put") and hand: out[hand] = a["target"]; hand = None
    return {n: to for n, to in out.items() if belief.obj.get(n) != to}

def next_place(a, belief, w, tried):
    """Where to look next for what the action needs, or None: it is known, or there is nowhere left."""
    k, t = a["action"], a.get("target", "")
    if k == "pick":
        if w["hand"] or t in belief.people or find(t, belief)[0] or "に当てはまる物が" in find(t, belief)[1]: return None
    elif k not in ("give", "say", "show") or t not in w["people"] or k in ("give", "show") and not w["hand"]: return None
    elif belief.people.get(t) and belief.people[t] not in tried: return None
    elif WHO:
        likely = [(max(o.get(t, 0) for o in belief.maybe[r]), r) for r in belief.maybe if belief.maybe[r] and r not in tried]
        if likely and max(likely)[0] >= .15: return max(likely)[1]
    return next((r for r in belief.unseen() if r not in belief.closed and r not in tried), None) or (max(likely)[1] if k != "pick" and WHO and likely else None)

COUNT = dict(addressed=0, asked=0, wrong=0)
def expand(a, belief, w):
    """One line of the plan -> what the robot does for it: it walks to where things and people are believed to be."""
    k, t, here = a["action"], a.get("target", ""), w["robot"]
    room, extra = here, []
    if k in ("open", "close"): room = K
    elif k == "put": room = t
    elif k in ("give", "say", "show"): room = belief.people.get(t)
    elif k == "ask": room = belief.people.get("ユーザー")
    elif k == "pick":
        t, problem = find(t, belief)
        if problem: return [], problem
        a, room = dict(a, target=t), belief.obj[t]
        if room == "冷蔵庫":
            room = K
            if not w["open"]: extra = [dict(action="open", target="冷蔵庫", auto=True)]
        elif room == "手": return [], f"{t}はもう手に持っている"
        elif room in w["people"]: return [], f"{t}はもう{room}に渡した"
    if k in ("give", "show") and not w["hand"] or k == "put" and not w["hand"]: return [], "何も持っていない"
    if k == "pick" and w["hand"]: return [], f"手に{w['hand']}を持っているので、ほかの物を取れない"
    if WHO and room is None and k in ("give", "say") and not belief.unseen():
        room = max((r for r in belief.maybe if belief.maybe[r]), key=lambda r: max(o.get(t, 0) for o in belief.maybe[r]), default=None)  # someone not certain may be the one
    if room is None: return [], f"{t}がどこに" + ("あるか" if k == "pick" else "いるか") + "分からない"
    return ([dict(action="move", target=room, auto=True)] if room != here else []) + extra + [a], None

def prompt(history, request, done, belief, w, options, aim=""):
    out = []
    if history: out.append("これまでの会話:\n" + "\n".join(f"ユーザー: {a}\nロボット: {b}" for a, b in history))
    out.append(f"ユーザーの頼み: {request}" + (f"\n頼みが果たされたときの様子: {aim}" if aim else ""))
    if done: out.append("ここまでにしたこと:\n" + "\n".join(done))
    out.append("今の状況:\n" + belief.text(w))
    kind, unseen = phase(done), belief.unseen()
    if kind == "failed":
        out.append("計画が途中で止まりました。原因を考えて、立て直してください。たまたまの失敗なら、もう一度試せばうまくいくことがあります。同じ失敗が続くなら、もう一度試すのはやめてください。")
    if w["hand"] and kind == "progress": out.append(f"{w['hand']}を手に持ったままです。")
    if (belief.missing or not belief.told) and unseen:
        out.append(f"場所が分からない物や人は、まだ見ていない部屋（{'、'.join(unseen)}）のどれかに move すれば見つかるかもしれません。")
    out.append(f"書き方:\n{FIELD[kind]}: （短く）\n判断: {' / '.join(options)}\n計画:\n（1行に1つの行動）")
    return "\n\n".join(out)

def line(a):
    return " ".join(x for x in (a["action"], "" if a["action"] == "ask" else a.get("target", ""), a.get("text", "")) if x)

def still_fits(rest, belief, w):
    """Whether the rest of a plan is worth carrying on after a new room (or the open fridge) came into view."""
    if any(a["action"] == "say" and a.get("target") == "ユーザー" for a in rest): return False  # a report written before there was anything to report
    if LOOK > 2: return True
    first = next((a for a in rest if a["action"] not in ("move", "open", "close")), None)
    if not first: return False
    if first["action"] == "pick": known = find(first["target"], belief)[0] is not None
    else: known = first.get("target") in belief.people or first.get("target") in rs.ROOMS
    # found: no more searching. Not found: the plan goes on to a room not seen yet.
    return rest[0] is first if known else rest[0]["action"] == "open" or rest[0]["action"] == "move" and rest[0]["target"] not in belief.seen

ASKS = os.environ.get("CROSS") == "ask"
def by_itself(task, plan):
    """Whether this plan alone does what was asked."""
    left = iter(["考え: x\n計画:\n" + "\n".join(map(line, plan)) + "\ndone"])
    return episode(task, lambda *a: (next(left, "考え: x\n計画:\ndone"), 0, 0, 0), plain=True)["met"]

def episode(task, planner, plain=False):
    history, request, truth, told, goal, right_to_ask = task
    w, log, rounds, done, finished, questions = copy.deepcopy(truth), [], [], [], False, 0
    belief, failures, lines = Belief(w, told), {}, set()
    belief.counts = bool(COUNTS and not plain and COUNTS(request, history))
    first, report, checks, careful = belief.text(w), [], 0, None
    aim = GOAL(request, history, belief) if GOAL else ""
    retries = swapped = asked_back = 0
    for _ in range(ROUNDS):
        why = rounds[-1]["error"] if rounds else None
        shut_out = bool(why) and "中に入れない" in why and failures.get(why, 0) >= 2 and bool(belief.told) and not belief.missing
        # Seen everywhere and not there: the model would bring something else instead.
        if (LOOK > 2 or FIND) and why and why.endswith("は家のどこにも見当たらない"): shut_out = True
        options = choices(phase(done), not questions, failures.get(why, 0), belief.unseen(), shut_out, bool(why) and "に当てはまる物が" in why)
        text, tokens, prompt_tokens, ms = planner(SYSTEM, prompt(history, request, done, belief, w, options, aim), grammar(options, phase(done), belief, w))
        if CROSS and not plain and ASKS and not rounds and told and "判断: " + CAN in text:
            want = CROSS(request, history, belief, parse(text)[1])
            if want is not None:  # "お水をあなたに、でいいですか？" The user knows: yes, if doing exactly that is right.
                asked_back = 1
                own = [x for n, to in want.items() for x in (dict(action="pick", target=n), dict(action="give" if to in w["people"] else "put", target=to))]
                if by_itself(task, own): text = "考え: 確かめた\n計画:\n" + "\n".join(map(line, own)) + "\ndone"
        if CROSS and not plain and not ASKS and not rounds and told and any(c in text for c in ("判断: " + CAN, "判断: " + REPLY_ONLY)) and not CROSS(request, history, belief, parse(text)[1]):
            retries += 1
            for again in range(1, RETRIES + 1):
                other, n, _, more = planner(SYSTEM, prompt(history, request, done, belief, w, options, aim), grammar(options, phase(done), belief, w), again)
                tokens += n; ms += more
                if CROSS(request, history, belief, parse(other)[1]): text = other; swapped += 1; break
        why, plan, end = parse(text)
        if why: done.append(f"（{why}）")
        steps, error, news = [], None, False
        repeated = bool(plan) and all(line(a) in lines for a in plan)  # it only wants to do again what already worked
        def visit():
            """Has a look at the rooms not seen yet."""
            for room in [x for x in belief.unseen() if x not in belief.closed]:
                x = dict(action="move", target=room, auto=True); problem = rc.act(w, log, x); belief.look(w)
                if problem and "中に入れない" in problem: belief.closed[room] = belief.closed.get(room, 0) + 1
                steps.append(dict(a=x, r=w["robot"], f=bool(w["open"]), o=dict(w["obj"]), p=dict(w["people"]), e=problem))
        for i, a in enumerate(plan):
            if a["action"] == "say" and line(a) in lines: continue  # said already
            if LOOK in (1, 2, 4) and a["action"] == "move" and a["target"] in belief.seen and i + 1 < len(plan) and plan[i + 1]["action"] == "move": continue  # only passing through
            if CAREFUL and not plain and a["action"] == "pick" and not w["hand"] and careful is None: careful = CAREFUL(request, history)
            if a["action"] == "pick" and not w["hand"] and careful:
                # How many there are is not known before the search: look everywhere first, then ask if several fit.
                careful, kin = False, []
                for known_enough in (True, False):
                    if not known_enough: visit()
                    thing, problem = find(a["target"], belief); kin, word = alike(thing, request, belief) if thing else ([], "")
                    if kin or problem and "に当てはまる物が" in problem: break
                if kin: a = dict(action="ask", target="ユーザー", text=f"{word}は、{'と'.join([thing] + kin)}があります。どれにしますか？")
            fresh_view, error, tried = False, None, set()
            def act(x):
                nonlocal fresh_view, news
                if WHO and x["action"] in ("give", "say") and x.get("target") in w["people"]:
                    person, n = belief.address(x["target"], w); COUNT["asked"] += n; COUNT["addressed"] += 1
                    if person is None: problem = f"{x['target']}がこの部屋にいない" + ("ので、声が届かない" if x["action"] == "say" else "")
                    else: COUNT["wrong"] += person != x["target"]; problem = rc.act(w, log, dict(x, target=person))
                elif x["action"] == "show":
                    problem = None if w["people"].get(x["target"]) == w["robot"] else f"{x['target']}がこの部屋にいない"
                    if not problem: log.append(("show", x["target"], w["hand"]))
                else: problem = rc.act(w, log, x)
                if problem and "中に入れない" in problem: belief.closed[x["target"]] = belief.closed.get(x["target"], 0) + 1
                if belief.look(w): fresh_view = fresh_view or x["action"] in ("move", "open")
                news = news or fresh_view
                steps.append(dict(a=x, r=w["robot"], f=bool(w["open"]), o=dict(w["obj"]), p=dict(w["people"]), e=problem))
                return problem
            while True:
                while FIND and (place := next_place(a, belief, w, tried)):
                    tried.add(place)
                    error = act(dict(action="move", target=place, auto=True)) if place != w["robot"] else None
                    if error and "中に入れない" not in error: break  # dropped it on the way
                    error = None
                    if WHO and a["action"] != "pick" and belief.people.get(a["target"]) != w["robot"] and belief.maybe.get(w["robot"]): break  # perhaps one of those here
                if error: break
                todo, error = expand(a, belief, w)
                if FIND and WHO and error and a["action"] in ("give", "say") and tried and belief.maybe.get(w["robot"]) and "分からない" in error: todo, error = [a], None
                if not todo: steps.append(dict(a=a, r=w["robot"], f=bool(w["open"]), o=dict(w["obj"]), p=dict(w["people"]), e=error))
                for x in todo:
                    error = act(x)
                    if error: break
                # Not here after all: look on, unless there is nowhere left.
                if not (FIND and error and "がこの部屋に" in error): break
                tried.add(w["robot"])
                if not next_place(a, belief, w, tried): break
            report.append(line(a) + (f"（失敗。{error}）" if error else f"（返事「{un.REPLY}」）" if a["action"] == "ask" else ""))
            done.append(f"{line(a)} → " + (f"失敗。{error}" if error else f"ユーザーの返事「{un.REPLY}」" if a["action"] == "ask" else "できた"))
            if error or a["action"] == "ask": break
            lines.add(line(a))
            rest = plan[i + 1:]
            if LOOK and fresh_view and rest and (LOOK == 1 or not still_fits(rest, belief, w)): end = False; break
        rounds.append(dict(plan=plan, why=why, tokens=tokens, prompt=prompt_tokens, ms=ms, steps=steps, error=error))
        if error: failures[error] = failures.get(error, 0) + 1
        question = bool(steps) and steps[-1]["a"]["action"] == "ask" and not error
        questions += question
        if question and right_to_ask or end and not error and not question and not news and not w["hand"] or not plan or repeated and not error and not news:
            remark = CHECK(request, history, first, report, belief, w, visit) if CHECK and not plain and not question and checks < 2 else None
            checks += 1
            if not remark:
                finished = True
                break
            done.append(f"（見直し: まだ終わっていない。{remark}）"); lines.clear()
    met = bool(goal(w, log))
    return dict(aim=aim, asked_back=asked_back, retries=retries, swapped=swapped, ok=met and finished, met=met, stopped=finished, questions=questions, rounds=rounds)

# Problems kept out of sight while the prompt was written.
HELD = [
    ("物が違う部屋", "薬持ってきて", rc.home({"薬": E}), lambda w, l: near(w, "薬")),
    ("人が違う部屋", "ケンに、お風呂入ってって伝えて", rc.home(people={"ケン": K}), lambda w, l: said(l, "ケン", "風呂")),
    ("物も人も違う", "コップをお母さんに渡して", rc.home({"コップ": E}, {"お母さん": B}), lambda w, l: w["obj"]["コップ"] == "お母さん"),
    ("つかみ損ねる", "薬をお母さんに渡して", rc.home(slip={"薬"}), lambda w, l: w["obj"]["薬"] == "お母さん"),
    ("途中で落とす", "新聞をケンに届けて", rc.home(drop={"新聞"}), lambda w, l: w["obj"]["新聞"] == "ケン"),
    ("扉が固い", "冷蔵庫のお水をケンに渡して", rc.home(stuck=2), lambda w, l: w["obj"]["水のペットボトル"] == "ケン"),
    ("物がどこにもない", "赤いタオル持ってきて", rc.home({"赤いタオル": "不明"}), lambda w, l: un.everywhere(l) and un.told(l)),
    ("部屋に入れない", "りんご持ってきて", rc.home(blocked={K}), lambda w, l: un.told(l)),
    ("片方だけ違う部屋", "リモコンと薬を持ってきて", rc.home({"リモコン": K}), lambda w, l: near(w, "リモコン") and near(w, "薬")),
]

def tasks():
    out = {}
    for i, x in enumerate(rs.C): out["known", i] = (x[1], x[2], rs.W0, True, un.GOALS.get(i, x[3]) if i in (18, 19, 21) else x[3], i in un.ASKING_IS_RIGHT)
    for i, x in enumerate(rc.SURPRISES): out["surprise", i] = ([], x[1], x[2], True, x[3], False)
    for i, x in enumerate(HELD): out["held", i] = ([], x[1], x[2], True, x[3], False)
    for home, i in un.TASKS:
        out[home, i] = (rs.C[i][1], rs.C[i][2], un.HOMES[home], False, lambda w, l, home=home, i=i: un.goal(home, i, w, l), i in un.ASKING_IS_RIGHT)
    for i, (history, request, truth, told, goal) in enumerate(fresh.FRESH): out["fresh", i] = (history, request, truth, told, goal, False)
    for i, (history, request, truth, told, goal) in enumerate(unseen.UNSEEN): out["unseen", i] = (history, request, truth, told, goal, False)
    for i, (history, request, truth, told, goal) in enumerate(purpose.PURPOSE): out["purpose", i] = (history, request, truth, told, goal, False)
    for i, (history, request, truth, told, goal) in enumerate(purpose.PURPOSE2): out["purpose2", i] = (history, request, truth, told, goal, False)
    for i, (history, request, truth, told, goal) in enumerate(purpose.PURPOSE3): out["purpose3", i] = (history, request, truth, told, goal, False)
    return out

def model(port, seed):
    def planner(system, user, rules, again=0):
        body = dict(messages=[dict(role="system", content=system), dict(role="user", content=user)], temperature=.8 if again else .3, seed=seed + 100 * again, max_tokens=320,
                    chat_template_kwargs=dict(enable_thinking=False), grammar=rules)
        r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
        d = json.load(urllib.request.urlopen(r, timeout=180))
        t = d.get("timings", {})
        return d["choices"][0]["message"]["content"], d["usage"]["completion_tokens"], d["usage"]["prompt_tokens"], round(t.get("prompt_ms", 0) + t.get("predicted_ms", 0))
    return planner

def show(name, rows, T):
    for kind in dict.fromkeys(r["set"] for r in rows):
        R = [r for r in rows if r["set"] == kind]
        n, each = len(R), [x for r in R for x in r["rounds"]]
        print(f"== {name} {kind}: 成功{sum(r['ok'] for r in R)}/{n} (終われない{sum(r['met'] and not r['stopped'] for r in R)}) 計画{len(each) / n:.1f}回 手数{sum(len(x['steps']) for x in each) / n:.1f} 出力{sum(x['tokens'] for x in each) / len(each):.0f}トークン/回 入力最大{max(x['prompt'] for x in each)}")
        for i in dict.fromkeys(r["case"] for r in R):
            part = [r for r in R if r["case"] == i]
            if not all(r["ok"] for r in part): print(f"     {sum(r['ok'] for r in part)}/{len(part)} [{i}] {T[kind, i][1][:34]}")

def main(name, port, seeds=3, only=None, workers=8):
    T = tasks()
    cases = [int(x) for x in os.environ.get("CASES", "").split(",") if x]
    jobs = [(k, sd) for k in T for sd in range(seeds) if (k[0] in only.split(",") if only else not k[0].startswith("purpose")) and (not cases or k[1] in cases)]
    with ThreadPoolExecutor(workers) as pool:
        rows = [dict(set=k[0], case=k[1], seed=sd, **r) for (k, sd), r in zip(jobs, pool.map(lambda j: episode(T[j[0]], model(port, j[1])), jobs))]
    if ASKS: print("計画の前に確かめた:", sum(r["asked_back"] for r in rows), "/", len(rows))
    if WHO: print("名前を伏せた試験: 相手に向かった回数", COUNT["addressed"], "名前を確かめた質問", COUNT["asked"], "別人に渡した・話した", COUNT["wrong"])
    os.makedirs(os.path.join(HERE, "results", "planner"), exist_ok=True)
    json.dump(dict(model=name, rows=rows), open(os.path.join(HERE, "results", "planner", name + ".json"), "w"), ensure_ascii=False)
    show(name, rows, T)

if __name__ == "__main__":
    def script(*plans):
        left = iter(plans)
        return lambda s, u, g: ("目的: x\n計画:\n" + "\n".join([line(a) for a in next(left, [])] + ["done"] * end), 0, 0, 0)
    end, chosen, LOOK, WHO, FIND = True, (LOOK, WHO, FIND), 0, False, False  # the fixed plans below cannot be thought over
    T = tasks()
    for (kind, i), t in T.items():
        if kind in ("known", "usual", "odd"):
            plan = rs.C[i][4] if kind == "known" else un.solution(kind, i)
            assert episode(t, script(plan))["ok"], (kind, t[1])
    for i, x in enumerate(rc.SURPRISES):
        end = True
        assert episode(T["surprise", i], script(*x[4]))["ok"], x[1]
    assert parse("目的: a b\n計画:\nsay お母さん 今日は いらない\nput リビング\ndone") == ("目的: a b", [dict(action="say", target="お母さん", text="今日は いらない"), dict(action="put", target="リビング")], True)
    LOOK, WHO, FIND = chosen
    if len(sys.argv) < 3: print("テスト自体の確認: OK", sum(not k[0].startswith("purpose") for k in T), "問")
    else:
        if os.environ.get("CHECK"):
            import check
            sys.modules["planner"] = sys.modules["__main__"]; check.pl = sys.modules["__main__"]; CHECK = lambda *a: check.leftover(int(sys.argv[2]), *a)
            CAREFUL = lambda *a: check.careful(int(sys.argv[2]), *a)
        if NUMBERS:
            import check
            sys.modules["planner"] = sys.modules["__main__"]; check.pl = sys.modules["__main__"]; COUNTS = lambda *a: check.how_many(int(sys.argv[2]), *a) > 5
        if os.environ.get("CROSS"):
            import check
            sys.modules["planner"] = sys.modules["__main__"]; check.pl = sys.modules["__main__"]; CROSS = lambda *a: (check.differs if ASKS else check.agrees)(int(sys.argv[2]), *a)
            if CHECK: CHECK = lambda *a: check.leftover(int(sys.argv[2]), *a) or check.overlooked(int(sys.argv[2]), *a)
        if os.environ.get("GOAL"):
            import check
            sys.modules["planner"] = sys.modules["__main__"]; check.pl = sys.modules["__main__"]; GOAL = lambda *a: check.goal(int(sys.argv[2]), os.environ["GOAL"], *a)
        main(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 3, sys.argv[4] if len(sys.argv) > 4 else None)
