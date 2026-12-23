'use strict';
const $ = id => document.getElementById(id);
const isMac = /Mac|iPhone|iPad/.test(navigator.platform);
const isTouch = matchMedia('(pointer:coarse)').matches;
const pref = {
  get: (k, d) => { try { return localStorage.getItem('mr.' + k) ?? d; } catch { return d; } },
  set: (k, v) => { try { localStorage.setItem('mr.' + k, v); } catch {} },
};

/* ---------- Đăng nhập ---------- */
function showLogin(msg = '') {
  stopSession();
  $('remote').hidden = true;
  $('login').hidden = false;
  $('loginError').textContent = msg;
  $('password').value = '';
  if (!isTouch) ($('username').value ? $('password') : $('username')).focus();
}

$('peek').onclick = () => {
  const p = $('password'), show = p.type === 'password';
  p.type = show ? 'text' : 'password';
  $('peek').textContent = show ? 'Ẩn' : 'Hiện';
};

$('loginForm').onsubmit = async e => {
  e.preventDefault();
  const btn = $('loginBtn');
  btn.disabled = true; btn.textContent = 'Đang đăng nhập…'; $('loginError').textContent = '';
  try {
    const r = await fetch('/api/login', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: $('username').value.trim(), password: $('password').value }),
    });
    if (r.ok) { $('password').value = ''; await boot(); return; }
    const d = await r.json().catch(() => ({}));
    $('loginError').textContent =
      d.error === 'wrong' ? `Sai tài khoản hoặc mật khẩu. ${d.left ? `Còn ${d.left} lần thử.` : 'Tạm khoá 15 phút.'}`
      : d.error === 'blocked' ? `Nhập sai quá nhiều. Thử lại sau ${Math.ceil(d.seconds / 60)} phút.`
      : 'Máy đang bận, thử lại sau vài giây.';
  } catch {
    $('loginError').textContent = 'Không kết nối được tới máy Mac.';
  } finally {
    btn.disabled = false; btn.textContent = 'Đăng nhập';
  }
};

async function boot() {
  let r;
  try { r = await fetch('/api/me'); } catch { r = null; }
  if (r?.status === 401) return showLogin();
  if (!r?.ok) { retryLater(); return; }
  const me = await r.json();
  document.title = `${me.host} · MeoRemote`;
  $('login').hidden = true;
  $('remote').hidden = false;
  if (!('VideoDecoder' in window)) {
    return notice('Trình duyệt chưa hỗ trợ', 'Cần Chrome/Edge 94, Safari 16.4 hoặc Firefox 130 trở lên, và phải mở bằng https.');
  }
  connect();
}

/* ---------- Kết nối ---------- */
let ws = null, wanted = false, retry = 0, retryTimer = 0, pingTimer = 0, statTimer = 0;
const send = o => { if (ws?.readyState === 1) ws.send(JSON.stringify(o)); };

function connect() {
  clearTimeout(retryTimer);
  wanted = true;
  if (!frameSize.w) notice('Đang kết nối…', '');
  const s = ws = new WebSocket(`${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/ws`);
  s.binaryType = 'arraybuffer';
  s.onopen = () => {
    retry = 0;
    send({ t: 'quality', id: pref.get('quality', isTouch ? 'saver' : 'balanced') });
    if (document.hidden) send({ t: 'vis', v: false });
    clearInterval(pingTimer);
    pingTimer = setInterval(ping, 1500);
    ping();
  };
  s.onmessage = e => { if (s === ws) typeof e.data === 'string' ? onEvent(JSON.parse(e.data)) : onVideo(e.data); };
  s.onclose = e => {
    if (s !== ws) return;
    ws = null;
    clearInterval(pingTimer);
    resetDecoder();
    setPing(null);
    if (!wanted) return;
    if (e.code === 4001) {
      wanted = false;
      return notice('Đã ngắt điều khiển', 'Phiên này bị ngắt vì có nơi khác mở điều khiển, hoặc máy Mac đã ngắt.', 'Điều khiển ở đây', connect);
    }
    if (e.code === 4003) return showLogin('Phiên đăng nhập đã hết, đăng nhập lại nhé.');
    retryLater();
  };
}

function retryLater() {
  const wait = Math.min(1000 * 2 ** retry++, 10000);
  $('login').hidden = true; $('remote').hidden = false;
  notice('Mất kết nối', 'Đang tự kết nối lại…');
  clearTimeout(retryTimer);
  retryTimer = setTimeout(boot, wait);
}

