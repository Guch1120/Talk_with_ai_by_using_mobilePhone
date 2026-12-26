// The home as a 3D model (home.glb from scene/home.py), moved by the replay of index.html through the event "homestep".
import * as THREE from 'three';
import {GLTFLoader} from 'three/addons/loaders/GLTFLoader.js';
import {OrbitControls} from 'three/addons/controls/OrbitControls.js';
import {RoomEnvironment} from 'three/addons/environments/RoomEnvironment.js';

const $ = i => document.getElementById(i);
const PEOPLE = {ユーザー: '#d92f4b', お母さん: '#0a7a6c', ケン: '#3f6fd1'};
let state = window.homeStep, view = 'all', home = null;

for (const [a, b] of [['play3', 'play'], ['prev3', 'prev'], ['next3', 'next']]) $(a).onclick = () => $(b).click();
addEventListener('homestep', e => { state = e.detail; caption(); home?.place(); });
const caption = () => { $('play3').textContent = $('play').textContent; $('at3').textContent = $('count').textContent; };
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
    const model = await new GLTFLoader().parseAsync(await new Blob(parts).arrayBuffer(), '');
    home = build(model.scene, map);
    $('ask3').hidden = true; $('ask3').style.display = 'none';
  } catch (e) {
    console.error(e);
    $('note3').textContent = '3Dの家を開けませんでした。もう一度お試しください。';
    $('go3').hidden = false; opening = false;
  }
}

