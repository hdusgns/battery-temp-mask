import { sh, toast, hasKsu } from './kernelsu.js?v=2';

const CMD = '/data/adb/modules/battery_temp_mask/bin/battempd.sh';
const CONF = '/data/adb/battemp_spoof/config';
const MIN = 15;
const MAX = 45;
const SPAN = MAX - MIN;
const GROUP_CATS = ['board', 'chg', 'usb', 'wifi', 'pmic', 'mem', 'modem', 'camera', 'video', 'rf', 'misc'];
const ALL_CATS = ['cpu', 'gpu', 'battery', 'shell', ...GROUP_CATS];
const CAT_LABEL = { cpu: 'CPU', gpu: 'GPU', battery: '电池', shell: '机壳', board: '板温', chg: '充电', usb: 'USB', wifi: 'WiFi', pmic: 'PMIC', mem: '内存', modem: '基带', camera: '相机', video: '视频', rf: '射频', misc: '杂项' };
const $ = (id) => document.getElementById(id);

const layout = document.body.dataset.layout || 'bar';
const state = {
  running: false, temp: 30, cats: ALL_CATS.filter((c) => c !== 'shell'),
  real: 395, realCpu: 523, realGpu: 486, realChg: 452, realShell: 392, realBoard: 468, nodes: 63, fanDuty: null, fanRpm: null, fanOn: true, fanSel: 50, fanDaemon: false, fanMode: 'off',
  fanModeKind: 'smart', fanModePos: 60, rpmReal: false,
};
let busy = false;
let pending = '';
let editing = false;
let editingInput = false;
let refreshing = false;
let refreshStart = 0;
let lastTempWrite = 0;
let lastFanWrite = 0;
let lastCatsWrite = 0;
let activeTab = 'temp';
let lastSlow = 0;
let lastSensorRpm = null;
let lastRailTouch = 0;
let fastTimer = 0;
let fastUntil = 0;

function parseTokens(text) {
  const kv = {};
  for (const line of text.split('\n')) {
    for (const tok of line.trim().split(/\s+/)) {
      const i = tok.indexOf('=');
      if (i > 0) kv[tok.slice(0, i)] = tok.slice(i + 1);
    }
  }
  return kv;
}

// 按占空比估算转速（真机与预览共用）：与滑块/占空比同步显示，不等 6 秒才上报一次的传感器读数
function estRpm(duty) {
  const d = Number(duty) || 0;
  if (d <= 0) return 0;
  return Math.max(0, Math.round(d * 190 - 500));
}

const reduceMotion = () => window.matchMedia('(prefers-reduced-motion: reduce)').matches;
let shown = 30;
let rafId = 0;
function setValue(target) {
  const el = $('value');
  if (!el) return;
  const to = Number(target);
  if (reduceMotion() || document.hidden) {
    shown = to;
    el.textContent = to.toFixed(1);
    return;
  }
  const from = shown;
  if (Math.abs(to - from) < 0.001) {
    el.textContent = to.toFixed(1);
    return;
  }
  cancelAnimationFrame(rafId);
  const t0 = performance.now();
  const dur = 180;
  const step = (now) => {
    const p = Math.min(1, (now - t0) / dur);
    const e = 1 - Math.pow(1 - p, 3);
    shown = from + (to - from) * e;
    el.textContent = shown.toFixed(1);
    if (p < 1) rafId = requestAnimationFrame(step);
    else { shown = to; el.textContent = to.toFixed(1); }
  };
  rafId = requestAnimationFrame(step);
}

function buildTicks() {
  if (layout === 'arc') {
    const host = $('gaugeTicks');
    if (!host) return;
    const cx = 150, cy = 158;
    for (let i = 0; i <= SPAN; i++) {
      const major = i % 5 === 0;
      const a = (180 - (i / SPAN) * 180) * Math.PI / 180;
      const r1 = major ? 101 : 108;
      const r2 = 119;
      const el = document.createElementNS('http://www.w3.org/2000/svg', 'line');
      el.setAttribute('x1', (cx + r1 * Math.cos(a)).toFixed(2));
      el.setAttribute('y1', (cy - r1 * Math.sin(a)).toFixed(2));
      el.setAttribute('x2', (cx + r2 * Math.cos(a)).toFixed(2));
      el.setAttribute('y2', (cy - r2 * Math.sin(a)).toFixed(2));
      el.setAttribute('class', major ? 'tick major' : 'tick');
      host.appendChild(el);
    }
  } else {
    const host = $('ticks');
    if (!host) return;
    for (let i = 0; i <= SPAN; i++) {
      const t = document.createElement('span');
      t.className = i % 5 === 0 ? 'tick major' : 'tick';
      t.style.left = (i / SPAN * 100) + '%';
      host.appendChild(t);
    }
  }
}

