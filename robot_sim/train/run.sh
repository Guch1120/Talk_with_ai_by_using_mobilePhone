#!/bin/bash
# Trains an adapter in the image vlm-finetune:dev.   bash train/run.sh NAME "EXAMPLES.json ..." [arguments of train.py]
# Files are given relative to robot_sim/results/training, where the adapter NAME is written too.
N=$1 E=$2; shift 2
HERE=$(cd "$(dirname "$0")/.." && pwd); MODELS=${MODELS:-/home/guch1/ssd_yamaguchi/models}
FILES=(); for e in $E; do FILES+=("/data/$e"); done
docker run --rm --gpus all --memory 22g --name "twa-$N" --user "$(id -u):$(id -g)" -e USER=u -e HOME=/tmp -e HF_HUB_OFFLINE=1 -e PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True \
  -v "$MODELS":/models:ro -v "$HERE/train":/code:ro -v "$HERE/results/training":/data --entrypoint python3 vlm-finetune:dev /code/train.py --out "/data/$N" --examples "${FILES[@]}" "$@"
