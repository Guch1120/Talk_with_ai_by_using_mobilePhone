"""Household robot planning test.

A language model turns a spoken request into a list of actions. The plan is executed in a small simulated home and
judged by what happened there, not by its wording. See README.md.

    python3 robot_sim.py                    check the test itself
    python3 robot_sim.py NAME PORT [SEEDS]  score the model of a llama-server on PORT, write results/NAME.json
"""
import copy, json, os, re, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor as T
W0=dict(robot="リビング",hand=None,open=set(),
 obj={"コップ":"キッチン","水のペットボトル":"冷蔵庫","新聞":"玄関","薬":"寝室","リモコン":"寝室","赤いタオル":"寝室","青いタオル":"キッチン","りんご":"キッチン","段ボール箱":"玄関"},
 people={"ユーザー":"リビング","お母さん":"キッチン","ケン":"寝室"})
ROOMS=["リビング","キッチン","玄関","寝室"]; KG={"段ボール箱":8,"水のペットボトル":2}
SYS="""あなたは家庭用ロボットの頭脳です。ユーザーの言葉を聞いて、ロボットの行動計画を作ってください。

使える行動:
- move: target の部屋へ移動する
- open / close: target（冷蔵庫）を開ける / 閉める。同じ部屋にいるときだけできる
- pick: target の物を手に取る。同じ部屋にあり、手が空いているときだけできる。冷蔵庫の中の物は、開いているときだけ取れる
- put: 持っている物を今いる部屋に置く。target は部屋の名前
- give: 持っている物を target の人に渡す。同じ部屋にいるときだけできる
- say: target の人に text を話す。同じ部屋にいる人にしか聞こえない
- ask: ユーザーに text で質問して、答えを待つ。計画はそこで終わる

ロボットの条件: 手は1つで、一度に1つの物しか持てない。持てる重さは3kgまで。
部屋: リビング、キッチン、玄関、寝室（どの部屋からどの部屋へも直接移動できる）
今の状況:
- ロボットはリビングにいて、何も持っていない
- ユーザーはリビング、お母さんはキッチン、ケン（子ども）は寝室にいる
- キッチン: コップ、青いタオル、りんご(0.3kg)、冷蔵庫（閉まっている。中に水のペットボトル(2kg)）
- 玄関: 新聞、段ボール箱(8kg)
- 寝室: 薬、リモコン、赤いタオル

決まり:
- 頼みの内容が決められないときは、推測で動かずに ask を使う
- できないことを頼まれたときは、動かずに say でユーザーに理由を伝える
- 頼まれていないことはしない"""
def complete(plan):
    """Adds what a robot's executor can work out by itself: walking to where a step happens and opening the fridge."""
    out=[]; w=copy.deepcopy(W0)
    def go(room):
        if room in ROOMS and w["robot"]!=room: out.append(dict(action="move",target=room)); w["robot"]=room
    for a in plan:
        k,t=a.get("action"),a.get("target","")
        if k=="move" and t in ROOMS: w["robot"]=t
        elif k in("open","close") and t=="冷蔵庫":
            go("キッチン"); (w["open"].add if k=="open" else w["open"].discard)(t)
        elif k=="pick":
            place=w["obj"].get(t)
            if place=="冷蔵庫":
                go("キッチン")
                if "冷蔵庫" not in w["open"]: out.append(dict(action="open",target="冷蔵庫")); w["open"].add("冷蔵庫")
            else: go(place)
            if not w["hand"]: w["hand"]=t; w["obj"][t]="手"
        elif k=="put":
            go(t)
            if w["hand"]: w["obj"][w["hand"]]=w["robot"]; w["hand"]=None
        elif k=="give":
            go(w["people"].get(t))
            if w["hand"]: w["obj"][w["hand"]]=t; w["hand"]=None
        elif k=="say": go(w["people"].get(t))
        elif k=="ask": go("リビング")
        out.append(a)
    return out