function setText(el, text) {
  if (el && el.textContent !== text) el.textContent = text;
}

// 转速环：整圈 dasharray 固定，用 dashoffset 表示占空比；由 CSS transition 沿缓动曲线平滑过渡
function updateFanRing(duty) {
  const arc = $('fanArc');
  if (!arc) return;
  const d = duty == null ? 0 : Math.max(0, Math.min(100, Number(duty) || 0));
  const C = 2 * Math.PI * 72;
  arc.style.strokeDasharray = C.toFixed(1) + ' ' + C.toFixed(1);
  arc.style.strokeDashoffset = (C * (1 - d / 100)).toFixed(1);
}

function renderFan() {
  const dutyNow = state.fanDuty == null ? null : Number(state.fanDuty);
  setText($('fanDuty'), dutyNow == null ? '--' : String(Math.round(dutyNow * 10) / 10));
  // 松手后先按占空比预估让数字即时跟随滑块；后台真实 rpm 一到就换成传感器实测值
  const realMode = state.rpmReal === true;
  const shownRpm = realMode
    ? (state.fanRpm == null ? null : Math.round(Number(state.fanRpm) || 0))
    : (dutyNow == null ? null : estRpm(dutyNow));
  setText($('fanRpm'), shownRpm == null ? '--' : String(shownRpm));
  updateFanRing(dutyNow);
  const fsw = $('fanSwitch');
  if (fsw) { fsw.setAttribute('aria-checked', state.fanDaemon ? 'true' : 'false'); fsw.disabled = busy; }
  setText($('fanPill'), pending === 'fan-on' ? '正在开启…' : (pending === 'fan-off' ? '正在关闭…' : (state.fanDaemon ? '运行中' : '已停止')));
  const kind = state.fanModeKind || 'smart';
  const railEl = $('fanRail');
  let railPos = 60;
  if (railEl) {
    railPos = Math.max(0, Math.min(100, Number(state.fanModePos)));
    railEl.style.setProperty('--pos', (railPos / 100).toFixed(4));
    const av = String(Math.round(railPos));
    if (railEl.getAttribute('aria-valuenow') !== av) railEl.setAttribute('aria-valuenow', av);
    railEl.classList.toggle('disabled', !state.fanDaemon);
    railEl.setAttribute('aria-disabled', state.fanDaemon ? 'false' : 'true');
    const d1 = railEl.querySelector('.rail-dot.d1');
    const d2 = railEl.querySelector('.rail-dot.d2');
    if (d1) d1.classList.toggle('done', railPos >= 40);
    if (d2) d2.classList.toggle('done', railPos >= 60);
  }
  setText($('fanModeVal'), !state.fanDaemon ? '已停止' : (railPos <= 0 ? '已关闭' : (kind === 'silent' ? '静音档' : (kind === 'boost' ? '极速档' : '智能档'))));
  document.querySelectorAll('.mode-tick').forEach((t) => {
    t.classList.toggle('on', state.fanDaemon && t.dataset.kind === kind);
  });
}

