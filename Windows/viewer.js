"use strict";
// Sharkode Windows controller page. The Go side owns accounts, signaling,
// the WebRTC link and the clipboard; this page decodes H.264 with WebCodecs
// and turns mouse and keyboard input into normalized events.
(() => {
  const $ = id => document.getElementById(id);
  const base = new URL(".", location.href);
  const views = ["login", "pair", "picker"];
  let state = {};
  let socket = null;
  let target = "";

  function show(view) {
    for (const v of views) $(v).hidden = v !== view;
    $("stage").style.display = view === "stage" ? "flex" : "none";
    if (view === "stage") focusInput();
  }

  let toastTimer = 0;
  function toast(message, bad) {
    const t = $("toast");
    t.textContent = message;
    t.className = "show" + (bad ? " bad" : "");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { t.className = ""; }, bad ? 4000 : 2200);
  }

  async function api(path, body) {
    const init = body === undefined ? {cache: "no-store"} : {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(body)};
    const r = await fetch(new URL(path, base), init);
    const data = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(data.error || ("请求失败（" + r.status + "）"));
    return data;
  }

  function route(next) {
    state = next;
    if (!state.signedIn) return show("login");
    if (!state.paired) {
      $("pair-who").textContent = state.username ? "已登录 " + state.username : "";
      return show("pair");
    }
    $("picker-title").textContent = state.computer ? "控制 " + state.computer : "选择窗口";
    $("refresh").hidden = !state.connected;
    $("connect").textContent = state.connected ? "重新连接" : "连接";
    show("picker");
  }

  function busy(button, on) { button.disabled = on; }

  $("login-form").addEventListener("submit", async e => {
    e.preventDefault();
    const button = e.submitter;
    busy(button, true);
    $("login-error").textContent = "";
    try {
      route(await api("login", {server: $("server").value, username: $("username").value, password: $("password").value}));
      $("password").value = "";
    } catch (err) { $("login-error").textContent = err.message; }
    busy(button, false);
  });

  $("pair-form").addEventListener("submit", async e => {
    e.preventDefault();
    const button = e.submitter;
    busy(button, true);
    $("pair-error").textContent = "";
    try {
      route(await api("pair", {link: $("link").value}));
      $("link").value = "";
    } catch (err) { $("pair-error").textContent = err.message; }
    busy(button, false);
  });

  $("logout").addEventListener("click", async () => route(await api("logout", {})));
  $("unpair").addEventListener("click", async () => { closeSocket(); route(await api("unpair", {})); $("windows").replaceChildren(); });

  function renderWindows(list) {
    const ul = $("windows");
    ul.replaceChildren();
    for (const w of list || []) {
      const li = document.createElement("li");
      const b = document.createElement("button");
      b.type = "button";
      const display = w.id === "desktop" || w.id.startsWith("$"); // $display-…, $main-display
      let icon;
      if (w.icon) {
        icon = document.createElement("img");
        icon.alt = "";
        icon.src = "data:image/png;base64," + w.icon;
      } else {
        icon = document.createElement("span");
        icon.className = "glyph";
        icon.textContent = display ? "🖥" : "▢";
      }
      const text = document.createElement("span");
      text.className = "title";
      text.textContent = w.title || w.app || w.id;
      const small = document.createElement("small");
      small.textContent = display ? (w.app || "整个屏幕") : (w.app || "") + (w.minimized ? " · 已最小化" : "");
      text.appendChild(small);
      b.append(icon, text);
      b.addEventListener("click", () => openTarget(w.id, w.title || w.app));
      li.appendChild(b);
      ul.appendChild(li);
    }
  }

  $("connect").addEventListener("click", async e => {
    busy(e.target, true);
    $("picker-error").textContent = "";
    $("picker-hint").textContent = "正在建立直连…";
    try {
      const next = await api("connect", {});
      renderWindows(next.windows);
      route(next);
      $("picker-hint").textContent = "选择要镜像并控制的桌面或窗口。";
    } catch (err) {
      $("picker-error").textContent = err.message;
      $("picker-hint").textContent = "选择要镜像并控制的桌面或窗口。";
    }
    busy(e.target, false);
  });

  $("refresh").addEventListener("click", async () => {
    try { renderWindows((await api("windows")).windows); }
    catch (err) { $("picker-error").textContent = err.message; }
  });

  // ---- Video ----------------------------------------------------------
  const canvas = $("canvas");
  const ctx2d = canvas.getContext("2d", {alpha: false, desynchronized: true});
  let decoder = null, codec = "", needKey = true, stamp = 0;

  function codecFor(data) {
    // Find the SPS (NAL type 7) after an Annex B start code.
    for (let i = 0; i + 7 < data.length; i++) {
      if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1 && (data[i + 3] & 31) === 7) {
        const h = n => n.toString(16).padStart(2, "0");
        return "avc1." + h(data[i + 4]) + h(data[i + 5]) + h(data[i + 6]);
      }
    }
    return "";
  }

  function resetDecoder() {
    if (decoder && decoder.state !== "closed") { try { decoder.close(); } catch (_) {} }
    decoder = null; codec = ""; needKey = true;
  }

  function newDecoder() {
    decoder = new VideoDecoder({
      output: frame => {
        if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
          canvas.width = frame.displayWidth;
          canvas.height = frame.displayHeight;
        }
        ctx2d.drawImage(frame, 0, 0);
        frame.close();
        $("waiting").hidden = true;
        frames++;
      },
      error: err => { console.warn("decoder", err); resetDecoder(); },
    });
  }

  let frames = 0;
  function onVideo(buffer) {
    const bytes = new Uint8Array(buffer);
    if (bytes.length < 6) return;
    const key = (bytes[0] & 1) === 1;
    const data = bytes.subarray(1);
    if (needKey && !key) return;
    if (key) {
      const next = codecFor(data);
      if (next && next !== codec) {
        if (!decoder || decoder.state === "closed") newDecoder();
        try {
          decoder.configure({codec: next, optimizeForLatency: true});
          codec = next;
        } catch (err) {
          toast("无法解码画面：" + err.message, true);
          resetDecoder();
          return;
        }
      }
    }
    if (!decoder || decoder.state !== "configured") { needKey = true; return; }
    // Never queue stale pictures behind a slow decoder.
    if (decoder.decodeQueueSize > 8 && !key) { needKey = true; return; }
    needKey = false;
    decoder.decode(new EncodedVideoChunk({type: key ? "key" : "delta", timestamp: (stamp += 16666), data}));
  }

  // ---- Connection to the Go side -----------------------------------------
  function send(msg) {
    if (socket && socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify(msg));
  }

  function closeSocket() {
    if (socket) { socket.onclose = null; socket.close(); socket = null; }
    resetDecoder();
  }

  function openSocket() {
    return new Promise((resolve, reject) => {
      if (socket && socket.readyState === WebSocket.OPEN) return resolve();
      closeSocket();
      const ws = new WebSocket(new URL("ws", base).href.replace(/^http/, "ws"));
      ws.binaryType = "arraybuffer";
      ws.onopen = () => resolve();
      ws.onerror = () => reject(new Error("本地连接失败"));
      ws.onmessage = e => {
        if (typeof e.data !== "string") return onVideo(e.data);
        const m = JSON.parse(e.data);
        if (m.type === "notice") toast(m.message);
        else if (m.type === "error" || m.type === "receipt") toast(m.message, true);
        else if (m.type === "ended") {
          toast(m.message, true);
          closeSocket();
          api("state").then(route);
        }
      };
      ws.onclose = () => { socket = null; };
      socket = ws;
    });
  }

  async function openTarget(id, title) {
    target = id;
    $("status").textContent = title || "";
    $("waiting").hidden = false;
    resetDecoder();
    show("stage");
    try {
      await openSocket();
      send({t: "sync", on: $("sync").checked});
      send({t: "open", target: id, quality: $("quality").value});
      const s = await api("state");
      if (s.route) $("status").textContent = (title || "") + " · " + s.route;
      $("pull").disabled = $("push").disabled = !s.clipboard;
      $("sync").disabled = !s.clipboard;
      if (!s.clipboard) $("sync").parentElement.title = "这台电脑暂不支持剪贴板同步，请更新它的 Sharkode。";
    } catch (err) { toast(err.message, true); }
  }

  $("quality").addEventListener("change", () => { if (target) { resetDecoder(); send({t: "open", target, quality: $("quality").value}); } focusInput(); });
  $("sync").addEventListener("change", () => { send({t: "sync", on: $("sync").checked}); focusInput(); });
  $("pull").addEventListener("click", () => { send({t: "pullClipboard"}); focusInput(); });
  $("push").addEventListener("click", () => { send({t: "pushClipboard"}); focusInput(); });
  $("shortcut").addEventListener("change", e => {
    const [mods, key] = e.target.value.split("|");
    e.target.value = "";
    if (key) send({t: "key", key, mods: mods.split(",")});
    focusInput();
  });
  $("back").addEventListener("click", async () => {
    target = "";
    resetDecoder();
    route(await api("state"));
    $("refresh").click();
  });
  $("disconnect").addEventListener("click", async () => {
    target = "";
    closeSocket();
    route(await api("disconnect", {}));
    $("windows").replaceChildren();
  });

  // ---- Mouse --------------------------------------------------------------
  // The picture is letterboxed inside the canvas box (object-fit: contain).
  function norm(e) {
    const r = canvas.getBoundingClientRect();
    const scale = Math.min(r.width / canvas.width, r.height / canvas.height) || 1;
    const w = canvas.width * scale, h = canvas.height * scale;
    const rx = (e.clientX - r.left - (r.width - w) / 2) / Math.max(1, w);
    const ry = (e.clientY - r.top - (r.height - h) / 2) / Math.max(1, h);
    const clamp = v => Math.min(1, Math.max(0, v));
    return {x: clamp(rx), y: clamp(ry), inside: rx >= 0 && rx <= 1 && ry >= 0 && ry <= 1, px: e.clientX, py: e.clientY};
  }
  function ready() { return target && $("waiting").hidden; }

  let press = null, lastMove = 0;
  canvas.addEventListener("mousedown", e => {
    if (!ready() || e.button !== 0) return;
    e.preventDefault();
    focusInput();
    const p = norm(e);
    if (!p.inside) return;
    press = {start: p, last: p, dragging: false};
  });
  window.addEventListener("mousemove", e => {
    if (!ready()) return;
    if (press) {
      const p = norm(e);
      if (!press.dragging && Math.hypot(p.px - press.start.px, p.py - press.start.py) > 4) {
        press.dragging = true;
        send({t: "dragStart", x: press.start.x, y: press.start.y});
      }
      if (press.dragging) {
        const dx = p.x - press.last.x, dy = p.y - press.last.y;
        if (dx || dy) send({t: "dragMove", dx, dy});
        press.last = p;
      }
      return;
    }
    if (e.target !== canvas) return;
    const now = performance.now();
    if (now - lastMove < 33) return;
    const p = norm(e);
    if (!p.inside) return;
    lastMove = now;
    send({t: "move", x: p.x, y: p.y});
  });
  window.addEventListener("mouseup", e => {
    if (!press || e.button !== 0) return;
    const p = press;
    press = null;
    if (p.dragging) send({t: "dragEnd"});
    else send({t: "click", x: p.start.x, y: p.start.y, button: 0});
  });
  canvas.addEventListener("contextmenu", e => {
    e.preventDefault();
    const p = norm(e);
    if (!ready() || !p.inside) return;
    send({t: "click", x: p.x, y: p.y, button: 2});
    focusInput();
  });
  let wheel = 0;
  canvas.addEventListener("wheel", e => {
    e.preventDefault();
    if (!ready()) return;
    wheel += e.deltaMode === 1 ? e.deltaY / 3 : e.deltaMode === 2 ? e.deltaY * 3 : e.deltaY / 100;
    const notches = Math.trunc(wheel);
    if (!notches) return;
    wheel -= notches;
    const p = norm(e);
    if (!p.inside) return;
    send({t: "wheel", x: p.x, y: p.y, notches: -notches});
  }, {passive: false});

  // ---- Keyboard -------------------------------------------------------------
  // A hidden textarea keeps focus so that IME composition works; committed
  // text is sent as Unicode and named keys and shortcuts as chords.
  const ime = $("ime");
  function focusInput() { if (target) ime.focus({preventScroll: true}); }
  $("screen").addEventListener("mousedown", () => setTimeout(focusInput));

  const named = {Enter: "↩", NumpadEnter: "↩", Backspace: "⌫", Tab: "Tab", Escape: "Esc", ArrowLeft: "←", ArrowRight: "→", ArrowUp: "↑", ArrowDown: "↓", Delete: "Del", Home: "Home", End: "End", PageUp: "PgUp", PageDown: "PgDn", Insert: "Ins"};
  for (let i = 1; i <= 12; i++) named["F" + i] = "F" + i;
  const punct = {Minus: "-", Equal: "=", BracketLeft: "[", BracketRight: "]", Backslash: "\\", Semicolon: ";", Quote: "'", Comma: ",", Period: ".", Slash: "/", Backquote: "`", Space: "space"};
  function printable(code) {
    if (/^Key[A-Z]$/.test(code)) return code.slice(3).toLowerCase();
    if (/^Digit[0-9]$/.test(code)) return code.slice(5);
    return punct[code] || "";
  }

  ime.addEventListener("keydown", e => {
    if (!target || e.isComposing || e.keyCode === 229) return;
    const mods = [];
    if (e.ctrlKey) mods.push("ctrl");
    if (e.metaKey) mods.push("meta");
    if (e.altKey) mods.push("alt");
    if (e.shiftKey) mods.push("shift");
    const special = named[e.code] || named[e.key];
    const key = special || printable(e.code);
    if (!key) return;
    const chord = e.ctrlKey || e.altKey || e.metaKey;
    if (!special && !chord) return; // Plain text arrives through "input".
    e.preventDefault();
    const only = (...m) => mods.length === m.length && m.every(x => mods.includes(x));
    if (only("ctrl") && (key === "c" || key === "x")) return send({t: "copy", key, mods});
    if (only("ctrl") && key === "v") return send({t: "paste", key, mods});
    send({t: "key", key, mods});
  });
  ime.addEventListener("input", e => {
    if (e.isComposing) return;
    if (ime.value) send({t: "text", text: ime.value});
    ime.value = "";
  });
  ime.addEventListener("compositionend", e => {
    if (e.data) send({t: "text", text: e.data});
    ime.value = "";
  });
  // Keep shortcuts such as F5 or Ctrl+W from acting on this window.
  window.addEventListener("keydown", e => { if (target && e.target !== ime && $("stage").style.display === "flex") e.preventDefault(); });

  // ---- Start ----------------------------------------------------------------
  if (typeof VideoDecoder === "undefined") {
    document.body.insertAdjacentHTML("afterbegin", '<p role="alert" style="padding:8px 16px">此系统的 WebView2 不支持 WebCodecs，请更新 Microsoft Edge WebView2 Runtime。</p>');
  }
  window.__viewer = {frames: () => frames, target: () => target};
  api("state").then(route).catch(err => { show("login"); $("login-error").textContent = err.message; });
})();
