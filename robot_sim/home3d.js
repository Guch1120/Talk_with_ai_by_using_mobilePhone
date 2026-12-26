// The home as a 3D model (home.glb and light-*.jpg from scene/home.py). It acts out the replay of index.html:
// every "homestep" event says what happened, and the robot walks there, looks around, reaches out and hands things over.
import * as THREE from 'three';
import {GLTFLoader} from 'three/addons/loaders/GLTFLoader.js';
import {OrbitControls} from 'three/addons/controls/OrbitControls.js';
import {RoomEnvironment} from 'three/addons/environments/RoomEnvironment.js';

const $ = i => document.getElementById(i);
const PEOPLE = {ユーザー: '#d92f4b', お母さん: '#0a7a6c', ケン: '#3f6fd1'};
const still = matchMedia('(prefers-reduced-motion:reduce)').matches;
let state = window.homeStep, view = 'all', home = null;

for (const [a, b] of [['play3', 'play'], ['prev3', 'prev'], ['next3', 'next']]) $(a).onclick = () => $(b).click();
addEventListener('homestep', e => { const old = state; state = e.detail; caption(); home?.act(old); mind(); });
const caption = () => { $('play3').textContent = $('play').textContent; $('at3').textContent = $('count').textContent; };
// What it does now and what the model thought, at the top right. The result of a step shows once it has been acted out.
function mind() {
  const m = $('mind3'), {plan, n, label} = state || {};
  m.hidden = !home || !plan;
  if (m.hidden) return;
  const steps = plan.steps, now = steps[n], acting = home.busy(), end = n === steps.length - 1 && !acting, whys = plan.whys || [];
  const round = steps[Math.max(n, 1)]?.q ?? 0, last = end && n ? whys.length - 1 : round, [head, judge] = (whys[Math.max(last, 0)] || '').split(' / 判断: ');
  const cut = head.indexOf(': '), rest = steps.slice(n + 1).filter(x => (x.q ?? 0) === round);
  const lines = [], add = (cls, text) => lines.push([cls, text]);
  add('k', `行動 ${n} / ${steps.length - 1}`);
  add('do', n ? label(now.a) : 'これから始める');
  if (n && !acting) add(state.e ? 'bad' : 'good', state.e ? `できなかった。${state.e}` : 'できた');
  if (head) { add('k', `AIの考え${last > 0 ? `（考え直し${last}回目）` : ''}`); add('', cut > 0 ? head.slice(cut + 2) : head); }
  if (judge) add('', `判断は「${judge}」`);
  if (rest.length) { add('k', 'このあとの予定'); add('', rest.slice(0, 3).map(x => label(x.a)).join(' → ') + (rest.length > 3 ? ` → ほか${rest.length - 3}手` : '')); }
  if (end && n) add(plan.ok ? 'good' : 'bad', plan.ok ? '頼みごとを果たした' : '頼みごとは果たせなかった');
  m.replaceChildren(...lines.map(([cls, text]) => Object.assign(document.createElement('p'), {className: cls, textContent: text})));
}
addEventListener('homestill', mind);
caption();
document.querySelectorAll('[data-view]').forEach(b => b.onclick = () => {
  view = b.dataset.view;
  document.querySelectorAll('[data-view]').forEach(x => x.setAttribute('aria-pressed', x === b));
  home ? home.look() : open3();
});
$('go3').onclick = () => open3();