function render() {
  const root = document.querySelector('.app') || document.body;
  root.dataset.on = state.running ? '1' : '0';
  root.dataset.busy = busy ? '1' : '0';
  setValue(Number(state.temp));
  const slider = $('slider');
  if (slider && !editing && Number(slider.value) !== Number(state.temp)) slider.value = state.temp;
  const input = $('tempInput');
  if (input && !editingInput && String(input.value) !== String(state.temp)) input.value = state.temp;
  const ratio = (Number(state.temp) - MIN) / SPAN;
  const nd = $('needle');
  if (nd) nd.style.left = (ratio * 100) + '%';
  const fill = $('arcFill');
  if (fill) {
    const L = Math.PI * 120;
    fill.style.strokeDasharray = (ratio * L).toFixed(2) + ' ' + L.toFixed(2);
  }
  const st = $('statusText');
  if (st) st.textContent = pending === 'starting' ? '正在启用…' : (pending === 'stopping' ? '正在关闭…' : (state.running ? '运行中' : '已停止'));
  const tg = $('toggle');
  if (tg) {
    tg.disabled = busy;
    tg.setAttribute('aria-checked', state.running ? 'true' : 'false');
  }
  [['realCpu', 'realCpu'], ['realGpu', 'realGpu'], ['realChg', 'realChg'], ['realBatt', 'real'], ['realShell', 'realShell'], ['realBoard', 'realBoard']].forEach(([id, key]) => {
    const el = $(id);
    if (el) el.textContent = state[key] != null ? (Number(state[key]) / 10).toFixed(1) + '°' : '--';
  });
  const n = $('nodes');
  if (n) n.textContent = state.nodes || '--';
  const chips = $('cats');
  if (chips) {
    chips.querySelectorAll('.chip').forEach((btn) => {
      const cat = btn.dataset.cat;
      const on = cat === 'other' ? GROUP_CATS.some((c) => state.cats.includes(c)) : state.cats.includes(cat);
      btn.classList.toggle('on', on);
      btn.setAttribute('aria-pressed', on ? 'true' : 'false');
      btn.disabled = busy;
    });
  }
  renderFan();
}

function applyState(text) {
  const kv = {};
  for (const line of (text || '').split('\n')) {
    const i = line.indexOf('=');
    if (i > 0) kv[line.slice(0, i)] = line.slice(i + 1).trim();
  }
  if (kv.running == null && kv.temp == null) return false;
  state.running = kv.running === '1';
  if (!editing && !editingInput && Date.now() - lastTempWrite > 2600) state.temp = Number(kv.temp) || 30;
  if (kv.cats && Date.now() - lastCatsWrite > 2600) state.cats = kv.cats.split(/\s+/).filter((c) => ALL_CATS.includes(c));
  state.real = kv.real != null ? Number(kv.real) : null;
  state.realCpu = kv.real_cpu != null ? Number(kv.real_cpu) : null;
  state.realGpu = kv.real_gpu != null ? Number(kv.real_gpu) : null;
  state.realChg = kv.real_chg != null ? Number(kv.real_chg) : null;
  state.realShell = kv.real_shell != null ? Number(kv.real_shell) : null;
  state.realBoard = kv.real_board != null && Number(kv.real_board) > 0 ? Number(kv.real_board) : null;
  state.nodes = Number(kv.nodes) || 0;
  return true;
}

function applyFan(text) {
  const fv = parseTokens(text || '');
  if (fv.duty == null && fv.rpm == null) return false;
  state.fanDuty = fv.duty != null ? Number(fv.duty) : null;
  const sensorRpm = fv.rpm != null ? Number(fv.rpm) : null;
  state.fanRpm = sensorRpm;
  // 真实转速（/proc/pem/thml_fan_type，约 6 秒上报一次）到达后就显示实测值：
  // 松手/拖动后 0.6 秒内不吃旧读数；读数有变化或已经过了 7 秒就切回真实值
  if (hasKsu && sensorRpm != null) {
    const changed = sensorRpm !== lastSensorRpm;
    lastSensorRpm = sensorRpm;
    if (!state.rpmReal && !railDragging) {
      const idle = Date.now() - lastRailTouch;
      if ((changed && idle > 600) || idle > 7000) state.rpmReal = true;
    }
  }
  if (!railDragging && Date.now() - lastFanWrite > 1500) {
    state.fanOn = fv.sw !== '0';
    state.fanSel = fv.sel != null ? Number(fv.sel) : 50;
    let pos = fv.pos != null ? Number(fv.pos) : NaN;
    if (!isFinite(pos)) {
      const sel = state.fanSel;
      pos = sel <= 25 ? 40 : (sel >= 75 ? 100 : 60);
    }
    state.fanModePos = Math.max(0, Math.min(100, Math.round(pos)));
    state.fanModeKind = railKind(state.fanModePos);
    state.fanDaemon = fv.daemon === '1';
  }
  state.fanMode = fv.mode || 'off';
  return true;
}

