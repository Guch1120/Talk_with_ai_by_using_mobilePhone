"""Japanese for the RoboCup@Home page: requests by hand, what the models say through a local llama-server (cached in ja.json).

    python3 ja.py PORT      translate what results/athome/*.json says and is not in ja.json yet
"""
import glob, json, os, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__))
FILE = os.path.join(HERE, "ja.json")

HRI = "パーティーの受付係をする。玄関に来る2人の客に、それぞれ名前と好きな飲み物を聞き、リビングの空いた席（ソファ、左右のひじ掛け椅子）へ案内する。2人とも座ったら、互いに相手の名前と好きな飲み物を紹介する。2人目が持ってきた荷物を受け取り、ホストについて行って、立ち止まった場所の床に置く。"
CLEAN = "台所を片付けて朝食を用意する。食卓の汚れた食器は食洗機へ、お菓子はゴミなので床の物も含めてゴミ箱へ。食卓とカウンターのほかの物は、似た物がある棚へしまう。そのあと、食卓にボウル、スプーン、コーンフレーク、牛乳を並べる。"
WAITER = "レストランの給仕をする。呼んでいる客の席へ行って注文を聞き、厨房カウンターから品物を取ってきて、客のテーブルに置く。"
WASH = "洗濯をする。洗濯機と洗濯かごの服を全部、洗濯台へ運び、台の上の服を1枚ずつたたむ。"
CARE = "家の見回りをする。全部の部屋を回り、見つけた問題を片付ける。床に落ちた物はゴミ箱へ、違う場所にある物はいつもの場所へ、食洗機は閉める。手を上げている人には用件を聞いて、頼みをかなえる。"
REQUESTS = [
    "洗濯室へ行って飲み物を探し、それをゴミ箱に捨てて。",
    "食洗機から食器を1つ取って、寝室で横になっている人に届けて。",
    "キッチンで飲み物を見つけて、寝室で座っている人に届けて。",
    "棚からボウルを持ってきて。",
    "調理台に掃除用品がいくつあるか教えて。",
    "食卓の上でいちばん軽い物は何か教えて。",
    "洗濯室で左を指している人を見つけて、リビングまでついて行って。",
    "リビングでJulesに会って、寝室へ案内して。",
    "寝室のAngelにあいさつして、今日が何日か伝えて。",
    "洗濯室に立っている人が何人いるか教えて。",
    "戸棚のところにいる人の名前を教えて。",
    "洗濯室で右を指している人に、自己紹介をして。",
    "コート掛けのところからキッチンまで、Parisについて行って。",
    "オレンジの上着を着た人を、調理台から棚まで案内して。",
    "テレビ台のところにいる人の名前を、ベッドのところにいる人に伝えて。",
    "ベッドへ行って歯みがき粉を見つけ、洗濯室のAdelに渡して。",
    "テレビ台から飲み物を取ってきて、ゴミ箱に捨てて。",
    "洗濯室でナイフを探して、私に持ってきて。",
    "ベッドから桃を持ってきて。",
    "戸棚に飲み物がいくつあるか教えて。",
    "調理台の上でいちばん重い物は何か教えて。",
    "リビングで座っている人を見つけて、キッチンへ案内して。",
    "洗濯室でSimoneに会って、今の時刻を伝えて。",
    "洗濯室のSimoneにあいさつして、チームの国を伝えて。",
    "洗濯室に立っている人が何人いるか教えて。",
    "戸棚のところにいる人の姿勢を教えて。",
    "洗濯室で左を指している人に、明日が何曜日か伝えて。",
    "ソファのところから寝室まで、Angelについて行って。",
    "洗濯機のところからベッドまで、Adelを案内して。",
    "カウンターのところにいる人の姿勢を、コート掛けのところにいる人に伝えて。",
    HRI, HRI, CLEAN, CLEAN, WAITER, WAITER, WASH, WASH, CARE, CARE]
WORDS = {
    "laundry": "洗濯室", "bedroom": "寝室", "living room": "リビング", "kitchen": "キッチン", "entrance": "玄関", "kitchen bar": "厨房カウンター",
    "laundry table": "洗濯台", "washing machine": "洗濯機", "laundry basket": "洗濯かご", "shelf": "棚", "laundry trash bin": "洗濯室のゴミ箱",
    "bed": "ベッド", "bedside table": "枕元の台", "coat rack": "コート掛け", "tv stand": "テレビ台", "sofa": "ソファ", "coffee table": "ローテーブル",
    "left armchair": "左の椅子", "right armchair": "右の椅子", "cabinet": "戸棚", "refrigerator": "冷蔵庫", "counter": "カウンター", "sink": "流し",
    "cooking table": "調理台", "dishwasher": "食洗機", "kitchen trash bin": "ゴミ箱", "dinner table": "食卓", **{f"cabinet shelf {i}": f"棚{i}" for i in range(1, 5)},
    **{f"table {i}": f"テーブル{i}" for i in range(1, 6)}, "trash bin": "ゴミ箱", "trash": "ゴミ箱",
    "sponge": "スポンジ", "toothpaste": "歯みがき粉", "dishwasher tab": "食洗機の洗剤", "bowl": "ボウル", "cup": "カップ", "fork": "フォーク", "knife": "ナイフ", "plate": "皿", "spoon": "スプーン",
    "coke": "コーラ", "milk": "牛乳", "pepsi": "ペプシ", "red bull": "レッドブル", "soju": "焼酎", "black shirt": "黒いシャツ", "blue shirt": "青いシャツ", "grey shirt": "灰色のシャツ",
    "white shirt": "白いシャツ", "hand towel": "タオル", "cornflakes": "コーンフレーク", "instant noodles": "カップ麺", "apple": "りんご", "lemon": "レモン", "peach": "桃",
    "pringles": "プリングルズ", "seaweed": "のり", "rubiks cube": "ルービックキューブ", "bag": "荷物",
    "drink": "飲み物", "dish": "食器", "fruit": "果物", "snack": "お菓子", "food": "食べ物", "toy": "おもちゃ", "fabric": "布類", "cleaning supply": "掃除用品",
    "operator": "依頼者", "host": "ホスト", "seated person": "座っている客", "barman": "店員", "guest1": "1人目の客", "guest2": "2人目の客", "guest": "客",
    **{f"customer{i}": f"客{i}" for i in range(1, 6)}, **{f"person{i}": f"人{i}" for i in range(1, 9)}}

def known(): return json.load(open(FILE, encoding="utf-8")) if os.path.exists(FILE) else {}

def words_said():
    return sorted({s["text"] for p in glob.glob(os.path.join(HERE, "results", "athome", "*.json")) for r in json.load(open(p))["rows"] if not r["seed"] for q in r["rounds"] for s in q["steps"] if s.get("text")})

def translate(port, text):
    body = dict(messages=[dict(role="system", content="家庭用ロボットの英語の発話を、自然な日本語に訳してください。人名、製品名、数字はそのまま残します。訳だけを書きます。"), dict(role="user", content=text)],
                temperature=0, max_tokens=200, chat_template_kwargs=dict(enable_thinking=False))
    r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(r, timeout=120))["choices"][0]["message"]["content"].strip()

if __name__ == "__main__":
    have = known()
    todo = [t for t in words_said() if t not in have]
    with ThreadPoolExecutor(8) as pool: have.update(zip(todo, pool.map(lambda t: translate(sys.argv[1], t), todo)))
    json.dump(have, open(FILE, "w", encoding="utf-8"), ensure_ascii=False, indent=0, sort_keys=True)
    print(len(todo), "件を訳した。合計", len(have))