function build(model, map) {
  const box = $('box3'), renderer = new THREE.WebGLRenderer({antialias: true});
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
  renderer.toneMapping = THREE.NeutralToneMapping; renderer.toneMappingExposure = 1.05; renderer.localClippingEnabled = true;
  renderer.shadowMap.enabled = true; renderer.shadowMap.type = THREE.PCFSoftShadowMap; renderer.shadowMap.autoUpdate = false;
  box.append(renderer.domElement);
  const scene = new THREE.Scene(), camera = new THREE.PerspectiveCamera(45, 1, .05, 80), controls = new OrbitControls(camera, renderer.domElement);
  scene.background = new THREE.Color(getComputedStyle(box).backgroundColor);
  scene.environment = new THREE.PMREMGenerator(renderer).fromScene(new RoomEnvironment(), .04).texture; scene.environmentIntensity = .4;
  const sun = new THREE.DirectionalLight('#fff1dc', 2.2);
  sun.position.set(3, 11, 4); sun.castShadow = true; sun.shadow.mapSize.set(2048, 2048); sun.shadow.bias = -.0005; sun.shadow.normalBias = .03;
  Object.assign(sun.shadow.camera, {left: -7, right: 7, top: 7, bottom: -7, near: 1, far: 20});
  scene.add(sun, new THREE.HemisphereLight('#ffffff', '#b9a58c', .9), model);

  // The file is written by Blender: its x, y, z are x, -z, y here.
  const put = (o, [x, y, z], turn = 0) => { o.position.set(x, z, -y); o.rotation.set(0, turn, 0); };
  const inRoom = (room, x, y, z = 0) => {
    const [a, b, t] = map.rooms[room];
    return [a + x * Math.cos(t) - y * Math.sin(t), b + x * Math.sin(t) + y * Math.cos(t), z];
  };
  const nodes = {}, ceilings = [], walls = new Set(), low = [new THREE.Plane(new THREE.Vector3(0, -1, 0), .75)];
  model.traverse(o => {
    const n = o.userData.name || o.name;
    if (/^(物|冷蔵庫)[ _]/.test(n)) nodes[n.replace('_', ' ')] = o;
    if (n.startsWith('天井')) ceilings.push(o);
    if (o.isMesh && o.material.name.startsWith('wall') && !/clock/.test(o.material.name)) { walls.add(o.material); o.material.side = THREE.DoubleSide; }
    if (o.isMesh) { o.receiveShadow = true; o.castShadow = !n.startsWith('天井'); }
  });
  const label = (text, colour) => {
    const c = document.createElement('canvas'), g = c.getContext('2d'); c.width = 256; c.height = 72;
    g.fillStyle = colour; g.beginPath(); g.roundRect(4, 4, 248, 64, 22); g.fill();
    g.fillStyle = '#fff'; g.font = '700 38px "Zen Maru Gothic",sans-serif'; g.textAlign = 'center'; g.textBaseline = 'middle'; g.fillText(text, 128, 38);
    const t = new THREE.CanvasTexture(c), s = new THREE.Sprite(new THREE.SpriteMaterial({map: t, depthTest: false, toneMapped: false})); t.colorSpace = THREE.SRGBColorSpace;
    s.scale.set(.95, .27, 1); s.renderOrder = 9; return s;
  };
  const figure = (name, colour, tall, robot) => {
    const g = new THREE.Group(), m = new THREE.MeshStandardMaterial({color: colour, roughness: .5}), skin = new THREE.MeshStandardMaterial({color: robot ? '#f4f1ea' : '#f0c8a4', roughness: .6});
    const body = new THREE.Mesh(new THREE.CapsuleGeometry(.2, tall - .75, 8, 24), m), head = new THREE.Mesh(robot ? new THREE.BoxGeometry(.34, .24, .28) : new THREE.SphereGeometry(.15, 24, 16), skin), t = label(name, colour);
    body.position.y = (tall - .35) / 2; head.position.y = tall - .13; t.position.y = tall + .25; g.add(body, head, t);
    if (robot) for (const x of [-.08, .08]) { const e = new THREE.Mesh(new THREE.SphereGeometry(.03, 12, 8), new THREE.MeshBasicMaterial({color: '#1c1a22'})); e.position.set(x, tall - .12, -.14); g.add(e); }
    body.castShadow = head.castShadow = true; scene.add(g); return g;
  };
  const robot = figure('ロボット', '#e06a1f', 1.15, true), people = Object.fromEntries(Object.entries(PEOPLE).map(([n, c]) => [n, figure(n, c, 1.6)]));

  let queued = false;
  const draw = () => { if (!queued) { queued = true; requestAnimationFrame(() => { queued = false; renderer.render(scene, camera); }); } };
  function look() {
    const eye = view === 'eye' && state;
    ceilings.forEach(o => o.visible = !!eye);
    walls.forEach(m => m.clippingPlanes = eye ? [] : low); // seen from above, high walls would hide the rooms
    robot.visible = !eye;
    Object.values(people).forEach(p => p.visible = !eye);
    controls.enabled = !eye;
    if (eye) {
      const [x, y, z] = map.eyes[state.r], c = inRoom(state.r, x, y - 1.55, z + .62), t = inRoom(state.r, state.r === 'キッチン' && state.f ? x - .45 : x, y, z + .02);
      camera.fov = 62; camera.position.set(c[0], c[2], -c[1]); camera.lookAt(t[0], t[2], -t[1]);
    } else {
      const far = Math.max(1, 1.25 / camera.aspect);
      camera.fov = 45; camera.position.set(0, 11.6 * far, 6 * far); controls.target.set(0, 0, .35); controls.update();
    }
    camera.updateProjectionMatrix(); draw();
  }
  function place() {
    if (!state) return;
    put(robot, inRoom(state.r, .35, 1.5), map.rooms[state.r][2]);
    const crowd = {}, given = {};
    for (const [n, g] of Object.entries(people)) { const r = state.p[n], k = crowd[r] = (crowd[r] || 0) + 1; g.userData.at = inRoom(r, -1.75 + .55 * (k - 1), 1.1); put(g, g.userData.at, map.rooms[r][2]); }
    for (const [n, at] of Object.entries(state.o)) {
      const o = nodes['物 ' + n];
      if (!o) continue;
      o.visible = true;
      if (map.spots[at]?.[n]) { const [x, y, z, t] = map.spots[at][n]; put(o, [x, y, z], t); }
      else if (people[at]) { const k = given[at] = (given[at] || 0) + 1, [x, y] = people[at].userData.at; put(o, [x + .33, y, .55 + .28 * k]); }
      else if (at === '手') { const [x, y] = inRoom(state.r, .35, 1.85); put(o, [x, y, .78], map.rooms[state.r][2]); }
      else o.visible = false;
    }
    if (nodes['冷蔵庫 開']) { nodes['冷蔵庫 開'].visible = !!state.f; nodes['冷蔵庫 閉'].visible = !state.f; }
    renderer.shadowMap.needsUpdate = true;
    view === 'eye' ? look() : draw();
  }
  new ResizeObserver(() => { const w = box.clientWidth, h = box.clientHeight; if (!w) return; renderer.setSize(w, h, false); camera.aspect = w / h; look(); }).observe(box);
  controls.addEventListener('change', draw); controls.maxPolarAngle = 1.45; controls.minDistance = 1.5; controls.maxDistance = 25;
  camera.aspect = box.clientWidth / box.clientHeight; look(); place();
  return {place, look};
}