async function refresh() {
  if (!hasKsu) { render(); return; }
  if (railDragging) return;
  const now = Date.now();
  if (refreshing && now - refreshStart < 8000) return;
  refreshing = true;
  refreshStart = now;
  try {
    const c = await sh('cat /data/adb/battemp_spoof/uistate 2>/dev/null; echo @@FAN@@; cat /data/adb/battemp_spoof/fan.status 2>/dev/null; true');
    let okState = false;
    let okFan = false;
    if (c.errno === 0 && c.stdout.includes('@@FAN@@')) {
      const parts = c.stdout.split('@@FAN@@');
      okState = applyState(parts[0] || '');
      okFan = applyFan(parts[1] || '');
    }
    if (!okState) {
      const r = await sh('sh ' + CMD + ' state');
      if (r.errno === 0) applyState(r.stdout);
    }
    if (!okFan) {
      const f = await sh('sh ' + CMD + ' fanstate');
      if (f.errno === 0) applyFan(f.stdout);
    }
    render();
  } catch (e) { /* next poll */ }
  refreshing = false;
}

function posFromClientX(clientX) {
  const railEl = $('fanRail');
  if (!railEl) return 60;
  const r = railEl.getBoundingClientRect();
  const usable = r.width - 30;
  if (usable <= 0) return 60;
  const p = (clientX - r.left - 15) / usable;
  return Math.max(0, Math.min(100, p * 100));
}

// 滑块位置：<=40 静音档区域（手动 0→35%），40~60 智能档（真实温度曲线），>60 极速档区域（曲线值→100%）
function railKind(s) {
  return s <= 40 ? 'silent' : (s <= 60 ? 'smart' : 'boost');
}

// 松手吸附：两端轻微磁吸 + 静音刻度 ±4 + 静音到智能区间 + 智能右侧小吸附(61~65→60)
function snapRail(s) {
  s = Math.round(Number(s) || 0);
  if (s <= 3) return 0;
  if (s >= 97) return 100;
  if (s >= 36 && s <= 44) return 40;
  if (s > 44 && s < 60) return 60;
  if (s > 60 && s <= 65) return 60;
  return s;
}

// 仅 demo 预览用：按真实 CPU/GPU 温度走同一条智能曲线
function demoCurveDuty() {
  const t = Math.max(Number(state.realCpu) || 0, Number(state.realGpu) || 0) / 10;
  const pts = [[42, 0], [50, 20], [58, 45], [68, 75], [80, 100]];
  if (t <= pts[0][0]) return 0;
  for (let i = 1; i < pts.length; i++) {
    if (t <= pts[i][0]) {
      const [t0, d0] = pts[i - 1];
      const [t1, d1] = pts[i];
      return Math.round(d0 + (d1 - d0) * (t - t0) / (t1 - t0));
    }
  }
  return 100;
}

function applyRail(pct) {
  // 滑块位置保留 1 位小数，前端按浮点占空比计算，显示更细腻（不追求和后台进位完全一致）
  const s = Math.round(Math.max(0, Math.min(100, Number(pct) || 0)) * 10) / 10;
  const kind = railKind(s);
  state.fanModeKind = kind;
  state.fanModePos = s;
  const raw = demoCurveDuty();
  let duty;
  if (s <= 40) duty = s * 35 / 40;
  else if (s <= 60) duty = raw;
  else duty = raw + (100 - raw) * (s - 60) / 40;
  duty = Math.max(0, Math.min(100, duty));
  state.fanDuty = duty;
  state.fanRpm = estRpm(duty);
  state.rpmReal = false;
  lastRailTouch = Date.now();
  if (!hasKsu) {
    state.fanOn = s > 0;
    state.fanDaemon = true;
  }
  renderFan();
}

let railDragging = false;
let railRaf = 0;
let railLastX = 0;
let railWriteBusy = false;
let railWriteNext = null;
let lastRailWriteAt = 0;
let dragTimer = 0;