let opening = false;
async function open3() {
  if (opening) return;
  opening = true; $('go3').hidden = true;
  try {
    const map = await (await fetch('home.json')).json(), answer = await fetch('home.glb');
    if (!answer.ok) throw new Error(answer.status);
    const reader = answer.body.getReader(), parts = [];
    for (let got = 0; ;) {
      const {done, value} = await reader.read();
      if (done) break;
      parts.push(value); got += value.length;
      $('note3').textContent = `読み込み中 ${(got / 1e6).toFixed(1)}MB`;
    }
    $('note3').textContent = '家を組み立てています';
    const lights = await Promise.all(map.light.map((_, i) => new THREE.TextureLoader().loadAsync(`light-${i}.jpg`)));
    const model = await new GLTFLoader().parseAsync(await new Blob(parts).arrayBuffer(), '');
    // Without the figures the home still works, with simple shapes for the people.
    const folk = await new GLTFLoader().loadAsync('people.glb').then(g => g.scene, e => (console.error(e), null));
    home = build(model.scene, map, lights, folk); mind();
    $('ask3').hidden = true; $('ask3').style.display = 'none';
  } catch (e) {
    console.error(e);
    $('note3').textContent = '3Dの家を開けませんでした。もう一度お試しください。';
    $('go3').hidden = false; opening = false;
  }
}