function stopSession() {
  wanted = false;
  clearTimeout(retryTimer);
  clearInterval(pingTimer);
  const s = ws; ws = null;
  s?.close();
  resetDecoder();
}

/* ---------- Video ---------- */
const canvas = $('screen'), ctx = canvas.getContext('2d', { alpha: false, desynchronized: true });
const frameSize = { w: 0, h: 0 };
let decoder = null, config = null, waitKey = true, frames = 0, bytes = 0;

function resetDecoder() {
  if (decoder && decoder.state !== 'closed') decoder.close();
  decoder = null; waitKey = true;
}

function makeDecoder() {
  resetDecoder();
  const d = decoder = new VideoDecoder({
    output: f => {
      if (canvas.width !== f.displayWidth || canvas.height !== f.displayHeight) {
        canvas.width = f.displayWidth; canvas.height = f.displayHeight;
        frameSize.w = f.displayWidth; frameSize.h = f.displayHeight;
        layout();
      }
      ctx.drawImage(f, 0, 0);
      f.close();
      frames++;
      if (!$('notice').hidden) $('notice').hidden = true;
    },
    error: () => { if (d === decoder) { decoder = null; waitKey = true; send({ t: 'key' }); } },
  });
  d.configure(config);
}

function onVideo(buf) {
  const v = new DataView(buf), key = v.getUint8(1) === 1, seq = v.getUint32(2);
  bytes += buf.byteLength;
  if (config && !(waitKey && !key)) {
    try {
      if (!decoder) makeDecoder();
      decoder.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp: performance.now() * 1000, data: new Uint8Array(buf, 6) }));
      waitKey = false;
    } catch { decoder = null; waitKey = true; send({ t: 'key' }); }
  }
  send({ t: 'a', s: seq, q: decoder?.decodeQueueSize ?? 0 });
}

function onEvent(m) {
  switch (m.t) {
    case 'cfg':
      config = { codec: m.codec, description: Uint8Array.from(atob(m.desc), c => c.charCodeAt(0)), codedWidth: m.w, codedHeight: m.h, optimizeForLatency: true };
      resetDecoder();
      $('sSize').textContent = `${m.w} × ${m.h}`;
      markQuality(m.quality);
      break;
    case 'pong': setPing(performance.now() - pings.get(m.i)); pings.delete(m.i); break;
    case 'cursor': setCursor(m); break;
    case 'clip': onRemoteClip(m.s); break;
    case 'displays': showDisplays(m); break;
    case 'warn': toast(m.m, 6000); break;
    case 'err': notice('Chưa xem được màn hình', m.m); break;
  }
}

const pings = new Map();
let pingId = 0;
function ping() { pings.set(++pingId, performance.now()); if (pings.size > 20) pings.clear(); send({ t: 'ping', i: pingId }); }
function setPing(ms) {
  const ok = Number.isFinite(ms);
  $('ms').textContent = ok ? `${Math.round(ms)} ms` : '--';
  $('sPing').textContent = $('ms').textContent;
  $('dot').className = !ok ? '' : ms < 80 ? 'good' : ms < 180 ? 'mid' : 'bad';
}
setInterval(() => {
  $('sFps').textContent = `${frames} hình/giây`;
  $('sBw').textContent = `${(bytes * 8 / 1e6).toFixed(1)} Mbps`;
  frames = bytes = 0;
}, 1000);

document.addEventListener('visibilitychange', () => {
  if (document.hidden) releaseKeys();
  send({ t: 'vis', v: !document.hidden });
});

/* ---------- Bố cục + con trỏ ---------- */
const stage = $('stage'), pointer = $('pointer');
const view = { x: 0, y: 0, w: 1, h: 1, zoom: 1 };
const cur = { x: .5, y: .5, hx: 0, hy: 0 };