// 拖动过程中也把滑块位置写给后台（fan.slider），fanctl 每轮读到新位置就立刻改 /dev/fanpwm 占空比，
// 所以真实风扇转速在拖动过程中就开始变化，而不是松手后才变。多次写入按顺序排队，只保留最新位置。
function writeRailPos(pos) {
  if (!hasKsu) return Promise.resolve();
  return new Promise((resolve, reject) => {
    if (railWriteNext) {
      railWriteNext.pos = pos;
      railWriteNext.waiters.push({ resolve, reject });
    } else {
      railWriteNext = { pos, waiters: [{ resolve, reject }] };
    }
    pumpRailWrite();
  });
}

function pumpRailWrite() {
  if (railWriteBusy || !railWriteNext) return;
  const job = railWriteNext;
  railWriteNext = null;
  railWriteBusy = true;
  lastFanWrite = Date.now();
  let p;
  const ipos = Math.round(Number(job.pos) || 0);
  try {
    p = sh('echo ' + ipos + ' > /data/adb/battemp_spoof/fan.slider.tmp && mv -f /data/adb/battemp_spoof/fan.slider.tmp /data/adb/battemp_spoof/fan.slider');
  } catch (e) {
    p = Promise.reject(e);
  }
  p.then((r) => {
    railWriteBusy = false;
    if (r && r.errno !== 0) {
      const err = new Error((r.stderr && r.stderr.trim()) || '操作失败');
      job.waiters.forEach((w) => w.reject(err));
    } else {
      lastFanWrite = Date.now();
      job.waiters.forEach((w) => w.resolve());
    }
    pumpRailWrite();
  }, (e) => {
    railWriteBusy = false;
    job.waiters.forEach((w) => w.reject(e));
    pumpRailWrite();
  });
}

function onRailDown(e) {
  if ((busy && hasKsu) || !state.fanDaemon) return;
  railDragging = true;
  const railEl = $('fanRail');
  if (railEl) {
    railEl.classList.add('dragging');
    try { railEl.setPointerCapture(e.pointerId); } catch (_) {}
  }
  applyRail(posFromClientX(e.clientX));
  if (hasKsu) {
    lastRailWriteAt = Date.now();
    writeRailPos(state.fanModePos).catch(() => {});
  }
  if (e.preventDefault) e.preventDefault();
}
function onRailMove(e) {
  if (!railDragging) return;
  railLastX = e.clientX;
  if (railRaf) return;
  railRaf = requestAnimationFrame(() => {
    railRaf = 0;
    if (!railDragging) return;
    applyRail(posFromClientX(railLastX));
    // 拖动中每 250ms 才写一次后台，减少 ksu exec 卡顿；显示本身走本地浮点估算，滑块每帧都跟手
    if (hasKsu && Date.now() - lastRailWriteAt >= 250) {
      lastRailWriteAt = Date.now();
      writeRailPos(state.fanModePos).catch(() => {});
    }
  });
}

async function commitRail() {
  if (!hasKsu) { render(); return; }
  if (busy) return;
  const pos = Math.round(Math.max(0, Math.min(100, Number(state.fanModePos) || 0)));
  const v = pos <= 40 ? 0 : (pos <= 60 ? 50 : 100);
  state.fanSel = v;
  lastFanWrite = Date.now();
  busy = true; render();
  try {
    await writeRailPos(pos);
    lastFanWrite = Date.now();
    setTimeout(refresh, 700);
    startFastPoll();
  } catch (e) { toast(e.message || String(e)); }
  busy = false; render();
}

// 松手后 9 秒内每 1 秒刷新一次，尽快拿到传感器上报的新真实 rpm
function startFastPoll() {
  fastUntil = Date.now() + 9000;
  if (fastTimer) return;
  fastTimer = setInterval(() => {
    if (Date.now() > fastUntil) { clearInterval(fastTimer); fastTimer = 0; return; }
    if (!document.hidden) refresh();
  }, 1000);
}