function build(model, map, lights, folk) {
  const box = $('box3'), renderer = new THREE.WebGLRenderer({antialias: true});
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
  renderer.toneMapping = THREE.AgXToneMapping; renderer.toneMappingExposure = 1.12; renderer.localClippingEnabled = true;
  box.append(renderer.domElement);
  const scene = new THREE.Scene(), camera = new THREE.PerspectiveCamera(45, 1, .04, 80), controls = new OrbitControls(camera, renderer.domElement);
  scene.background = new THREE.Color(getComputedStyle(box).backgroundColor);
  const sky = new THREE.PMREMGenerator(renderer).fromScene(new RoomEnvironment(), .04).texture;
  scene.environment = sky; scene.environmentIntensity = .6;
  scene.add(model);

  // ---- the model: things that move, rooms with their baked light
  const low = [new THREE.Plane(new THREE.Vector3(0, -1, 0), .75)], high = new Set(), nodes = {};
  const most = renderer.capabilities.getMaxAnisotropy();
  model.traverse(o => {
    const n = o.userData.name || o.name;
    if (/^(物|冷蔵庫|形)[ _]/.test(n)) nodes[n.replace('_', ' ')] = o;
    if (n === '扉') nodes.扉 = o;
    if (o.isMesh) for (const t of ['map', 'normalMap', 'roughnessMap']) if (o.material[t]) o.material[t].anisotropy = most;
  });
  map.light.forEach(([room, top], i) => {
    const t = lights[i]; t.flipY = false; t.channel = 1; t.colorSpace = THREE.SRGBColorSpace;
    nodes['形 ' + room]?.traverse(o => {
      if (!o.isMesh) return;
      const m = o.material = o.material.clone();
      m.lightMap = t; m.lightMapIntensity = top * Math.PI; m.envMap = sky; m.envMapIntensity = .12;
      if (/^(wall(?!_clock)|ceiling)/.test(m.name)) { high.add(m); m.side = THREE.DoubleSide; }
    });
  });
  // The fridge door turns on its hinge; the wide open one of the file is the end of the swing.
  let hinge = null;
  if (nodes.扉) {
    const d = nodes.扉, c = new THREE.Box3().setFromObject(d), g = nodes['冷蔵庫 開'];
    hinge = new THREE.Group(); hinge.position.set((c.min.x + c.max.x) / 2, 0, c.min.z); g.worldToLocal(hinge.position); g.add(hinge); hinge.attach(d);
  }

  // The file is written by Blender: its x, y, z are x, -z, y here. All places below are Blender's, in metres.
  const V = (x, y, z = 0) => new THREE.Vector3(x, z, -y);
  const inRoom = (room, x, y, z = 0) => {
    const [a, b, t] = map.rooms[room];
    return V(a + x * Math.cos(t) - y * Math.sin(t), b + x * Math.sin(t) + y * Math.cos(t), z);
  };
  const roomTurn = r => map.rooms[r][2];
  const local = (room, v) => { const [a, b, t] = map.rooms[room], x = v.x - a, y = -v.z - b; return [x * Math.cos(t) + y * Math.sin(t), -x * Math.sin(t) + y * Math.cos(t)]; };

  // ---- the robot and the people
  const label = (text, colour, wide = 256) => {
    const c = document.createElement('canvas'), g = c.getContext('2d'), lines = text.match(/.{1,14}/gu) || [''];
    c.width = wide; c.height = 24 + 48 * lines.length;
    g.fillStyle = colour; g.beginPath(); g.roundRect(4, 4, wide - 8, c.height - 8, 22); g.fill();
    g.fillStyle = colour === '#ffffff' ? '#2b1d3a' : '#fff'; g.font = '700 36px "Zen Maru Gothic",sans-serif'; g.textAlign = 'center'; g.textBaseline = 'middle';
    lines.forEach((l, i) => g.fillText(l, wide / 2, 38 + 48 * i));
    const t = new THREE.CanvasTexture(c), s = new THREE.Sprite(new THREE.SpriteMaterial({map: t, depthTest: false, toneMapped: false})); t.colorSpace = THREE.SRGBColorSpace;
    s.scale.set(wide / 270, c.height / 270, 1); s.center.set(.5, 0); s.renderOrder = 9; return s;
  };
  const shade = document.createElement('canvas'); shade.width = shade.height = 64;
  { const g = shade.getContext('2d'), r = g.createRadialGradient(32, 32, 4, 32, 32, 31); r.addColorStop(0, '#000a'); r.addColorStop(1, '#0000'); g.fillStyle = r; g.fillRect(0, 0, 64, 64); }
  const shadow = size => { const m = new THREE.Mesh(new THREE.PlaneGeometry(size, size), new THREE.MeshBasicMaterial({map: new THREE.CanvasTexture(shade), transparent: true, depthWrite: false})); m.rotation.x = -Math.PI / 2; m.position.y = .02; return m; };
  const part = (geometry, colour, x, y, z, rough = .55) => { const m = new THREE.Mesh(geometry, new THREE.MeshStandardMaterial({color: colour, roughness: rough})); m.position.set(x, y, z); return m; };
  const limb = (r, l, colour, x, y) => { const g = new THREE.Group(); g.position.set(x, y, 0); g.add(part(new THREE.CapsuleGeometry(r, l, 6, 14), colour, 0, -l / 2 - r * .3, 0)); return g; };
  // A figure looks along -z. Its arms turn at the shoulder: 0 hangs down, 1.4 points forward.
  function figure(name, colour, robot) {
    const g = new THREE.Group(), head = new THREE.Group(), arms = [];
    g.add(shadow(.9));
    if (robot) {
      g.add(part(new THREE.CylinderGeometry(.25, .28, .2, 32), '#2b2a30', 0, .12, 0), part(new THREE.CylinderGeometry(.13, .2, .62, 32), '#f1eee7', 0, .52, 0, .35), part(new THREE.CapsuleGeometry(.17, .16, 8, 24), colour, 0, .9, 0, .35));
      head.position.y = 1.2; head.add(part(new THREE.BoxGeometry(.34, .22, .24), '#f1eee7', 0, .03, 0, .3), part(new THREE.BoxGeometry(.29, .15, .02), '#17161c', 0, .03, -.125, .15));
      for (const x of [-.07, .07]) { const e = new THREE.Mesh(new THREE.CircleGeometry(.022, 20), new THREE.MeshBasicMaterial({color: '#7fe9ff', toneMapped: false})); e.position.set(x, .035, -.137); e.rotation.y = Math.PI; head.add(e); }
      for (const s of [-1, 1]) { const a = limb(.045, .42, '#d9d5cc', s * .22, 1.0); arms.push(a); g.add(a); }
    } else {
      const skin = '#e9b996', hair = name === 'お母さん' ? '#4a2c1d' : '#231b1a';
      for (const s of [-1, 1]) g.add(part(new THREE.CapsuleGeometry(.075, .62, 6, 14), '#33364a', s * .095, .42, 0, .8), part(new THREE.BoxGeometry(.11, .07, .24), '#222', s * .095, .04, -.04));
      const chest = part(new THREE.CapsuleGeometry(.17, .34, 8, 24), colour, 0, 1.08, 0, .85); chest.scale.z = .72; g.add(chest);
      head.position.y = 1.5; head.add(part(new THREE.SphereGeometry(.115, 28, 20), skin, 0, .03, 0, .6), part(new THREE.CylinderGeometry(.045, .05, .1, 16), skin, 0, -.1, 0, .6));
      const top = part(new THREE.SphereGeometry(.125, 28, 20, 0, 6.3, 0, 1.75), hair, 0, .045, .014, .9); top.rotation.x = .35; head.add(top);
      if (name === 'お母さん') head.add(part(new THREE.CapsuleGeometry(.095, .1, 6, 16), hair, 0, -.03, .06, .9));
      for (const x of [-.04, .04]) head.add(part(new THREE.SphereGeometry(.012, 10, 8), '#1c1412', x, .035, -.108));
      for (const s of [-1, 1]) { const a = limb(.05, .46, colour, s * .225, 1.3); a.add(part(new THREE.SphereGeometry(.05, 14, 10), skin, 0, -.55, 0)); arms.push(a); g.add(a); }
    }
    const tag = label(name, colour); tag.position.y = robot ? 1.45 : 1.78; g.add(head, tag); scene.add(g);
    return Object.assign(g, {head, arms, tag});
  }
  // A person from people.glb. The arm is turned at the shoulder about the axis from left to right, as the simple figures do.
  function human(name, colour) {
    const rig = folk && folk.children.find(o => o.userData.person === name);
    if (!rig) return figure(name, colour);
    const g = new THREE.Group(), body = new THREE.Group(), bones = {};
    body.rotation.y = Math.PI; body.add(rig); g.add(shadow(.9), body); scene.add(g);
    rig.traverse(o => {
      if (o.isBone) for (const b of ['upperarm_r', 'lowerarm_r', 'hand_r', 'head']) if (o.name.replace(/_\d+$/, '') === b) bones[b] = o;
      if (!o.isMesh) return;
      o.frustumCulled = false; const m = o.material, fine = /eyebrow|eyelash/.test(m.name), hair = /short0|bob|hair|pony|long/.test(m.name);
      m.transparent = fine; m.depthWrite = !fine; m.alphaTest = hair ? .45 : /high-poly/.test(m.name) ? .5 : 0; m.side = hair ? THREE.DoubleSide : THREE.FrontSide; m.envMapIntensity = .9; m.roughness = Math.max(m.roughness, .6);
    });
    g.updateMatrixWorld(true);
    const rest = ['upperarm_r', 'lowerarm_r'].map(b => ({o: bones[b], q: bones[b].quaternion.clone(), up: null}));
    for (const x of rest) x.up = x.o.parent.getWorldQuaternion(new THREE.Quaternion());
    const axis = new THREE.Vector3(1, 0, 0), bend = (x, a) => { const t = new THREE.Quaternion().setFromAxisAngle(axis, a), i = x.up.clone().invert(); x.o.quaternion.copy(i.multiply(t).multiply(x.up).multiply(x.q)); };
    let now = 0;
    const right = {rotation: {get x() { return now; }, set x(a) { now = a; bend(rest[0], a * .55); bend(rest[1], a * .5); }}};
    const tall = new THREE.Box3().setFromObject(rig).max.y, tag = label(name, colour); tag.position.y = tall + .1; g.add(tag);
    return Object.assign(g, {head: bones.head, arms: [null, right], tag, palm: bones.hand_r});
  }
  const robot = figure('ロボット', '#e06a1f', true), people = Object.fromEntries(Object.entries(PEOPLE).map(([n, c]) => [n, human(n, c)]));
  // What the robot sees while it looks around.
  const beam = new THREE.Mesh(new THREE.CircleGeometry(2.4, 32, Math.PI / 2 - .5, 1), new THREE.MeshBasicMaterial({color: '#ffd23f', transparent: true, opacity: .32, depthWrite: false, toneMapped: false}));
  beam.rotation.order = 'YXZ'; beam.rotation.x = -Math.PI / 2; beam.position.y = .05; beam.visible = false; robot.add(beam);
  let bubble = null;
  const say = (text, who = robot) => {
    if (bubble) { bubble.parent.remove(bubble); bubble.material.map.dispose(); bubble.material.dispose(); bubble = null; }
    if (!text) return;
    bubble = label(text.length > 42 ? text.slice(0, 41) + '…' : text, '#ffffff', 540); if (view === 'chase') bubble.scale.multiplyScalar(.45); bubble.position.y = who.tag.position.y + (view === 'chase' ? .17 : .3); who.add(bubble);
  };

  // ---- where to stand
  const DOOR = .3, HALL = -.65;   // in the doorway, and in the middle of the corridor in front of it
  const hub = room => room === 'リビング' ? [.85, 1.05] : [.3, 1.15];
  function standFor(room, v, thing) {
    if (thing === '段ボール箱') { const [x, y] = local(room, v); return [x - .25, y - .72]; }
    const [x, y] = local(room, v);
    if (room === 'リビング') return [.95, Math.min(2.6, Math.max(1.5, y))];
    if (room === 'キッチン') return [Math.max(-.35, x), 3.0];
    if (room === '玄関') return [x, 3.05];
    return [Math.max(.3, x), 3.0];
  }
  const FRIDGE = [-1.1, 2.35], seat = (room, k) => [-1.5 + .62 * k, room === '寝室' ? 1.05 : 1.35];
  const homeOf = r => inRoom(r, ...hub(r));
  const heading = (from, to) => Math.atan2(-(to.x - from.x), -(to.z - from.z));
  const near = (a, b) => a + Math.atan2(Math.sin(b - a), Math.cos(b - a));

  // ---- time: one job at a time, each frame moves it on
  let clock = 0, job = 0, busy = false, speed = 1, queued = false;
  const chase = new THREE.Vector3(), aim = new THREE.Vector3();
  const frame = () => { queued = false; follow(); renderer.render(scene, camera); };
  const draw = () => { if (!queued) { queued = true; requestAnimationFrame(frame); } };
  const ease = t => t * t * (3 - 2 * t);
  function run(seconds, f, me) {
    return new Promise((ok, stop) => {
      if (me !== job) return stop('stopped');
      if (still || document.hidden || seconds <= 0) { f(1); draw(); return ok(); }
      const start = performance.now();
      const tick = now => {
        if (me !== job) return stop('stopped');
        const t = Math.max(0, Math.min(1, (now - start) / 1000 / seconds * speed));
        f(t); draw(); t < 1 ? requestAnimationFrame(tick) : ok();
      };
      requestAnimationFrame(tick);
    });
  }
  let pitch = -.15;               // how far the robot looks down
  const turn = (who, to, me, quick = 1) => { const a = who.rotation.y, b = near(a, to); return run(Math.abs(b - a) / 4.2 / quick, t => who.rotation.y = a + (b - a) * ease(t), me); };
  const tilt = (to, me, seconds = .3) => { const a = pitch; return run(Math.abs(to - a) < .02 ? 0 : seconds, t => pitch = a + (to - a) * ease(t), me); };
  const arm = (who, to, me, seconds = .35, side = 1) => { const a = who.arms[side].rotation.x; return run(seconds, t => who.arms[side].rotation.x = a + (to - a) * ease(t), me); };
  async function walk(points, me) {
    const way = [robot.position.clone(), ...points].filter((p, i, l) => !i || p.distanceTo(l[i - 1]) > .03);
    if (way.length < 2) return;
    tilt(-.12, me).catch(() => {});
    await turn(robot, heading(way[0], way[1]), me);
    const legs = way.slice(1).map((p, i) => p.distanceTo(way[i])), all = legs.reduce((a, b) => a + b);
    await run(all / 2.3, t => {
      let d = ease(t) * all, i = 0;
      while (i < legs.length - 1 && d > legs[i]) d -= legs[i++];
      robot.position.lerpVectors(way[i], way[i + 1], Math.min(1, d / legs[i]));
      // It starts to turn before the corner.
      const now = heading(way[i], way[i + 1]), next = i + 2 < way.length ? heading(way[i + 1], way[i + 2]) : now, k = Math.max(0, 1 - (legs[i] - d) / .45);
      const want = now + (near(now, next) - now) * k * .5, before = i ? heading(way[i - 1], way[i]) : now, b = i ? Math.max(0, 1 - d / .45) : 0;
      robot.rotation.y = want + (near(want, before) - want) * b * .5;
    }, me);
  }
  const route = (from, to, end) => from === to ? [end] : [inRoom(from, 0, DOOR + .3), inRoom(from, 0, HALL), inRoom(to, 0, HALL), inRoom(to, 0, DOOR + .3), end];
  async function lookAround(me) {
    beam.visible = true;
    for (const [to, s] of [[.95, .4], [-.95, .75], [0, .4]]) { const a = robot.head.rotation.y; await run(s, t => { robot.head.rotation.y = beam.rotation.y = a + (to - a) * ease(t); }, me); }
    beam.visible = false;
  }
  async function shake(me) { await run(.7, t => robot.head.rotation.y = Math.sin(t * Math.PI * 4) * .35 * (1 - t), me); }

  // ---- things
  const hand = new THREE.Vector3();
  const handOf = who => {
    if (who.palm) { who.updateMatrixWorld(true); const p = who.palm.getWorldPosition(new THREE.Vector3()), a = who.rotation.y; return p.add(new THREE.Vector3(-Math.sin(a) * .1, .05, -Math.cos(a) * .1)); }
    hand.set(who === robot ? .17 : .2, who === robot ? .86 : 1.12, who === robot ? -.42 : -.5); return who.localToWorld(hand.clone()); };
  const spotOf = (n, at) => map.spots[at]?.[n];
  let held = null;
  const given = {};
  function fly(n, to, spin, me) {
    const o = nodes['物 ' + n], a = o.position.clone(), r = o.rotation.y, b = near(r, spin), lift = Math.max(a.y, to.y) + .1;
    return run(.55, t => { const k = ease(t); o.position.lerpVectors(a, to, k); o.position.y += Math.sin(Math.PI * k) * (lift - (a.y + to.y) / 2) * .6; o.rotation.y = r + (b - r) * k; }, me);
  }
  function follow() {             // what is held goes with the hand, the cameras go with the robot
    robot.updateMatrixWorld();
    if (held && nodes['物 ' + held]) { const o = nodes['物 ' + held]; o.position.copy(handOf(robot)); o.rotation.y = robot.rotation.y; }
    if (view === 'eye') {
      const a = robot.rotation.y + robot.head.rotation.y, p = robot.position;
      camera.position.set(p.x - Math.sin(a) * .16, 1.3, p.z - Math.cos(a) * .16);
      camera.lookAt(camera.position.x - Math.sin(a), 1.3 + Math.tan(pitch), camera.position.z - Math.cos(a));
    } else if (view === 'chase') {
      const a = robot.rotation.y, p = robot.position, want = new THREE.Vector3(p.x + Math.sin(a) * 2.1, 2.7, p.z + Math.cos(a) * 2.1), to = new THREE.Vector3(p.x - Math.sin(a) * .8, .75, p.z - Math.cos(a) * .8);
      if (!chase.lengthSq() || !busy) { chase.copy(want); aim.copy(to); } else { const dt = Math.min(.1, (performance.now() - clock) / 1000); chase.lerp(want, 1 - Math.exp(-3.2 * dt)); aim.lerp(to, 1 - Math.exp(-7 * dt)); }
      clock = performance.now();
      camera.position.copy(chase); camera.lookAt(aim);
    }
  }

  // ---- the home as it is after a step, without any movement
  function place(s) {
    say('');
    beam.visible = false; robot.head.rotation.y = 0; pitch = -.15;
    const crowd = {};
    for (const k of Object.keys(given)) delete given[k];
    for (const [n, g] of Object.entries(people)) {
      const r = s.p[n], k = crowd[r] = (crowd[r] ?? -1) + 1;
      g.position.copy(inRoom(r, ...seat(r, k))); g.rotation.y = roomTurn(r) - .9; g.arms[1].rotation.x = 0;
    }
    held = Object.keys(s.o).find(n => s.o[n] === '手') || null;
    robot.arms[1].rotation.x = held ? 1.15 : 0;
    const p = standOf(s); robot.position.copy(p.at); robot.rotation.y = p.face;
    robot.updateMatrixWorld();
    for (const [n, at] of Object.entries(s.o)) {
      const o = nodes['物 ' + n];
      if (!o) continue;
      o.visible = at !== '不明';
      const q = spotOf(n, at);
      if (q) { o.position.copy(V(q[0], q[1], q[2])); o.rotation.set(0, q[3], 0); }
      else if (people[at]) { const k = given[at] = (given[at] ?? -1) + 1; people[at].arms[1].rotation.x = 1.15; people[at].updateMatrixWorld(); o.position.copy(handOf(people[at])); o.position.y += .13 * k; o.rotation.set(0, people[at].rotation.y, 0); }
    }
    fridge(s.f, s.f ? 1 : 0);
    draw();
  }
  function fridge(open, t) {
    if (!nodes['冷蔵庫 開']) return;
    nodes['冷蔵庫 開'].visible = open; nodes['冷蔵庫 閉'].visible = !open;
    if (hinge) hinge.rotation.y = (1 - t) * Math.PI / 2;
  }
  /** Where the robot is once the step is done, and where it looks. */
  function standOf(s, before) {
    const a = s.a, room = s.r, at = (x, y, to) => { const p = inRoom(room, x, y); return {at: p, face: to ? heading(p, to) : roomTurn(room)}; };
    if (!a) return at(...hub(room));
    const who = people[a.t];
    if (['give', 'say', 'ask'].includes(a.k) && who && s.p[a.t] === room) { const [x, y] = local(room, who.position); return at(x + 1.05, y + .15, who.position); }
    if (a.k === 'open' || a.k === 'close') return at(...FRIDGE, inRoom(room, -1.5, 3.6));
    const thing = a.k === 'pick' ? a.t : a.k === 'put' ? (before?.held || Object.keys(s.o).find(n => s.o[n] === room && spotOf(n, room))) : null, from = a.k === 'pick' ? (before?.o[thing] ?? (s.o[thing] === '手' ? null : s.o[thing])) : room;
    if (thing && from === '冷蔵庫') return at(...FRIDGE, inRoom(room, -1.5, 3.72));
    const q = thing && from === room && spotOf(thing, from);
    if (q) { const v = V(q[0], q[1], q[2]); return at(...standFor(room, v, thing), v); }
    return at(...hub(room));
  }

  // ---- one step of the plan as a movement
  async function perform(s, old, me) {
    const a = s.a, from = old.r, was = {held, o: old.o}, end = standOf(s, was);
    say('');
    if (a.k === 'move') {
      await walk(route(from, s.r, homeOf(s.r)), me);
      if (s.e) { say(s.e); await shake(me); return; }
      await turn(robot, roomTurn(s.r), me); await lookAround(me);
      return;
    }
    await walk(route(from, s.r, end.at), me);
    await turn(robot, end.face, me);
    if (a.k === 'say' || a.k === 'ask') {
      const who = people[a.t];
      if (s.e || !who) { say(s.e || a.x); await lookAround(me); return; }
      await turn(who, heading(who.position, robot.position), me, 1.3); say(a.x); await run(1.3, () => {}, me);
    } else if (a.k === 'open' || a.k === 'close') {
      await arm(robot, 1.4, me);
      if (s.e) { say(s.e); await shake(me); }
      else if (s.f !== old.f) { const open = s.f; fridge(true, open ? 0 : 1); await run(.8, t => fridge(true, open ? ease(t) : 1 - ease(t)), me); fridge(open, open ? 1 : 0); }
      await arm(robot, held ? 1.15 : 0, me, .25);
    } else if (a.k === 'pick') {
      if (s.e && old.o[a.t] !== s.r && !(old.o[a.t] === '冷蔵庫' && s.f)) { say(s.e); await lookAround(me); return; }   // nothing to reach for
      await tilt(a.t === '段ボール箱' ? -.75 : -.45, me);
      if (s.e) { await arm(robot, 1.3, me); say(s.e); await shake(me); await arm(robot, held ? 1.15 : 0, me, .25); }
      else { await arm(robot, 1.3, me); await fly(a.t, handOf(robot), robot.rotation.y, me); held = a.t; await arm(robot, 1.15, me, .2); }
    } else if (a.k === 'put') {
      const n = was.held, q = n && spotOf(n, s.r);
      if (s.e || !q) { say(s.e); await shake(me); return; }
      await tilt(-.45, me); held = null; await fly(n, V(q[0], q[1], q[2]), q[3], me); await arm(robot, 0, me, .25);
    } else if (a.k === 'give') {
      const n = was.held, who = people[a.t];
      if (s.e || !n) { say(s.e); await lookAround(me); return; }   // not here: it looks for the person
      await Promise.all([turn(who, heading(who.position, robot.position), me, 1.3), arm(who, 1.15, me)]);
      who.updateMatrixWorld(); const k = given[a.t] = (given[a.t] ?? -1) + 1, to = handOf(who); to.y += .13 * k;
      await arm(robot, 1.45, me, .25); held = null; await fly(n, to, who.rotation.y, me); await arm(robot, 0, me, .3);
    }
  }
  async function act(old) {
    const me = ++job;
    if (!state) return;
    const next = old && state.plan === old.plan && state.n === old.n + 1 && state.a;
    if (!next) { busy = false; place(state); return; }
    if (busy) place(old);         // the last step was cut short
    busy = true;
    try { await perform(state, old, me); } catch (e) { if (e !== 'stopped') console.error(e); return; }
    if (me === job) { busy = false; draw(); dispatchEvent(new Event('homestill')); }
  }

  function look() {
    const above = view !== 'eye';
    high.forEach(m => m.clippingPlanes = above ? low : []); // seen from above, high walls would hide the rooms
    robot.visible = above; Object.values(people).forEach(p => p.tag.visible = above);
    [robot, ...Object.values(people)].forEach(p => p.tag.scale.set(...(view === 'chase' ? [.5, .14, 1] : [.95, .27, 1])));
    controls.enabled = view === 'all'; camera.fov = view === 'eye' ? 68 : 45; chase.set(0, 0, 0);
    if (view === 'all') { const far = Math.max(1, 1.25 / camera.aspect); camera.position.set(0, 11.6 * far, 6 * far); controls.target.set(0, 0, .35); controls.update(); }
    // On a phone the panel with the thoughts covers the upper part: the picture moves down.
    const w = box.clientWidth, h = box.clientHeight;
    if (w < 600 && view !== 'eye') camera.setViewOffset(w, h, 0, -h * (view === 'chase' ? .2 : .12), w, h); else camera.clearViewOffset();
    camera.updateProjectionMatrix(); draw();
  }
  new ResizeObserver(() => { const w = box.clientWidth, h = box.clientHeight; if (!w) return; renderer.setSize(w, h, false); camera.aspect = w / h; look(); }).observe(box);
  controls.addEventListener('change', draw); controls.maxPolarAngle = 1.45; controls.minDistance = 1.5; controls.maxDistance = 25;
  camera.aspect = box.clientWidth / box.clientHeight; look(); place(state);
  return {act, look, busy: () => busy};
}
// index.html asks before it goes on to the next step.
window.homeBusy = () => !!home?.busy() && !$('envHome').hidden;
