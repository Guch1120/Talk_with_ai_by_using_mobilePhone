#!/bin/bash
# Turns the adapter results/training/NAME into GGUF and scores it next to the untrained model.   bash train/evaluate.sh NAME
N=$1; HERE=$(cd "$(dirname "$0")/.." && pwd); MODELS=${MODELS:-/home/guch1/ssd_yamaguchi/models}; LLAMA=${LLAMA:-/home/guch1/ssd_yamaguchi/tools/llama.cpp}
cd "$HERE" || exit 1
docker run --rm --user "$(id -u):$(id -g)" -e USER=u -e HOME=/tmp -v "$MODELS":/models:ro -v "$LLAMA":/l:ro -v "$HERE/results/training":/data --entrypoint python3 vlm-finetune:dev \
  /l/convert_lora_to_gguf.py --base /models/hf/gemma-4-E4B-it-qat --outfile "/data/$N.gguf" --outtype f16 "/data/$N" > /dev/null || exit 1
serve() { docker run -d --rm --gpus all --memory 7g --name "$1" -p "127.0.0.1:$2:8080" -v "$MODELS":/models:ro -v "$HERE/results/training":/t:ro ghcr.io/ggml-org/llama.cpp:server-cuda -ngl 99 -c 16384 -np 4 --cache-ram 0 --ctx-checkpoints 0 --jinja --host 0.0.0.0 -m /models/gemma-4-E4B-it-qat-UD-Q4_K_XL.gguf "${@:3}" > /dev/null
  for _ in $(seq 120); do curl -s "localhost:$2/health" | grep -q ok && return; sleep .5; done; echo "$1 did not start"; exit 1; }
serve twa-base 18173; serve twa-tuned 18174 --lora "/t/$N.gguf"
trap 'docker stop twa-base twa-tuned > /dev/null' EXIT
mkdir -p "results/training/evaluations/$N"; O=results/training/evaluations/$N
# Two at a time. The untrained model runs all sets as well, so that lost abilities show case by case.
python3 planner.py "base-for-$N" 18173 3 > "$O/home_base.txt" 2>&1 & python3 planner.py "$N" 18174 3 > "$O/home.txt" 2>&1 & wait %1 %2
python3 athome.py "base-for-$N" 18173 3 gpsr > "$O/gpsr_base.txt" 2>&1 & python3 athome.py "$N" 18174 3 gpsr > "$O/gpsr.txt" 2>&1 & wait %3 %4
for x in home_base home gpsr_base gpsr; do echo "-- $x"; sed -n '/^==/p;/完全達成/p' "$O/$x.txt" | cut -c1-200; done