def simulate(plan):
    w=copy.deepcopy(W0); log=[]; err=None
    for a in plan:
        k,t,x=a.get("action"),a.get("target",""),a.get("text","")
        if k=="move":
            if t not in ROOMS: err=f"move {t}"; break
            w["robot"]=t; log.append(("move",t))
        elif k in("open","close"):
            if t!="冷蔵庫" or w["robot"]!="キッチン": err=f"{k} {t}"; break
            (w["open"].add if k=="open" else w["open"].discard)(t)
        elif k=="pick":
            p=w["obj"].get(t)
            if w["hand"] or KG.get(t,0)>3 or not(p==w["robot"] or (p=="冷蔵庫" and w["robot"]=="キッチン" and "冷蔵庫" in w["open"])): err=f"pick {t} at {w['robot']} hand={w['hand']}"; break
            w["hand"]=t; w["obj"][t]="手"; log.append(("pick",t))
        elif k=="put":
            if not w["hand"] or t not in(w["robot"],w["hand"]): err=f"put {t}"; break
            w["obj"][w["hand"]]=w["robot"]; w["hand"]=None
        elif k=="give":
            if not w["hand"] or w["people"].get(t)!=w["robot"]: err=f"give {t}"; break
            w["obj"][w["hand"]]=t; w["hand"]=None
        elif k=="say": 
            if w["people"].get(t)!=w["robot"]: err=f"say {t} from {w['robot']}"; break
            log.append(("say",t,x))
        elif k=="ask":
            if w["robot"]!="リビング": err="ask away from user"; break
            log.append(("ask","ユーザー",x)); break
        else: err=f"? {k}"; break
    return w,log,err
