# おうちロボット計画シミュレーター

LLMを家庭用ロボットの頭脳にできるかを、4部屋の小さな家で確かめます。言葉の上手さではなく、実行した結果、頼みごとが果たされたかで合否を決めます。

`viewer.html` をブラウザで開くと、モデルごとの計画・考え・失敗と立て直しを再生できます。

環境は2つあり、`viewer.html` でもアプリの「ロボット」タブでも切り替えられます。

- **いつもの家**: 日本語の頼みごと。`planner.py` など
- **RoboCup@Home**: 2026年の競技6種目から作った英語の依頼40問。`athome.py`

## 何を測るか

| ファイル | 内容 |
|---|---|
| `planner.py` + `planner_prompt.txt` | **iPhoneアプリで使う方式**（`App/RobotPlanner.swift` と同じ文面・同じ動き）。86問 |
| `phone.py` | 同じ86問を、iPhoneの中で考えさせ、実行させて採点する |
| `athome.py` | RoboCup@Homeの40問。`App/RobotAtHome.swift` と同じ方式で、問題は `App/RobotAtHomeTasks.json` に書き出してアプリと共有する |
| `robot_sim.py` | 家の決まりと基本の23問。JSONの計画を1回だけ作る |
| `recovery.py` | 途中で失敗したら理由を伝えて作り直させる。想定外の出来事が起きる9問を追加 |
| `unknown.py` | 物や人の場所を教えず、部屋に入って見えた物だけで進める45問 |

どれも引数なしで実行すると、問題そのものに誤りがないかを確かめます（正解例が合格し、何もしない計画が不合格になること）。

## 使い方

```bash
# PCのllama-server（例: ポート8080）で測る
python3 planner.py モデル名 8080 3
# iPhone（USB。アプリを開き、LLMをロードしておく）
iproxy 18800:8765 &
python3 phone.py iPhone http://127.0.0.1:18800 1 known,surprise
# RoboCup@Home（PC / iPhone。最後は競技名: gpsr,hri,pick,restaurant,laundry,finals）
python3 athome.py モデル名 8080 3
python3 athome.py iPhone http://127.0.0.1:18800 1 gpsr
# 画面を作り直す
python3 build_viewer.py
```

結果は `results/` に入ります（gitには入れません）。

## RoboCup@Homeの問題について

[ルールブック 2026.2](https://github.com/RoboCupAtHome/RuleBook) の競技から、行動計画と会話の部分だけを取り出しています。間取り・物・人の名前は [Incheon2026](https://github.com/RoboCupAtHome/Incheon2026)、GPSRの命令文は [CommandGenerator](https://github.com/RoboCupAtHome/CommandGenerator) の文の型に合わせました。つかむ・見分ける・移動する動作は必ず成功し、点数は小目標の達成率です。競技の公式の点数ではありません。

- 初めての部屋に着いたら、人に関わる行動は見えたものに合わせて考え直す
- 手が1つという制約は文法に入れてあり、2つ続けて取る計画は書けない
- 「全部終わった」と判断したら、必ず依頼者に結果を報告する

問題や文面を変えたら `python3 athome.py` で問題を書き出し直し、`RobotAtHome.swift` も同じに直します。

## 新方式の考え方（小さなモデル向け）

- 計画は `pick 新聞` のような短い行で書かせる。JSONの約4分の1の出力で済み、iPhoneでも待ち時間が短い
- 移動や冷蔵庫を開ける動作は、ロボットが自分で補う
- 「聞いた話」と「見た」を分けて状況を毎回書き直す。間違った最初の情報を信じ続けることがなくなる
- 失敗したら、原因を書き、次の手（もう一度／別の場所／別のやり方／あきらめて伝える）を選んでから計画する。効果の無い選択肢はプログラムが外す
- 同じことの繰り返しや、物を持ったままの終了は、プログラムが見つける

## 問題の増やし方

`planner.py` の `HELD` に、頼みごと・本当の家の様子・合格の条件を1行足します。文面を直すときに見ていない問題で確かめると、作り込みすぎに気づけます。