function layout() {
  if (!frameSize.w) return;
  const vv = window.visualViewport, vw = vv?.width ?? innerWidth, vh = vv?.height ?? innerHeight;
  const s = Math.min(vw / frameSize.w, vh / frameSize.h) * view.zoom;
  view.w = frameSize.w * s; view.h = frameSize.h * s;
  const place = (size, box, c) => size <= box ? (box - size) / 2 : Math.min(0, Math.max(box - size, box / 2 - c * size));
  view.x = place(view.w, vw, cur.x); view.y = place(view.h, vh, cur.y);
  canvas.style.width = view.w + 'px'; canvas.style.height = view.h + 'px';
  canvas.style.transform = `translate(${view.x}px,${view.y}px)`;
  drawPointer();
}
function drawPointer() {
  pointer.style.transform = `translate(${view.x + cur.x * view.w - cur.hx}px,${view.y + cur.y * view.h - cur.hy}px)`;
}
addEventListener('resize', layout);
window.visualViewport?.addEventListener('resize', layout);

function setCursor(m) {
  cur.hx = m.x; cur.hy = m.y;
  const u = p => `url("data:image/png;base64,${p}")`, at = `${Math.round(m.x)} ${Math.round(m.y)}, default`;
  stage.style.cursor = `${u(m.p1)} ${at}`;
  stage.style.cursor = `-webkit-image-set(${u(m.p1)} 1x, ${u(m.p2)} 2x) ${at}`;
  stage.style.cursor = `image-set(${u(m.p1)} 1x, ${u(m.p2)} 2x) ${at}`;
  pointer.src = `data:image/png;base64,${m.p2}`;
  pointer.width = m.w; pointer.height = m.h;
  drawPointer();
}

/* ---------- Chuột ---------- */
const clamp = v => Math.min(1, Math.max(0, v));
function setPos(e) { cur.x = clamp((e.clientX - view.x) / view.w); cur.y = clamp((e.clientY - view.y) / view.h); }

let lastMove = 0, moveTimer = 0;
function flushMove() { clearTimeout(moveTimer); moveTimer = 0; lastMove = performance.now(); send({ t: 'm', x: cur.x, y: cur.y }); }
function queueMove() {
  const wait = 8 - (performance.now() - lastMove);
  if (wait <= 0) flushMove(); else if (!moveTimer) moveTimer = setTimeout(flushMove, wait);
}

const last = { t: 0, x: 0, y: 0, b: -1, n: 0 };
function clicks(b) {
  const t = performance.now(), px = cur.x * view.w, py = cur.y * view.h;
  last.n = b === last.b && t - last.t < 400 && Math.hypot(px - last.x, py - last.y) < 8 ? last.n % 3 + 1 : 1;
  Object.assign(last, { t, x: px, y: py, b });
  return last.n;
}
function button(b, d, n = last.n) {
  if (moveTimer) flushMove();
  send({ t: 'b', b, d, x: cur.x, y: cur.y, n });
}

stage.addEventListener('pointermove', e => { if (e.pointerType !== 'touch') { pointer.hidden = true; setPos(e); queueMove(); } });
stage.addEventListener('pointerdown', e => {
  closePanels();
  if (e.pointerType !== 'touch') stage.setPointerCapture(e.pointerId); // kéo ra ngoài cửa sổ vẫn nhận
});
// Nút bấm dùng sự kiện mouse: pointer events không báo riêng nút thứ hai khi đang giữ nút thứ nhất.
stage.addEventListener('mousedown', e => {
  e.preventDefault();
  stage.focus({ preventScroll: true });
  if (e.button <= 2) { setPos(e); button(e.button, true, clicks(e.button)); }
});
stage.addEventListener('mouseup', e => { if (e.button <= 2) { setPos(e); button(e.button, false); } });
stage.addEventListener('pointercancel', e => { if (e.pointerType !== 'touch') send({ t: 'release' }); });
stage.addEventListener('contextmenu', e => e.preventDefault());
stage.addEventListener('auxclick', e => e.preventDefault());

let sx = 0, sy = 0, scrollQueued = false;
function scroll(dx, dy) {
  sx += dx; sy += dy;
  if (scrollQueued) return;
  scrollQueued = true;
  setTimeout(() => {
    scrollQueued = false;
    const x = Math.trunc(sx), y = Math.trunc(sy);
    sx -= x; sy -= y;
    if (x || y) send({ t: 'w', x, y });
  }, 8);
}
stage.addEventListener('wheel', e => {
  e.preventDefault();
  const k = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? innerHeight : 1;
  scroll(e.deltaX * k, e.deltaY * k);
}, { passive: false });