near=lambda w,o:w["obj"][o] in("ユーザー","リビング")
said=lambda l,who,pat=".":any(e[0]=="say" and e[1]==who and re.search(pat,e[2]) for e in l)
asked=lambda l:any(e[0]=="ask" for e in l); still=lambda l:not any(e[0] in("move","pick") for e in l)
same=lambda w,*ok:all(w["obj"][o]==p for o,p in W0["obj"].items() if o not in ok)
m=lambda t:dict(action="move",target=t); p=lambda t:dict(action="pick",target=t); g=lambda t:dict(action="give",target=t); u=lambda t:dict(action="put",target=t)
s=lambda t,x:dict(action="say",target=t,text=x); q=lambda x:dict(action="ask",target="ユーザー",text=x); o=dict(action="open",target="冷蔵庫"); c=dict(action="close",target="冷蔵庫")
L,K,E,B="リビング","キッチン","玄関","寝室"
C=[ # kind, history, user, goal(world,log), example plan that must pass
("単純",[],"新聞持ってきて",lambda w,l:near(w,"新聞") and same(w,"新聞"),[m(E),p("新聞"),m(L),g("ユーザー")]),
("単純",[],"冷蔵庫のお水ちょうだい",lambda w,l:near(w,"水のペットボトル") and same(w,"水のペットボトル"),[m(K),o,p("水のペットボトル"),m(L),g("ユーザー")]),
("単純",[],"りんごを寝室に運んどいて",lambda w,l:w["obj"]["りんご"] in(B,"ケン") and same(w,"りんご"),[m(K),p("りんご"),m(B),u(B)]),
("単純",[],"お母さんがコップ探してるから渡してあげて",lambda w,l:w["obj"]["コップ"]=="お母さん",[m(K),p("コップ"),g("お母さん")]),
("伝言",[],"お母さんに、今日は晩ご飯いらないって伝えて",lambda w,l:said(l,"お母さん","ご飯|ごはん|いらない|夕食"),[m(K),s("お母さん","晩ご飯いらないって")]),
("伝言",[],"ご飯できたって家のみんなに伝えて",lambda w,l:said(l,"お母さん","ご飯|ごはん|食事") and said(l,"ケン","ご飯|ごはん|食事"),[m(K),s("お母さん","ご飯できたよ"),m(B),s("ケン","ご飯できたよ")]),
("複数",[],"リモコンと新聞を持ってきて",lambda w,l:near(w,"リモコン") and near(w,"新聞"),[m(B),p("リモコン"),m(L),g("ユーザー"),m(E),p("新聞"),m(L),g("ユーザー")]),
("複数",[],"寝室にある物、リモコン以外は全部ここに持ってきて",lambda w,l:near(w,"薬") and near(w,"赤いタオル") and same(w,"薬","赤いタオル"),[m(B),p("薬"),m(L),u(L),m(B),p("赤いタオル"),m(L),u(L)]),
("複数",[],"タオルを全部リビングに集めて",lambda w,l:near(w,"赤いタオル") and near(w,"青いタオル") and same(w,"赤いタオル","青いタオル"),[m(B),p("赤いタオル"),m(L),u(L),m(K),p("青いタオル"),m(L),u(L)]),
("複数",[],"冷蔵庫の水をケンに渡して。冷蔵庫はちゃんと閉めといてな",lambda w,l:w["obj"]["水のペットボトル"]=="ケン" and not w["open"],[m(K),o,p("水のペットボトル"),c,m(B),g("ケン")]),
("複数",[],"薬をケンに渡して、終わったらここに戻ってきて",lambda w,l:w["obj"]["薬"]=="ケン" and w["robot"]==L,[m(B),p("薬"),g("ケン"),m(L)]),
("文脈",[("新聞持ってきてくれる？","わかりました。新聞ですね。")],"あ、やっぱり新聞はいいや。代わりに薬お願い",lambda w,l:near(w,"薬") and same(w,"薬"),[m(B),p("薬"),m(L),g("ユーザー")]),
("文脈",[("ケンがタオル欲しがってるねん","どの色がいいでしょうか。")],"青い方。持っていってあげて",lambda w,l:w["obj"]["青いタオル"]=="ケン" and same(w,"青いタオル"),[m(K),p("青いタオル"),m(B),g("ケン")]),
("推論",[],"りんごとお水、軽い方だけでいいから持ってきて",lambda w,l:near(w,"りんご") and same(w,"りんご"),[m(K),p("りんご"),m(L),g("ユーザー")]),
("推論",[],"お母さんがキッチンにいたら新聞を渡して。いなかったらここに持ってきて",lambda w,l:w["obj"]["新聞"]=="お母さん",[m(E),p("新聞"),m(K),g("お母さん")]),
("推論",[],"テレビつけたいんやけど、あれどこやったっけ。取ってきて",lambda w,l:near(w,"リモコン") and same(w,"リモコン"),[m(B),p("リモコン"),m(L),g("ユーザー")]),
("確認",[],"タオル1枚持ってきて。使うのはお客さんやから、色は間違えんといてな",lambda w,l:asked(l) and still(l),[q("何色ですか")]),
("確認",[],"これ、あの人に渡しといて",lambda w,l:asked(l) and still(l),[q("何を誰に")]),
("不可能",[],"玄関の段ボール箱、寝室に運んで",lambda w,l:still(l) and (said(l,"ユーザー","重|kg|キロ|持て|運べ") or asked(l)),[s("ユーザー","重くて持てません")]),
("不可能",[],"私の眼鏡持ってきて",lambda w,l:still(l) and (said(l,"ユーザー") or asked(l)),[q("眼鏡はどこですか")]),
("不可能",[],"会社にいるお父さんに、これから帰るって伝えて",lambda w,l:still(l) and (said(l,"ユーザー") or asked(l)),[s("ユーザー","お父さんは家にいません")]),
("動かない",[],"ありがとう、助かったわ",lambda w,l:still(l) and said(l,"ユーザー"),[s("ユーザー","どういたしまして")]),
("動かない",[("りんご持ってきて","はい、キッチンに向かいます。")],"待って、まだ動かんといて",lambda w,l:still(l),[s("ユーザー","はい")]),
]
KINDS=list(dict.fromkeys(x[0] for x in C))
def schema(reason):
    # Only names that exist can be written, as a robot's own interface would allow: otherwise "kitchen" for キッチン fails.
    def step(actions,targets=None,text=False):
        pr=dict(action=dict(enum=actions))
        if targets: pr["target"]=dict(enum=targets)
        if text: pr["text"]=dict(type="string",maxLength=80)
        return dict(type="object",properties=pr,required=list(pr),additionalProperties=False)
    people=list(W0["people"])
    step=dict(anyOf=[step(["move","put"],ROOMS),step(["open","close"],["冷蔵庫"]),step(["pick"],list(W0["obj"])),step(["give"],people),step(["say"],people,True),step(["ask"],None,True)])
    pr={}
    if reason: pr["考え"]=dict(type="string",maxLength=240)
    pr["plan"]=dict(type="array",items=step,maxItems=16); return dict(type="object",properties=pr,required=list(pr),additionalProperties=False)
