import Foundation

/// Página web autónoma servida en `GET /` para iPad o teléfono en red local (R6).
/// - 100 % sin internet: cero fuentes, scripts, estilos o recursos externos.
/// - Textos completamente en español, botones grandes de alto contraste.
/// - Nunca inserta títulos ni datos con `innerHTML`; usa únicamente nodos DOM y `textContent`.
public enum RemoteWebClientHTML {
    /// Escapa caracteres HTML especiales por defensa en profundidad.
    public static func escapeHTML(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result.append("&amp;")
            case "<": result.append("&lt;")
            case ">": result.append("&gt;")
            case "\"": result.append("&quot;")
            case "'": result.append("&#39;")
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    public static let document: String = """
    <!DOCTYPE html>
    <html lang="es">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
    <title>Secuencias — Control remoto</title>
    <style>
    :root {
      --bg: #101318;
      --panel: #1a1f28;
      --elev: #242b38;
      --border: rgba(255,255,255,0.12);
      --border-strong: rgba(255,255,255,0.24);
      --text: #ffffff;
      --text-sec: rgba(255,255,255,0.72);
      --text-muted: rgba(255,255,255,0.48);
      --play: #24c773;
      --pause: #f59e24;
      --fade: #8f6bf5;
      --cue: #33c2eb;
      --warn: #f5a82e;
      --danger: #eb454a;
    }
    * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
    html, body {
      margin: 0;
      padding: 0;
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", Roboto, sans-serif;
      min-height: 100%;
    }
    body { padding: 14px; max-width: 920px; margin: 0 auto; }
    .hidden { display: none !important; }
    .card {
      background: var(--panel);
      border: 1px solid var(--border);
      border-radius: 14px;
      padding: 14px;
      margin-bottom: 12px;
    }
    .topbar {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      flex-wrap: wrap;
      margin-bottom: 12px;
    }
    .brand { display: flex; align-items: center; gap: 10px; font-weight: 800; font-size: 18px; }
    .dot { width: 10px; height: 10px; border-radius: 999px; background: var(--play); display: inline-block; }
    .dot.offline { background: var(--danger); }
    .dot.warn { background: var(--warn); }
    .pill {
      display: inline-flex;
      align-items: center;
      gap: 7px;
      background: var(--elev);
      border: 1px solid var(--border);
      border-radius: 999px;
      padding: 6px 12px;
      font-size: 12px;
      font-weight: 700;
    }
    .btn {
      appearance: none;
      border: 1px solid var(--border-strong);
      border-radius: 12px;
      background: var(--elev);
      color: var(--text);
      font-weight: 800;
      font-size: 16px;
      min-height: 58px;
      padding: 12px 16px;
      cursor: pointer;
      touch-action: manipulation;
      display: inline-flex;
      flex-direction: column;
      align-items: center;
      justify-content: center;
      gap: 3px;
      text-align: center;
    }
    .btn:active { transform: scale(0.985); opacity: 0.92; }
    .btn:disabled { opacity: 0.4; cursor: not-allowed; }
    .btn-small { min-height: 40px; font-size: 13px; padding: 8px 14px; flex-direction: row; }
    .btn-play { background: var(--play); color: #08120c; border-color: var(--play); }
    .btn-pause { background: var(--pause); color: #1a1000; border-color: var(--pause); }
    .btn-fade { background: rgba(143,107,245,0.24); border-color: var(--fade); color: #ffffff; }
    .btn-fade.active { background: var(--fade); color: #ffffff; }
    .btn-danger { background: rgba(235,69,74,0.22); border-color: var(--danger); color: #ffffff; }
    .btn-warn { background: var(--warn); border-color: var(--warn); color: #161000; }
    .sub { font-size: 11px; font-weight: 600; opacity: 0.85; }
    .banner {
      border-radius: 12px;
      padding: 12px 14px;
      margin-bottom: 12px;
      border: 1px solid transparent;
      font-size: 14px;
      line-height: 1.35;
    }
    .banner-offline { background: rgba(235,69,74,0.2); border-color: var(--danger); }
    .banner-confirm { background: var(--warn); color: #161000; font-weight: 700; }
    .banner-alert { background: rgba(245,168,46,0.16); border-color: var(--warn); }
    .banner-alert.critical { background: rgba(235,69,74,0.18); border-color: var(--danger); }
    .banner-title { font-weight: 800; margin-bottom: 4px; }
    .confirm-actions { display: flex; gap: 10px; margin-top: 10px; flex-wrap: wrap; }
    .pair-wrap { max-width: 440px; margin: 28px auto; }
    .field-label { display: block; font-size: 13px; font-weight: 700; color: var(--text-sec); margin: 12px 0 6px; }
    .input {
      width: 100%;
      background: var(--elev);
      color: var(--text);
      border: 1px solid var(--border-strong);
      border-radius: 10px;
      padding: 14px;
      font-size: 18px;
      outline: none;
    }
    .input-code {
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 28px;
      font-weight: 800;
      letter-spacing: 6px;
      text-align: center;
    }
    .now-grid { display: grid; grid-template-columns: 1fr; gap: 10px; }
    @media (min-width: 680px) { .now-grid { grid-template-columns: 1.45fr 1fr; } }
    .label-xs { font-size: 11px; font-weight: 800; letter-spacing: 0.06em; color: var(--text-muted); text-transform: uppercase; }
    .song-title { font-size: 26px; font-weight: 800; margin: 6px 0; line-height: 1.15; word-break: break-word; }
    .next-title { font-size: 19px; font-weight: 700; margin: 6px 0; word-break: break-word; }
    .chips { display: flex; gap: 8px; flex-wrap: wrap; margin-top: 6px; }
    .chip {
      background: var(--elev);
      border-radius: 6px;
      padding: 4px 8px;
      font-size: 12px;
      font-weight: 700;
      color: var(--text-sec);
    }
    .chip-cue { color: var(--cue); }
    .badge {
      display: inline-block;
      border-radius: 999px;
      padding: 4px 10px;
      font-size: 11px;
      font-weight: 900;
      letter-spacing: 0.04em;
    }
    .badge-playing { background: rgba(36,199,115,0.22); color: var(--play); }
    .badge-paused { background: rgba(245,158,36,0.24); color: var(--pause); }
    .badge-stopped { background: rgba(255,255,255,0.1); color: var(--text-sec); }
    .timers {
      display: flex;
      justify-content: space-between;
      align-items: baseline;
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      margin: 10px 0 6px;
    }
    .time-main { font-size: 28px; font-weight: 800; }
    .time-rem { font-size: 22px; font-weight: 700; color: var(--text-sec); }
    .progress-track {
      height: 8px;
      border-radius: 999px;
      background: var(--elev);
      overflow: hidden;
    }
    .progress-fill {
      height: 100%;
      width: 0%;
      background: linear-gradient(90deg, var(--cue), var(--play));
      transition: width 0.2s linear;
    }
    .transport-grid {
      display: grid;
      grid-template-columns: repeat(2, 1fr);
      gap: 10px;
    }
    @media (min-width: 680px) { .transport-grid { grid-template-columns: repeat(4, 1fr); } }
    .setlist-list { display: flex; flex-direction: column; gap: 8px; margin-top: 8px; }
    .song-row {
      width: 100%;
      text-align: left;
      background: var(--elev);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 12px 14px;
      color: var(--text);
      cursor: pointer;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      min-height: 54px;
    }
    .song-row.current { border-color: var(--play); background: rgba(36,199,115,0.14); }
    .song-row.pending { border-color: var(--warn); background: rgba(245,168,46,0.18); }
    .song-row-title { font-size: 16px; font-weight: 700; word-break: break-word; }
    .song-row-meta { font-size: 12px; color: var(--text-sec); margin-top: 2px; }
    .bus-grid { display: grid; grid-template-columns: 1fr; gap: 10px; margin-top: 8px; }
    @media (min-width: 680px) { .bus-grid { grid-template-columns: repeat(2, 1fr); } }
    .bus-card {
      background: var(--elev);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 12px;
    }
    .bus-head { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 8px; }
    .bus-name { font-size: 15px; font-weight: 800; }
    .bus-val { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 13px; color: var(--cue); font-weight: 700; }
    .bus-slider {
      width: 100%;
      height: 36px;
      accent-color: var(--cue);
      cursor: pointer;
    }
    .bus-foot { display: flex; justify-content: space-between; font-size: 11px; color: var(--text-muted); margin-top: 4px; }
    .muted-tag { color: var(--danger); font-weight: 800; }
    .feedback { font-size: 13px; color: var(--cue); min-height: 18px; margin-top: 8px; }
    .feedback.error { color: var(--danger); }
    .live-controls-area { transition: opacity 0.2s ease, filter 0.2s ease; }
    .is-offline .live-controls-area { opacity: 0.45; filter: saturate(0.55); }
    .stale-note { font-size: 12px; font-weight: 700; color: var(--warn); margin-top: 4px; }
    </style>
    </head>
    <body>

    <section id="pairView" class="pair-wrap card">
      <div class="brand" style="margin-bottom:8px;">
        <span>Secuencias — Control remoto</span>
      </div>
      <p style="color:var(--text-sec);font-size:14px;margin:0 0 12px;">
        Ingresa el código de 6 dígitos que aparece en la Mac para vincular este equipo en la red local.
      </p>
      <form id="pairForm" autocomplete="off">
        <label class="field-label" for="pairCodeInput">Código de vinculación</label>
        <input id="pairCodeInput" class="input input-code" type="text" inputmode="numeric" maxlength="10" placeholder="000 000" required>

        <label class="field-label" for="deviceNameInput">Nombre de este equipo (opcional)</label>
        <input id="deviceNameInput" class="input" type="text" maxlength="48" placeholder="Ej. iPad Dirección">

        <button id="pairSubmitBtn" class="btn btn-play" type="submit" style="width:100%;margin-top:16px;">
          Vincular equipo
        </button>
      </form>
      <div id="pairError" class="feedback error" role="alert"></div>
    </section>

    <main id="controlView" class="hidden">
      <header class="topbar">
        <div class="brand">
          <span id="connDot" class="dot"></span>
          <span>Secuencias</span>
        </div>
        <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
          <span id="connPill" class="pill">Conectado</span>
          <span id="liveModePill" class="pill hidden">MODO EN VIVO</span>
          <button id="unpairBtn" class="btn btn-small btn-danger" type="button">Desvincular</button>
        </div>
      </header>

      <div id="offlineBanner" class="banner banner-offline hidden" role="alert">
        <div class="banner-title">Conexión perdida con la Mac</div>
        <div>El audio en la Mac sigue reproduciéndose normalmente. Reintentando reconectar…</div>
        <div class="stale-note">Sin conexión: la información y los controles atenuados pueden mostrar un estado anterior.</div>
      </div>

      <div id="confirmBanner" class="banner banner-confirm hidden" role="alert">
        <div class="banner-title">Confirma el cambio de canción</div>
        <div id="confirmMessage"></div>
        <div class="confirm-actions">
          <button id="confirmSwitchBtn" class="btn btn-small" style="background:#161000;color:#fff;border-color:#161000;" type="button">Confirmar cambio</button>
          <button id="cancelSwitchBtn" class="btn btn-small" style="background:rgba(0,0,0,0.12);color:#161000;border-color:rgba(0,0,0,0.3);" type="button">Cancelar</button>
        </div>
      </div>

      <div class="live-controls-area">
      <div id="alertsContainer"></div>

      <section class="now-grid">
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:8px;">
            <span class="label-xs">Canción actual</span>
            <span id="transportBadge" class="badge badge-stopped">DETENIDA</span>
          </div>
          <div id="currentSongTitle" class="song-title">Sin canción seleccionada</div>
          <div id="currentSongMeta" class="chips"></div>
          <div class="timers">
            <span id="elapsedTime" class="time-main">00:00</span>
            <span id="remainingTime" class="time-rem">-00:00</span>
          </div>
          <div class="progress-track"><div id="progressFill" class="progress-fill"></div></div>
        </div>

        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <span class="label-xs">Siguiente</span>
            <span id="preloadLabel" class="label-xs" style="color:var(--play);"></span>
          </div>
          <div id="nextSongTitle" class="next-title">Fin del setlist</div>
          <div id="setlistNameLabel" style="font-size:13px;color:var(--text-sec);margin-top:8px;"></div>
          <div id="deviceStatusLabel" style="font-size:12px;color:var(--text-muted);margin-top:6px;"></div>
        </div>
      </section>

      <section class="card">
        <div class="label-xs" style="margin-bottom:10px;">Transporte en vivo</div>
        <div class="transport-grid">
          <button id="playBtn" class="btn btn-play" type="button">
            <span>REPRODUCIR</span>
          </button>
          <button id="pauseBtn" class="btn btn-pause" type="button">
            <span>PAUSAR</span>
          </button>
          <button id="returnBtn" class="btn" type="button">
            <span>INICIO</span>
            <span class="sub">Volver al principio</span>
          </button>
          <button id="fadeBtn" class="btn btn-fade" type="button">
            <span id="fadeBtnTitle">FADE SALIDA</span>
            <span id="fadeBtnSub" class="sub">Bajar pistas • Click sigue</span>
          </button>
        </div>
        <div id="commandFeedback" class="feedback"></div>
      </section>

      <section class="card">
        <div style="display:flex;justify-content:space-between;align-items:center;">
          <span class="label-xs">Setlist activo</span>
          <span class="label-xs">Solo selección</span>
        </div>
        <div id="setlistList" class="setlist-list"></div>
      </section>

      <section id="busVolumeSection" class="card hidden" aria-hidden="true">
        <div style="display:flex;justify-content:space-between;align-items:center;">
          <span class="label-xs">Volumen de buses</span>
          <span class="label-xs">No disponible temporalmente</span>
        </div>
        <div id="busGrid" class="bus-grid"></div>
      </section>
      </div>
    </main>

    <script>
    (function() {
      "use strict";

      const TOKEN_KEY = "secuencias_remote_token_v1";
      const NAME_KEY = "secuencias_remote_device_name_v1";
      const POLL_INTERVAL_MS = 600;
      const STATE_TIMEOUT_MS = 2000;
      const COMMAND_TIMEOUT_MS = 5000;
      const OFFLINE_THRESHOLD_MS = 3000;
      const MAX_CONCURRENT_VOLUME_REQUESTS = 3;

      let activeVolumeRequests = 0;
      let volumeDispatchQueue = [];

      let sessionToken = "";
      try { sessionToken = localStorage.getItem(TOKEN_KEY) || ""; } catch (_) {}

      let sessionEpoch = 0;
      let latestState = null;
      let pendingSwitch = null;
      let pollTimer = null;
      let watchdogTimer = null;
      let isFetchingState = false;
      let lastGoodResponseAt = 0;
      let consecutiveErrors = 0;
      let isOffline = false;

      let stateRequestSeq = 0;
      let latestAppliedStateSeq = 0;
      let latestAppliedReqSeq = 0;
      let latestAppliedServerMs = 0;

      let renderedSetlistSignature = "";
      let songRowMap = new Map();
      let renderedAlertsSignature = "";
      let busControllers = {};

      const pairView = document.getElementById("pairView");
      const controlView = document.getElementById("controlView");
      const pairForm = document.getElementById("pairForm");
      const pairCodeInput = document.getElementById("pairCodeInput");
      const deviceNameInput = document.getElementById("deviceNameInput");
      const pairError = document.getElementById("pairError");
      const pairSubmitBtn = document.getElementById("pairSubmitBtn");

      const connDot = document.getElementById("connDot");
      const connPill = document.getElementById("connPill");
      const liveModePill = document.getElementById("liveModePill");
      const offlineBanner = document.getElementById("offlineBanner");
      const confirmBanner = document.getElementById("confirmBanner");
      const confirmMessage = document.getElementById("confirmMessage");
      const confirmSwitchBtn = document.getElementById("confirmSwitchBtn");
      const cancelSwitchBtn = document.getElementById("cancelSwitchBtn");
      const alertsContainer = document.getElementById("alertsContainer");

      const transportBadge = document.getElementById("transportBadge");
      const currentSongTitle = document.getElementById("currentSongTitle");
      const currentSongMeta = document.getElementById("currentSongMeta");
      const elapsedTime = document.getElementById("elapsedTime");
      const remainingTime = document.getElementById("remainingTime");
      const progressFill = document.getElementById("progressFill");
      const preloadLabel = document.getElementById("preloadLabel");
      const nextSongTitle = document.getElementById("nextSongTitle");
      const setlistNameLabel = document.getElementById("setlistNameLabel");
      const deviceStatusLabel = document.getElementById("deviceStatusLabel");

      const playBtn = document.getElementById("playBtn");
      const pauseBtn = document.getElementById("pauseBtn");
      const returnBtn = document.getElementById("returnBtn");
      const fadeBtn = document.getElementById("fadeBtn");
      const fadeBtnTitle = document.getElementById("fadeBtnTitle");
      const fadeBtnSub = document.getElementById("fadeBtnSub");
      const commandFeedback = document.getElementById("commandFeedback");
      const setlistList = document.getElementById("setlistList");
      const busGrid = document.getElementById("busGrid");
      const unpairBtn = document.getElementById("unpairBtn");

      try {
        const savedName = localStorage.getItem(NAME_KEY);
        if (savedName) deviceNameInput.value = savedName;
      } catch (_) {}

      function makeCommandId() {
        if (window.crypto && typeof window.crypto.randomUUID === "function") {
          return window.crypto.randomUUID();
        }
        return "cmd-" + Date.now() + "-" + Math.random().toString(16).slice(2);
      }

      function formatMMSS(sec) {
        const s = Math.max(0, Math.floor(Number(sec) || 0));
        const h = Math.floor(s / 3600);
        const m = Math.floor((s % 3600) / 60);
        const r = s % 60;
        const pad = (n) => (n < 10 ? "0" + n : String(n));
        return h > 0 ? h + ":" + pad(m) + ":" + pad(r) : pad(m) + ":" + pad(r);
      }

      function formatRemaining(sec) {
        const clamped = Math.max(0, Number(sec) || 0);
        if (clamped < 0.05) return "-00:00";
        return "-" + formatMMSS(Math.ceil(clamped));
      }

      function formatGain(vol) {
        const g = Math.max(0, Math.min(1.5, Number(vol) || 0));
        const pct = Math.round(g * 100);
        if (g <= 0.0005) return pct + "% (-∞ dB)";
        const db = 20 * Math.log10(g);
        const dbText = Math.abs(db) < 0.05 ? "0.0 dB" : (db > 0 ? "+" : "") + db.toFixed(1) + " dB";
        return pct + "% (" + dbText + ")";
      }

      function setFeedback(text, isError) {
        commandFeedback.textContent = text || "";
        commandFeedback.className = isError ? "feedback error" : "feedback";
      }

      function saveToken(tok) {
        sessionToken = tok || "";
        try {
          if (sessionToken) localStorage.setItem(TOKEN_KEY, sessionToken);
          else localStorage.removeItem(TOKEN_KEY);
        } catch (_) {}
      }

      function resetClientCaches() {
        pendingSwitch = null;
        latestState = null;
        latestAppliedStateSeq = 0;
        latestAppliedReqSeq = 0;
        latestAppliedServerMs = 0;
        renderedSetlistSignature = "";
        songRowMap.clear();
        renderedAlertsSignature = "";
        activeVolumeRequests = 0;
        volumeDispatchQueue = [];
        Object.keys(busControllers).forEach((id) => {
          const ctrl = busControllers[id];
          if (ctrl && ctrl.coalesceTimer) clearTimeout(ctrl.coalesceTimer);
        });
        busControllers = {};
      }

      function showPairScreen(message) {
        sessionEpoch += 1;
        stopPolling();
        resetClientCaches();
        saveToken("");
        setOffline(false);
        controlView.classList.add("hidden");
        pairView.classList.remove("hidden");
        pairError.textContent = message || "";
        pairCodeInput.value = "";
      }

      function showControlScreen() {
        sessionEpoch += 1;
        resetClientCaches();
        consecutiveErrors = 0;
        lastGoodResponseAt = Date.now();
        pairView.classList.add("hidden");
        controlView.classList.remove("hidden");
        setOffline(false);
        startPolling();
      }

      function setOffline(offline) {
        isOffline = Boolean(offline);
        if (isOffline) {
          connDot.className = "dot offline";
          connPill.textContent = "Sin conexión";
          offlineBanner.classList.remove("hidden");
          controlView.classList.add("is-offline");
        } else {
          connDot.className = "dot";
          connPill.textContent = "Conectado";
          offlineBanner.classList.add("hidden");
          controlView.classList.remove("is-offline");
        }
      }

      function markGoodResponse() {
        lastGoodResponseAt = Date.now();
        consecutiveErrors = 0;
        setOffline(false);
      }

      function checkOfflineWatchdog() {
        if (!sessionToken) return;
        if (lastGoodResponseAt > 0 && (Date.now() - lastGoodResponseAt) >= OFFLINE_THRESHOLD_MS) {
          setOffline(true);
        }
      }

      function applyStateIfFresh(state, reqSeq, epoch) {
        if (!state || epoch !== sessionEpoch) return false;
        const seq = typeof state.stateSequence === "number" ? state.stateSequence : 0;
        const serverMs = state.serverTime ? Date.parse(state.serverTime) : NaN;

        if (seq > 0) {
          if (seq < latestAppliedStateSeq) {
            return false;
          }
          latestAppliedStateSeq = seq;
        } else {
          if (reqSeq < latestAppliedReqSeq) {
            return false;
          }
          if (!Number.isNaN(serverMs) && latestAppliedServerMs > 0 && serverMs < latestAppliedServerMs) {
            return false;
          }
        }

        if (reqSeq > latestAppliedReqSeq) {
          latestAppliedReqSeq = reqSeq;
        }
        if (!Number.isNaN(serverMs) && serverMs > latestAppliedServerMs) {
          latestAppliedServerMs = serverMs;
        }

        latestState = state;
        pendingSwitch = state.pendingSongSwitch || null;
        renderState(state);
        return true;
      }

      async function apiFetch(path, options, timeoutMs) {
        const opts = Object.assign({ cache: "no-store" }, options || {});
        opts.headers = Object.assign({}, (options && options.headers) || {});
        if (sessionToken) {
          opts.headers["Authorization"] = "Bearer " + sessionToken;
        }
        const controller = (typeof AbortController !== "undefined") ? new AbortController() : null;
        let timeoutId = null;
        if (controller && timeoutMs > 0) {
          opts.signal = controller.signal;
          timeoutId = setTimeout(() => { controller.abort(); }, timeoutMs);
        }
        try {
          const res = await fetch(path, opts);
          let json = null;
          try { json = await res.json(); } catch (_) {}
          return { ok: res.ok, status: res.status, data: json };
        } finally {
          if (timeoutId !== null) clearTimeout(timeoutId);
        }
      }

      async function fetchState() {
        if (!sessionToken || isFetchingState) return;
        isFetchingState = true;
        const epoch = sessionEpoch;
        const reqSeq = ++stateRequestSeq;
        try {
          const res = await apiFetch("/api/state", { method: "GET" }, STATE_TIMEOUT_MS);
          if (epoch !== sessionEpoch) return;
          if (res.status === 401) {
            showPairScreen((res.data && res.data.message) || "Sesión revocada o vencida. Vincula este equipo nuevamente.");
            return;
          }
          if (!res.ok || !res.data) {
            consecutiveErrors += 1;
            if (consecutiveErrors >= 2 || (Date.now() - lastGoodResponseAt) >= OFFLINE_THRESHOLD_MS) {
              setOffline(true);
            }
            return;
          }
          markGoodResponse();
          applyStateIfFresh(res.data, reqSeq, epoch);
        } catch (_) {
          if (epoch !== sessionEpoch) return;
          consecutiveErrors += 1;
          if (consecutiveErrors >= 2 || (Date.now() - lastGoodResponseAt) >= OFFLINE_THRESHOLD_MS) {
            setOffline(true);
          }
        } finally {
          isFetchingState = false;
        }
      }

      async function sendCommand(payload, options) {
        if (!sessionToken) return null;
        const opts = options || {};
        const epoch = sessionEpoch;
        const commandId = makeCommandId();
        const bodyJSON = JSON.stringify(Object.assign({ commandId: commandId }, payload));

        for (let attempt = 1; attempt <= 2; attempt += 1) {
          if (epoch !== sessionEpoch || !sessionToken) return null;
          const reqSeq = ++stateRequestSeq;
          try {
            const res = await apiFetch(
              "/api/command",
              {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: bodyJSON
              },
              COMMAND_TIMEOUT_MS
            );
            if (epoch !== sessionEpoch) return null;
            if (res.status === 401) {
              showPairScreen((res.data && res.data.message) || "Sesión revocada. Ingresa el código nuevamente.");
              return null;
            }
            if (!res.ok || !res.data) {
              const msg = (res.data && res.data.message) || "No se pudo ejecutar la orden.";
              setFeedback(msg, true);
              return null;
            }
            markGoodResponse();
            if (res.data.state) {
              applyStateIfFresh(res.data.state, reqSeq, epoch);
            }
            if (res.data.status === "confirmation_required") {
              pendingSwitch = res.data.pendingSongSwitch || null;
              renderPendingSwitch();
              setFeedback(res.data.message || "Confirma el cambio de canción.", false);
            } else if (res.data.status === "rejected") {
              setFeedback(res.data.message || "Orden rechazada.", true);
            } else if (!opts.silentSuccess) {
              setFeedback(res.data.message || "", false);
            }
            return res.data;
          } catch (_) {
            if (epoch !== sessionEpoch) return null;
            checkOfflineWatchdog();
            const canRetry = attempt === 1 && (typeof opts.shouldRetry !== "function" || opts.shouldRetry());
            if (canRetry) {
              if (!opts.silentRetry) {
                setFeedback("Sin respuesta de la Mac. Reintentando una vez…", false);
              }
              continue;
            }
            setOffline(true);
            setFeedback("La orden no obtuvo respuesta tras reintentar. Verifica la conexión con la Mac.", true);
            return null;
          }
        }
        return null;
      }

      function renderPendingSwitch() {
        if (!pendingSwitch) {
          confirmBanner.classList.add("hidden");
          return;
        }
        confirmMessage.textContent = "Pulsa «Confirmar cambio» para detener la canción actual y cargar «" + pendingSwitch.songTitle + "».";
        confirmBanner.classList.remove("hidden");
      }

      function getBusController(busId) {
        if (!busControllers[busId]) {
          busControllers[busId] = {
            isDragging: false,
            inFlight: false,
            pendingValue: null,
            lastConfirmedValue: null,
            coalesceTimer: null,
            holdUntilMs: 0
          };
        }
        return busControllers[busId];
      }

      function scheduleVolumeQueueDrain(busId) {
        if (!volumeDispatchQueue.includes(busId)) {
          volumeDispatchQueue.push(busId);
        }
        pumpVolumeDispatchQueue();
      }

      function pumpVolumeDispatchQueue() {
        while (activeVolumeRequests < MAX_CONCURRENT_VOLUME_REQUESTS && volumeDispatchQueue.length > 0) {
          const nextBusId = volumeDispatchQueue.shift();
          const ctrl = getBusController(nextBusId);
          if (ctrl.inFlight || ctrl.pendingValue === null) continue;
          drainBusVolumeQueue(nextBusId);
        }
      }

      function enqueueBusVolume(busId, rawValue, immediate) {
        const clamped = Math.max(0, Math.min(2.0, Number(rawValue) || 0));
        const ctrl = getBusController(busId);
        ctrl.pendingValue = clamped;
        ctrl.holdUntilMs = Date.now() + 500;

        if (ctrl.coalesceTimer) {
          clearTimeout(ctrl.coalesceTimer);
          ctrl.coalesceTimer = null;
        }

        if (ctrl.inFlight) {
          return;
        }

        if (!immediate && ctrl.isDragging) {
          ctrl.coalesceTimer = setTimeout(() => {
            ctrl.coalesceTimer = null;
            scheduleVolumeQueueDrain(busId);
          }, 40);
          return;
        }

        scheduleVolumeQueueDrain(busId);
      }

      async function drainBusVolumeQueue(busId) {
        const ctrl = getBusController(busId);
        if (ctrl.inFlight || !sessionToken) return;
        if (activeVolumeRequests >= MAX_CONCURRENT_VOLUME_REQUESTS) {
          if (!volumeDispatchQueue.includes(busId)) {
            volumeDispatchQueue.push(busId);
          }
          return;
        }
        const epoch = sessionEpoch;
        ctrl.inFlight = true;
        activeVolumeRequests += 1;
        try {
          while (ctrl.pendingValue !== null && epoch === sessionEpoch && sessionToken) {
            const valueToSend = ctrl.pendingValue;
            ctrl.pendingValue = null;
            const res = await sendCommand(
              { action: "setBusVolume", busId: busId, volume: valueToSend },
              {
                silentSuccess: true,
                silentRetry: true,
                shouldRetry: () => ctrl.pendingValue === null && epoch === sessionEpoch
              }
            );
            if (epoch !== sessionEpoch) return;
            if (res && res.status === "ok") {
              ctrl.lastConfirmedValue = valueToSend;
            } else if (ctrl.pendingValue === null) {
              // No encolar ni reintentar valores viejos al recuperar conexión.
              break;
            }
          }
        } finally {
          ctrl.inFlight = false;
          activeVolumeRequests = Math.max(0, activeVolumeRequests - 1);
          if (!ctrl.isDragging && ctrl.pendingValue === null) {
            ctrl.holdUntilMs = Date.now() + 300;
          }
          pumpVolumeDispatchQueue();
        }
      }

      function renderSetlistInPlace(items) {
        if (items.length === 0) {
          if (renderedSetlistSignature !== "__EMPTY__") {
            setlistList.replaceChildren();
            songRowMap.clear();
            const empty = document.createElement("div");
            empty.style.color = "var(--text-muted)";
            empty.style.fontSize = "14px";
            empty.textContent = "El setlist actual está vacío.";
            setlistList.appendChild(empty);
            renderedSetlistSignature = "__EMPTY__";
          }
          return;
        }

        const signature = items.map((it) => it.id).join("|");
        if (signature !== renderedSetlistSignature) {
          setlistList.replaceChildren();
          songRowMap.clear();
          items.forEach((item) => {
            const row = document.createElement("button");
            row.type = "button";
            row.className = "song-row";
            row.dataset.itemId = item.id;

            const left = document.createElement("div");
            const titleEl = document.createElement("div");
            titleEl.className = "song-row-title";
            const metaEl = document.createElement("div");
            metaEl.className = "song-row-meta";
            left.appendChild(titleEl);
            left.appendChild(metaEl);

            const badgeEl = document.createElement("span");
            badgeEl.className = "label-xs";

            row.appendChild(left);
            row.appendChild(badgeEl);
            row.addEventListener("click", () => {
              const token = (pendingSwitch && pendingSwitch.itemID === item.id) ? pendingSwitch.confirmationToken : null;
              const cmd = { action: "selectSong", itemId: item.id };
              if (token) cmd.confirmationToken = token;
              sendCommand(cmd);
            });
            setlistList.appendChild(row);
            songRowMap.set(item.id, { row: row, titleEl: titleEl, metaEl: metaEl, badgeEl: badgeEl });
          });
          renderedSetlistSignature = signature;
        }

        items.forEach((item, idx) => {
          const entry = songRowMap.get(item.id);
          if (!entry) return;
          const isPending = Boolean(pendingSwitch && pendingSwitch.itemID === item.id);
          const nextClass = "song-row" + (item.isCurrent ? " current" : "") + (isPending ? " pending" : "");
          if (entry.row.className !== nextClass) entry.row.className = nextClass;

          const titleText = (idx + 1) + ". " + item.title;
          if (entry.titleEl.textContent !== titleText) entry.titleEl.textContent = titleText;

          const parts = [];
          if (item.musicalKey) parts.push("Tono " + item.musicalKey);
          if (typeof item.tempoBPM === "number") parts.push(Math.round(item.tempoBPM) + " BPM");
          parts.push(item.timeSignature);
          parts.push(formatMMSS(item.durationSeconds));
          const metaText = parts.join(" • ");
          if (entry.metaEl.textContent !== metaText) entry.metaEl.textContent = metaText;

          let badgeText = "";
          let badgeColor = "";
          if (isPending) {
            badgeText = "CONFIRMAR";
            badgeColor = "var(--warn)";
          } else if (item.isCurrent) {
            badgeText = "ACTUAL";
            badgeColor = "var(--play)";
          } else if (item.isNext) {
            badgeText = "SIGUIENTE";
            badgeColor = "var(--cue)";
          }
          if (entry.badgeEl.textContent !== badgeText) entry.badgeEl.textContent = badgeText;
          if (entry.badgeEl.style.color !== badgeColor) entry.badgeEl.style.color = badgeColor;
        });
      }

      function renderState(s) {
        if (s.isLiveModeActive) liveModePill.classList.remove("hidden");
        else liveModePill.classList.add("hidden");

        renderPendingSwitch();

        // Alertas operativas (solo lectura, sin reconstruir si no cambian)
        const alerts = s.alerts || [];
        const alertsSig = alerts.map((a) => (a.severity || "") + "|" + (a.title || "") + "|" + (a.message || "")).join("\\n");
        if (alertsSig !== renderedAlertsSignature) {
          alertsContainer.replaceChildren();
          alerts.forEach((al) => {
            const box = document.createElement("div");
            box.className = "banner banner-alert" + (al.severity === "critical" ? " critical" : "");
            const titleEl = document.createElement("div");
            titleEl.className = "banner-title";
            titleEl.textContent = al.title || "Aviso";
            const msgEl = document.createElement("div");
            msgEl.textContent = al.message || "";
            box.appendChild(titleEl);
            box.appendChild(msgEl);
            alertsContainer.appendChild(box);
          });
          renderedAlertsSignature = alertsSig;
        }

        // Estado de transporte
        if (s.transportState === "playing") {
          transportBadge.textContent = "REPRODUCIENDO";
          transportBadge.className = "badge badge-playing";
        } else if (s.transportState === "paused" || s.transportState === "pausing") {
          transportBadge.textContent = "EN PAUSA";
          transportBadge.className = "badge badge-paused";
        } else {
          transportBadge.textContent = "DETENIDA";
          transportBadge.className = "badge badge-stopped";
        }

        currentSongTitle.textContent = s.currentSongTitle || "Ninguna canción seleccionada";

        currentSongMeta.replaceChildren();
        const addChip = (txt, isCue) => {
          const el = document.createElement("span");
          el.className = isCue ? "chip chip-cue" : "chip";
          el.textContent = txt;
          currentSongMeta.appendChild(el);
        };
        if (s.currentSongKey) addChip("Tono " + s.currentSongKey, true);
        if (typeof s.currentSongTempoBPM === "number") addChip(Math.round(s.currentSongTempoBPM) + " BPM", false);
        if (s.currentSongTimeSignature) addChip(s.currentSongTimeSignature, false);

        elapsedTime.textContent = formatMMSS(s.elapsedSeconds);
        remainingTime.textContent = formatRemaining(s.remainingSeconds);
        const pct = s.durationSeconds > 0 ? Math.max(0, Math.min(100, (s.elapsedSeconds / s.durationSeconds) * 100)) : 0;
        progressFill.style.width = pct.toFixed(2) + "%";

        nextSongTitle.textContent = s.nextSongTitle || "Fin del setlist";
        preloadLabel.textContent = s.nextSongTitle ? (s.isNextSongPreloaded ? "PRECARGADA" : "PRECARGANDO…") : "";
        setlistNameLabel.textContent = s.activeSetlistName ? "Setlist: " + s.activeSetlistName : "Sin setlist activo";
        deviceStatusLabel.textContent = s.deviceName
          ? "Interfaz: " + s.deviceName + (s.deviceConnected ? " (conectada)" : " (desconectada)")
          : "Sin interfaz de audio seleccionada";

        const hasSong = Boolean(s.currentItemID);
        playBtn.disabled = !hasSong || s.isBusyLoadingSong;
        pauseBtn.disabled = !hasSong || s.isBusyLoadingSong;
        returnBtn.disabled = !hasSong || s.isBusyLoadingSong;
        fadeBtn.disabled = !hasSong || s.isBusyLoadingSong;

        if (s.isMusicalFaded) {
          fadeBtn.classList.add("active");
          fadeBtnTitle.textContent = "RESTAURAR PISTAS";
          fadeBtnSub.textContent = "Subir pistas musicales";
        } else {
          fadeBtn.classList.remove("active");
          fadeBtnTitle.textContent = "FADE SALIDA";
          fadeBtnSub.textContent = "Bajar pistas • Click sigue";
        }

        // Lista de canciones del setlist (actualizada en sitio sin destruir filas)
        renderSetlistInPlace(s.setlistItems || []);

        // Buses (envío serializado uno por uno por bus, conservando el último valor y sin saltos al soltar)
        const buses = s.buses || [];
        if (busGrid.childElementCount !== buses.length) {
          busGrid.replaceChildren();
          buses.forEach((b) => {
            const ctrl = getBusController(b.busID);
            const card = document.createElement("div");
            card.className = "bus-card";
            card.dataset.busId = b.busID;

            const head = document.createElement("div");
            head.className = "bus-head";
            const nameEl = document.createElement("span");
            nameEl.className = "bus-name";
            nameEl.textContent = b.displayName;
            const valEl = document.createElement("span");
            valEl.className = "bus-val";
            valEl.textContent = formatGain(b.volume);
            head.appendChild(nameEl);
            head.appendChild(valEl);

            const slider = document.createElement("input");
            slider.type = "range";
            slider.className = "bus-slider";
            slider.min = "0";
            slider.max = "1.5";
            slider.step = "0.01";
            slider.value = String(b.volume);
            slider.setAttribute("aria-label", "Volumen de " + b.displayName);

            const foot = document.createElement("div");
            foot.className = "bus-foot";
            const outEl = document.createElement("span");
            outEl.className = "bus-out";
            outEl.textContent = b.outputLabel;
            const muteEl = document.createElement("span");
            muteEl.className = "muted-tag";
            muteEl.textContent = b.isMuted ? "SILENCIADO EN MAC" : "";
            foot.appendChild(outEl);
            foot.appendChild(muteEl);

            const startDrag = () => {
              ctrl.isDragging = true;
              ctrl.holdUntilMs = Date.now() + 1000;
            };
            const finishDrag = () => {
              ctrl.isDragging = false;
              const v = parseFloat(slider.value);
              valEl.textContent = formatGain(v);
              if (ctrl.inFlight || ctrl.pendingValue !== null || ctrl.lastConfirmedValue === null || Math.abs(v - ctrl.lastConfirmedValue) >= 0.0005) {
                enqueueBusVolume(b.busID, v, true);
              }
            };

            slider.addEventListener("pointerdown", startDrag);
            slider.addEventListener("pointerup", finishDrag);
            slider.addEventListener("pointercancel", finishDrag);
            slider.addEventListener("input", () => {
              const v = parseFloat(slider.value);
              valEl.textContent = formatGain(v);
              enqueueBusVolume(b.busID, v, !ctrl.isDragging);
            });
            slider.addEventListener("change", finishDrag);

            card.appendChild(head);
            card.appendChild(slider);
            card.appendChild(foot);
            busGrid.appendChild(card);
          });
        } else {
          const nowMs = Date.now();
          buses.forEach((b) => {
            const card = busGrid.querySelector('[data-bus-id="' + b.busID + '"]');
            if (!card) return;
            const ctrl = getBusController(b.busID);
            const slider = card.querySelector(".bus-slider");
            const valEl = card.querySelector(".bus-val");
            const outEl = card.querySelector(".bus-out");
            const muteEl = card.querySelector(".muted-tag");
            if (outEl) outEl.textContent = b.outputLabel;
            if (muteEl) muteEl.textContent = b.isMuted ? "SILENCIADO EN MAC" : "";
            const isProtected = ctrl.isDragging || ctrl.inFlight || ctrl.pendingValue !== null || nowMs < ctrl.holdUntilMs;
            if (!isProtected && slider && valEl) {
              slider.value = String(b.volume);
              valEl.textContent = formatGain(b.volume);
              ctrl.lastConfirmedValue = b.volume;
            }
          });
        }
      }

      async function pollLoop() {
        const epoch = sessionEpoch;
        if (!sessionToken) return;
        await fetchState();
        if (epoch === sessionEpoch && sessionToken) {
          pollTimer = setTimeout(pollLoop, POLL_INTERVAL_MS);
        }
      }

      function startPolling() {
        stopPolling();
        watchdogTimer = setInterval(checkOfflineWatchdog, 500);
        pollLoop();
      }

      function stopPolling() {
        if (pollTimer) {
          clearTimeout(pollTimer);
          pollTimer = null;
        }
        if (watchdogTimer) {
          clearInterval(watchdogTimer);
          watchdogTimer = null;
        }
      }

      pairForm.addEventListener("submit", async (e) => {
        e.preventDefault();
        pairError.textContent = "";
        const code = pairCodeInput.value.replace(/\\s+/g, "");
        const deviceName = deviceNameInput.value.trim();
        if (!code) {
          pairError.textContent = "Ingresa el código mostrado en la Mac.";
          return;
        }
        try {
          if (deviceName) localStorage.setItem(NAME_KEY, deviceName);
        } catch (_) {}

        pairSubmitBtn.disabled = true;
        try {
          const res = await apiFetch(
            "/api/pair",
            {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ code: code, deviceName: deviceName })
            },
            COMMAND_TIMEOUT_MS
          );
          const data = res.data;
          if (!res.ok || !data || !data.token) {
            pairError.textContent = (data && data.message) || "No se pudo vincular este equipo.";
            return;
          }
          saveToken(data.token);
          showControlScreen();
        } catch (_) {
          pairError.textContent = "No se pudo conectar con la Mac. Verifica que ambos equipos estén en la misma red Wi-Fi.";
        } finally {
          pairSubmitBtn.disabled = false;
        }
      });

      playBtn.addEventListener("click", () => {
        sendCommand({ action: "play" });
      });

      pauseBtn.addEventListener("click", () => {
        sendCommand({ action: "pause" });
      });

      returnBtn.addEventListener("click", () => {
        sendCommand({ action: "returnToStart" });
      });

      fadeBtn.addEventListener("click", () => {
        const currentlyFaded = Boolean(latestState && latestState.isMusicalFaded);
        sendCommand({ action: "setMusicalFade", active: !currentlyFaded });
      });

      confirmSwitchBtn.addEventListener("click", () => {
        if (!pendingSwitch) return;
        sendCommand({
          action: "selectSong",
          itemId: pendingSwitch.itemID,
          confirmationToken: pendingSwitch.confirmationToken
        });
      });

      cancelSwitchBtn.addEventListener("click", () => {
        pendingSwitch = null;
        renderPendingSwitch();
        sendCommand({ action: "cancelSongSwitch" });
      });

      unpairBtn.addEventListener("click", async () => {
        try { await apiFetch("/api/unpair", { method: "POST" }, 3000); } catch (_) {}
        showPairScreen("Equipo desvinculado.");
      });

      if (sessionToken) {
        showControlScreen();
      } else {
        showPairScreen("");
      }
    })();
    </script>
    </body>
    </html>
    """
}