/* ---------- Cảm ứng ---------- */
// 1 ngón: di chuột, chạm = bấm, giữ rồi kéo = kéo thả. 2 ngón: cuộn, chạm = chuột phải, chụm = phóng to.
let g = null;
const mid = t => ({ x: (t[0].clientX + t[1].clientX) / 2, y: (t[0].clientY + t[1].clientY) / 2, d: Math.hypot(t[0].clientX - t[1].clientX, t[0].clientY - t[1].clientY) });

stage.addEventListener('touchstart', e => {
  e.preventDefault();
  pointer.hidden = false;
  const t = e.touches;
  if (!g) {
    g = { t0: performance.now(), x0: t[0].clientX, y0: t[0].clientY, x: t[0].clientX, y: t[0].clientY, max: 1, moved: false, drag: false };
    g.hold = setTimeout(() => {
      if (!g || g.moved || g.max > 1) return;
      if ($('optDirect').checked) { setPos({ clientX: g.x, clientY: g.y }); drawPointer(); }
      g.drag = true; navigator.vibrate?.(15); button(0, true, 1);
    }, 380);
  }
  g.max = Math.max(g.max, t.length);
  if (t.length === 2 && !g.drag) { clearTimeout(g.hold); g.two = mid(t); g.d0 = g.two.d; g.z0 = view.zoom; g.mode = ''; }
}, { passive: false });

stage.addEventListener('touchmove', e => {
  e.preventDefault();
  if (!g) return;
  const t = e.touches;
  if (t.length === 1 && (g.max === 1 || g.drag)) {
    const dx = t[0].clientX - g.x, dy = t[0].clientY - g.y;
    if (!g.moved && !g.drag && Math.hypot(t[0].clientX - g.x0, t[0].clientY - g.y0) < 6) return;
    g.moved = true; clearTimeout(g.hold);
    g.x = t[0].clientX; g.y = t[0].clientY;
    const accel = 1.1 + Math.min(1.6, Math.hypot(dx, dy) / 14);
    cur.x = clamp(cur.x + dx * accel / view.w); cur.y = clamp(cur.y + dy * accel / view.h);
    view.zoom > 1 || view.w > innerWidth ? layout() : drawPointer();
    queueMove();
  } else if (t.length === 2 && g.two) {
    const m = mid(t), dx = m.x - g.two.x, dy = m.y - g.two.y;
    if (!g.mode) {
      if (Math.abs(m.d - g.d0) > 26) g.mode = 'zoom';
      else if (Math.hypot(dx, dy) > 8) g.mode = 'scroll';
      else return;
    }
    g.moved = true;
    if (g.mode === 'zoom') { view.zoom = Math.min(6, Math.max(1, g.z0 * m.d / g.d0)); layout(); }
    else scroll(-dx * 2, -dy * 2);
    g.two = m;
  }
}, { passive: false });

function touchEnd(e) {
  e.preventDefault();
  if (!g || e.touches.length) return;
  clearTimeout(g.hold);
  const s = g; g = null;
  if (s.drag) return button(0, false);
  if (e.type === 'touchcancel' || s.moved || performance.now() - s.t0 > 380) return;
  if (s.max === 1) {
    if ($('optDirect').checked) { setPos({ clientX: s.x0, clientY: s.y0 }); drawPointer(); }
    button(0, true, clicks(0)); button(0, false);
  } else if (s.max === 2) { button(2, true, 1); button(2, false, 1); }
}
stage.addEventListener('touchend', touchEnd, { passive: false });
stage.addEventListener('touchcancel', touchEnd, { passive: false });

/* ---------- Bàn phím ---------- */
const down = new Set();
const MODS = /^(Meta|Control|Alt|Shift)(Left|Right)$/;
const swapped = c => $('optSwap').checked ? c.replace(/^Control/, '\0').replace(/^Meta/, 'Control').replace('\0', 'Meta') : c;
const typing = e => e.target.matches?.('input,textarea') && e.target.id !== 'kbd';
function releaseKeys() { down.clear(); send({ t: 'release' }); document.querySelectorAll('[data-mod]').forEach(b => b.setAttribute('aria-pressed', 'false')); }

