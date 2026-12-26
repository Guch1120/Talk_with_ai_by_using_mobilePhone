# draw.sh FOLDER [THREADS]: draws jobs-0..3.json at the same time
B=${BLENDER:-$HOME/Downloads/blender-5.2.2-linux-x64/blender}; D=$(cd "$(dirname "$0")" && pwd)
for i in 0 1 2 3; do "$B" -b -t "${2:-5}" -P "$D/render.py" -- "$1/jobs-$i.json" > "$1/$i.log" 2>&1 & done; wait; ls "$1"/*.jpg | wc -l