function onRailUp() {
  if (!railDragging) return;
  railDragging = false;
  if (railRaf) { cancelAnimationFrame(railRaf); railRaf = 0; }
  const railEl = $('fanRail');
  if (railEl) railEl.classList.remove('dragging');
  // 松手吸附：两端磁吸 + 静音刻度 ±4 + 静音到智能区间 + 智能右侧小吸附（61~65 → 60）
  const s = Math.round(Number(state.fanModePos) || 0);
  const snap = snapRail(s);
  if (snap !== s) {
    applyRail(snap);
  }
  if (!hasKsu) { render(); return; }
  commitRail();
}

function onRailKey(e) {
  if (railDragging || busy || !state.fanDaemon) return;
  let s = Math.round(Number(state.fanModePos) || 60);
  if (e.key === 'ArrowLeft' || e.key === 'ArrowDown') {
    s = Math.max(0, s - 1);
    if (s > 40 && s < 60) s = 40;
  } else if (e.key === 'ArrowRight' || e.key === 'ArrowUp') {
    s = Math.min(100, s + 1);
    if (s > 40 && s < 60) s = 60;
  } else if (e.key === 'Home') s = 0;
  else if (e.key === 'End') s = 100;
  else return;
  e.preventDefault();
  applyRail(s);
  if (hasKsu) commitRail();
}

async function toggle() {
  if (busy) return;
  const turnOn = !state.running;
  busy = true;
  pending = turnOn ? 'starting' : 'stopping';
  render();
  if (!hasKsu) {
    setTimeout(() => {
      state.running = turnOn;
      pending = '';
      busy = false;
      render();
      toast(turnOn ? '已启用：' + state.temp + '°C' : '已停止');
    }, 1200);
    return;
  }
  try {
    const r = await sh('sh ' + CMD + ' ' + (turnOn ? 'start' : 'stop'));
    if (r.errno !== 0) throw new Error(r.stderr.trim() || '操作失败');
    toast((r.stdout.trim().split('\n').pop() || '').trim() || '完成');
    await refresh();
  } catch (e) {
    toast(e.message || String(e));
  }
  pending = '';
  busy = false;
  render();
}

async function saveTemp(t) {
  lastTempWrite = Date.now();
  if (!hasKsu) { toast('目标温度 ' + t + '°C'); return; }
  try {
    const r = await sh("printf 'FAKE_TEMP_C=" + t + "\\nLOOP_SECONDS=0.5\\n' > " + CONF);
    if (r.errno !== 0) throw new Error(r.stderr.trim() || '保存失败');
    state.temp = t;
    render();
    toast('目标温度 ' + t + '°C');
    setTimeout(refresh, 2600);
  } catch (e) {
    toast(e.message || String(e));
  }
}

async function toggleCat(cat) {
  if (busy) return;
  const set = new Set(state.cats);
  if (cat === 'other') {
    const any = GROUP_CATS.some((c) => set.has(c));
    if (any) GROUP_CATS.forEach((c) => set.delete(c));
    else GROUP_CATS.forEach((c) => set.add(c));
  } else {
    if (set.has(cat)) set.delete(cat); else set.add(cat);
  }
  if (set.size === 0) { toast('至少保留一类'); return; }
  state.cats = ALL_CATS.filter((c) => set.has(c));
  render();
  if (!hasKsu) { return; }
  busy = true;
  render();
  try {
    const r = await sh('sh ' + CMD + ' set cats ' + state.cats.join(' '));
    if (r.errno !== 0) throw new Error(r.stderr.trim() || '操作失败');
    lastCatsWrite = Date.now();
    setTimeout(refresh, 2600);
  } catch (e) {
    toast(e.message || String(e));
  }
  busy = false;
  render();
}

async function toggleFan() {
  if (busy) return;
  const next = !state.fanDaemon;
  busy = true;
  pending = next ? 'fan-on' : 'fan-off';
  render();
  if (!hasKsu) {
    setTimeout(() => {
      state.fanDaemon = next;
      if (next) {
        state.fanOn = true;
        state.fanSel = 50;
        applyRail(60);
      } else {
        state.fanOn = false;
        state.fanDuty = 0;
        state.fanRpm = 0;
        state.fanMode = 'off';
      }
      pending = '';
      busy = false;
      render();
    }, 1200);
    return;
  }
  try {
    const r = await sh('sh ' + CMD + ' fan ' + (next ? 'on' : 'off'));
    if (r.errno !== 0) throw new Error(r.stderr.trim() || '操作失败');
    state.fanDaemon = next;
    if (next) {
      state.fanOn = true;
      state.fanSel = 50;
      applyRail(60);
      startFastPoll();
    } else {
      state.fanOn = false;
      state.fanDuty = 0;
      state.fanRpm = 0;
      state.fanMode = 'off';
    }
    lastFanWrite = Date.now();
    setTimeout(refresh, 1500);
  } catch (e) { toast(e.message || String(e)); }
  pending = '';
  busy = false;
  render();
}