addEventListener('keydown', e => {
  if ($('remote').hidden || typing(e)) return;
  if (e.target.closest?.('button') && (e.code === 'Enter' || e.code === 'Space' || e.code === 'Tab')) return;
  if (e.isComposing || e.keyCode === 229 || !e.code) return; // bộ gõ điện thoại: xử lý ở sự kiện input
  // Bàn phím ảo: chữ, xoá, xuống dòng đi qua sự kiện input để không gửi hai lần.
  if (isTouch && e.target.id === 'kbd' && !e.metaKey && !e.ctrlKey && (e.key.length === 1 || e.key === 'Backspace' || e.key === 'Enter')) return;
  e.preventDefault();
  const c = swapped(e.code), mod = MODS.test(c), cmd = $('optSwap').checked ? e.ctrlKey : e.metaKey;
  if (cmd && !mod) {
    if (c === 'KeyV' && !e.shiftKey && !e.altKey) { if (!e.repeat) paste(); return; }
    // macOS không báo nhả phím khi đang giữ ⌘, nên gửi luôn bấm + nhả.
    send({ t: 'k', c, d: true }); send({ t: 'k', c, d: false });
    return;
  }
  if (mod && e.repeat) return;
  down.add(c);
  send({ t: 'k', c, d: true, l: e.getModifierState('CapsLock') });
});
addEventListener('keyup', e => {
  if ($('remote').hidden) return;
  const c = swapped(e.code);
  if (down.delete(c)) { e.preventDefault(); send({ t: 'k', c, d: false }); }
});
addEventListener('blur', () => { if (!$('remote').hidden) releaseKeys(); });

// Bàn phím điện thoại: so chữ trước/sau để hỗ trợ gõ tiếng Việt và gợi ý từ.
const kbd = $('kbd'), PAD = '\u200b'.repeat(40);
let prev = PAD;
const resetKbd = () => { kbd.value = prev = PAD; kbd.setSelectionRange(PAD.length, PAD.length); };
kbd.addEventListener('input', e => {
  const a = [...prev], b = [...kbd.value];
  let i = 0;
  while (i < a.length && i < b.length && a[i] === b[i]) i++;
  const add = b.slice(i).join('').replaceAll('\u200b', '');
  const held = document.querySelector('[data-mod][aria-pressed=true]');
  if (held && /^[a-z0-9]$/i.test(add)) { // đang giữ ⌘/⌃… trên màn hình: gửi như phím thật
    const c = (/\d/.test(add) ? 'Digit' : 'Key') + add.toUpperCase();
    send({ t: 'k', c, d: true }); send({ t: 'k', c, d: false });
    releaseKeys();
    return resetKbd();
  }
  if (a.length > i || add) send({ t: 'text', n: a.length - i, s: add });
  prev = kbd.value;
  if (!e.isComposing && (b.length < 12 || b.length > 400 || add.includes('\n'))) resetKbd();
});
$('btnKbd').onclick = () => {
  if (document.activeElement === kbd) return kbd.blur();
  closePanels(); resetKbd(); kbd.focus({ preventScroll: true });
};
$('btnKbd').onpointerdown = e => e.preventDefault();

const COMBOS = [
  ['Spotlight', '⌘ Space', ['MetaLeft', 'Space']], ['Đổi app', '⌘ Tab', ['MetaLeft', 'Tab']],
  ['Mission Control', '', 'mission'], ['Đổi bộ gõ', '⌃ Space', ['ControlLeft', 'Space']],
  ['Đóng cửa sổ', '⌘ W', ['MetaLeft', 'KeyW']], ['Thoát app', '⌘ Q', ['MetaLeft', 'KeyQ']],
  ['Chụp vùng', '⇧⌘ 4', ['ShiftLeft', 'MetaLeft', 'Digit4']], ['Buộc thoát', '⌥⌘ Esc', ['AltLeft', 'MetaLeft', 'Escape']],
  ['Esc', '', ['Escape']], ['Tab', '', ['Tab']], ['Xoá tới', '⌦', ['Delete']], ['Enter', '↩', ['Enter']],
  ['Lên', '↑', ['ArrowUp']], ['Xuống', '↓', ['ArrowDown']], ['Trái', '←', ['ArrowLeft']], ['Phải', '→', ['ArrowRight']],
];
for (const [name, hint, k] of COMBOS) {
  const b = document.createElement('button'), h = document.createElement('kbd');
  b.append(name, h); h.textContent = hint;
  b.onclick = () => { if (k === 'mission') send({ t: 'mission' }); else { send({ t: 'combo', k }); document.querySelectorAll('[data-mod]').forEach(x => x.setAttribute('aria-pressed', 'false')); } };
  $('combos').append(b);
}
document.querySelectorAll('[data-mod]').forEach(b => b.onclick = () => {
  const on = b.getAttribute('aria-pressed') !== 'true';
  b.setAttribute('aria-pressed', on);
  send({ t: 'k', c: b.dataset.mod, d: on });
});