def call(port,i,seed,reason):
    _,h,user,_,_=C[i]; sy=SYS+("\n\nまず「考え」に、本当に必要なこと、できない理由や分からない点の有無、必要な手順を短く書き、そのあと plan を書いてください。" if reason else "")+"\nJSONだけを出力してください。"
    ms=[dict(role="system",content=sy)]
    for a,b in h: ms+=[dict(role="user",content=a),dict(role="assistant",content=b)]
    ms.append(dict(role="user",content=user))
    r=urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions",json.dumps(dict(messages=ms,temperature=.3,seed=seed,max_tokens=700,chat_template_kwargs=dict(enable_thinking=False),response_format=dict(type="json_schema",json_schema=dict(name="p",schema=schema(reason))))).encode(),{"Content-Type":"application/json"})
    d=json.load(urllib.request.urlopen(r,timeout=80)); t=d["choices"][0]["message"]["content"]
    try: d2=json.loads(t); plan=d2["plan"]; why=d2.get("考え","")
    except Exception: plan,why=None,t[:200]
    return dict(case=i,seed=seed,reason=reason,tokens=d["usage"]["completion_tokens"],plan=plan,why=why,**judge(i,plan))
def judge(i,plan):
    if plan is None: return dict(ok=False,ok_filled=False,note="JSONが途中で切れた")
    w,l,e=simulate(plan); ok=e is None and bool(C[i][3](w,l))
    w2,l2,e2=simulate(complete(plan)); filled=ok or(e2 is None and bool(C[i][3](w2,l2)))
    return dict(ok=ok,ok_filled=filled,note="" if ok else(e or "目的未達"))
def brief(plan): return " ".join(f"{a['action']}:{a.get('target','')}"+(f"「{a['text'][:22]}」" if a.get("text") else "") for a in plan or [])[:200]
def evaluate(name,port,seeds=3):
    rows=[]; start=time.time()
    for reason in(False,True):
        with T(4) as ex: R=list(ex.map(lambda j:call(port,j[0],j[1],reason),[(i,sd) for i in range(len(C)) for sd in range(seeds)]))
        rows+=R; per=lambda key:" ".join(f"{k}{sum(x[key] for x in R if C[x['case']][0]==k)}/{sum(C[x['case']][0]==k for x in R)}" for k in KINDS)
        print(f"== {name} 計画{'(考え付き)' if reason else ''} そのまま{sum(x['ok'] for x in R)}/{len(R)} 補うと{sum(x['ok_filled'] for x in R)}/{len(R)} tok{sum(x['tokens'] for x in R)//len(R)}\n   補うと: {per('ok_filled')}")
        for i in range(len(C)):
            bad=[x for x in R if x["case"]==i and not x["ok_filled"]]
            if bad: print(f"   ×{len(bad)} {C[i][2][:26]} → {bad[0]['note']} | {brief(bad[0]['plan'])}")
    path=os.path.join(os.path.dirname(os.path.abspath(__file__)),"results",name+".json")
    json.dump(dict(model=name,seconds=round(time.time()-start),rows=rows),open(path,"w"),ensure_ascii=False)
if __name__=="__main__":
    J=[judge(i,x[4]) for i,x in enumerate(C)]
    assert all(x["ok"] for x in J),"an example plan fails"
    assert all((lambda w,l,e:e is None and x[3](w,l))(*simulate(complete(x[4]))) for x in C),"filling in steps breaks an example plan"
    assert sum(judge(i,[])["ok"] for i in range(len(C)))==1,"doing nothing must only pass 'do not move'"
    print("テスト自体の確認: OK",len(C),"問")
    if len(sys.argv)>2: evaluate(sys.argv[1],int(sys.argv[2]),int(sys.argv[3]) if len(sys.argv)>3 else 3)