function setTab(name) {
  document.querySelectorAll('.tab').forEach((t) => {
    const on = t.dataset.tab === name;
    t.classList.toggle('is-active', on);
    t.setAttribute('aria-selected', on ? 'true' : 'false');
  });
  document.querySelectorAll('.page').forEach((p) => p.classList.toggle('is-active', p.dataset.page === name));
  const rootEl = document.querySelector('.app');
  if (rootEl) rootEl.dataset.tab = name;
  activeTab = name;
  if (hasKsu) { lastSlow = Date.now(); refresh(); }
}

function bind() {
  const slider = $('slider');
  if (slider) {
    slider.addEventListener('input', () => {
      editing = true;
      state.temp = Number(slider.value);
      render();
    });
    slider.addEventListener('change', async () => {
      const t = Number(slider.value);
      editing = false;
      state.temp = t;
      render();
      await saveTemp(t);
    });
  }
  const input = $('tempInput');
  if (input) {
    input.addEventListener('focus', () => { editingInput = true; });
    input.addEventListener('input', () => {
      editingInput = true;
      const v = Number(input.value);
      if (input.value !== '' && v >= MIN && v <= MAX) {
        state.temp = Math.round(v);
        render();
      }
    });
    input.addEventListener('change', async () => {
      let v = Number(input.value);
      if (!isFinite(v) || input.value.trim() === '') v = state.temp;
      v = Math.max(MIN, Math.min(MAX, Math.round(v)));
      input.value = v;
      editingInput = false;
      state.temp = v;
      render();
      await saveTemp(v);
    });
    input.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') { e.preventDefault(); input.blur(); }
    });
    input.addEventListener('blur', () => { editingInput = false; });
  }
  const tg = $('toggle');
  if (tg) tg.addEventListener('click', toggle);
  const chips = $('cats');
  if (chips) {
    chips.querySelectorAll('.chip').forEach((btn) => {
      btn.addEventListener('click', () => toggleCat(btn.dataset.cat));
    });
  }
  document.querySelectorAll('.tab').forEach((t) => {
    t.addEventListener('click', () => setTab(t.dataset.tab));
  });
  const fsw = $('fanSwitch');
  if (fsw) fsw.addEventListener('click', toggleFan);
  const railEl = $('fanRail');
  if (railEl) {
    railEl.addEventListener('pointerdown', onRailDown);
    railEl.addEventListener('pointermove', onRailMove);
    railEl.addEventListener('pointerup', onRailUp);
    railEl.addEventListener('pointercancel', onRailUp);
    railEl.addEventListener('keydown', onRailKey);
  }
  const gh = $('githubLink');
  if (gh) {
    gh.addEventListener('click', (e) => {
      e.preventDefault();
      const url = gh.href;
      let w = null;
      try { w = window.open(url, '_blank'); } catch (_) { /* fall back below */ }
      if (w) { try { w.opener = null; } catch (_) { /* ignore */ } }
      else { location.href = url; }
    });
  }
}

buildTicks();
bind();
if (hasKsu) {
  render();
  refresh();
  setInterval(() => {
    if (document.hidden) return;
    if (Date.now() - lastSlow >= 500) { lastSlow = Date.now(); refresh(); }
  }, 500);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
} else {
  const p = new URLSearchParams(location.search);
  if (p.get('on') === '1') {
    state.running = true;
  }
  state.fanOn = true;
  state.fanSel = 50;
  state.fanDaemon = true;
  applyRail(60);
  if (p.get('tab')) setTab(p.get('tab'));
  render();
}