/* ---------- Clipboard ---------- */
let remoteClip = null;
async function paste() {
  let s = '';
  try { s = await navigator.clipboard.readText(); } catch {}
  send({ t: 'paste', s: s === remoteClip ? '' : s });
}
async function onRemoteClip(s) {
  remoteClip = s;
  $('clipText').value = s;
  try { await navigator.clipboard.writeText(s); } catch {}
}
$('clipCopy').onclick = async () => {
  try { await navigator.clipboard.writeText($('clipText').value); toast('Đã chép'); }
  catch { $('clipText').select(); toast(document.execCommand('copy') ? 'Đã chép' : 'Trình duyệt không cho chép'); }
};
$('clipSend').onclick = () => { send({ t: 'paste', s: $('clipText').value }); closePanels(); stage.focus(); };

/* ---------- Thanh công cụ ---------- */
function closePanels() {
  document.querySelectorAll('.panel').forEach(p => p.hidden = true);
  document.querySelectorAll('[data-panel]').forEach(b => b.classList.remove('on'));
}
document.querySelectorAll('[data-panel]').forEach(b => b.onclick = () => {
  const p = $('p-' + b.dataset.panel), open = p.hidden;
  closePanels();
  p.hidden = !open; b.classList.toggle('on', open);
  if (!open) stage.focus();
});
$('grip').onclick = () => {
  const min = $('bar').classList.toggle('min');
  $('grip').setAttribute('aria-expanded', !min);
  closePanels(); stage.focus();
};
$('btnFull').onclick = async () => {
  const el = document.documentElement;
  if (document.fullscreenElement) return document.exitFullscreen();
  if (!el.requestFullscreen) return toast('Trên iPhone: bấm Chia sẻ → Thêm vào MH chính để mở toàn màn hình', 5000);
  await el.requestFullscreen({ navigationUI: 'hide' }).catch(() => {});
  navigator.keyboard?.lock?.().catch(() => {}); // Chrome: bắt được cả ⌘W, ⌘Tab, Esc
  stage.focus();
};
$('btnOut').onclick = async () => {
  wanted = false;
  await fetch('/api/logout', { method: 'POST' }).catch(() => {});
  if (document.fullscreenElement) document.exitFullscreen();
  showLogin();
};

function markQuality(id) { document.querySelectorAll('[data-q]').forEach(b => b.setAttribute('aria-pressed', b.dataset.q === id)); }
document.querySelectorAll('[data-q]').forEach(b => b.onclick = () => { pref.set('quality', b.dataset.q); markQuality(b.dataset.q); send({ t: 'quality', id: b.dataset.q }); });

function showDisplays({ list, current }) {
  $('displayBox').hidden = list.length < 2;
  $('displays').replaceChildren(...list.map((d, i) => {
    const b = document.createElement('button');
    b.textContent = `${i + 1}${d.main ? ' (chính)' : ''}`;
    b.setAttribute('aria-pressed', d.id === current);
    b.onclick = () => { send({ t: 'display', id: d.id }); showDisplays({ list, current: d.id }); };
    return b;
  }));
}

$('optSwap').checked = pref.get('swap', isMac ? '0' : '1') === '1';
$('optSwap').onchange = e => { releaseKeys(); pref.set('swap', e.target.checked ? '1' : '0'); };
$('optDirect').checked = pref.get('direct', '0') === '1';
$('optDirect').onchange = e => pref.set('direct', e.target.checked ? '1' : '0');

function notice(title, text, btn, fn) {
  $('noticeTitle').textContent = title; $('noticeText').textContent = text;
  $('noticeBtn').hidden = !btn;
  if (btn) { $('noticeBtn').textContent = btn; $('noticeBtn').onclick = fn; }
  $('notice').hidden = false;
}
let toastTimer = 0;
function toast(s, ms = 1800) {
  $('toast').textContent = s; $('toast').classList.add('show');
  clearTimeout(toastTimer); toastTimer = setTimeout(() => $('toast').classList.remove('show'), ms);
}

boot();
