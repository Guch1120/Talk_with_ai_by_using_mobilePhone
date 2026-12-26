# page.sh: the home as home.blend, and what the page needs of it (home.glb smaller, the light as JPEG). GPU=1 is much faster.
D=$(cd "$(dirname "$0")" && pwd); O=$D/out/home
SIDE=${SIDE:-2048} SAMPLES=${SAMPLES:-110} "${BLENDER:-$HOME/Downloads/blender-5.2.2-linux-x64/blender}" -b -t "${THREADS:-16}" -P "$D/home.py" -- build > "$O/build.log" 2>&1
grep -E 'OUTSIDE|LIGHT|BUILT|Error|Traceback' "$O/build.log"; python3 "$D/shrink.py" "$O/home.glb" "$O/page.glb" 1024
python3 -c "
from PIL import Image
for i in range(5): Image.open('$O/light-%d.png' % i).convert('RGB').save('$O/light-%d.jpg' % i, quality=88)"
