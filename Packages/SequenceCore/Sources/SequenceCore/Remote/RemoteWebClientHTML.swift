import Foundation

/// Página web autónoma servida en `GET /` para iPad o teléfono en red local (R6 / Entrega 3B Parte 2).
/// - 100 % sin internet: cero fuentes, scripts, estilos o recursos externos.
/// - Textos completamente en español, botones grandes de alto contraste y consola táctil por pista + maestro.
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
      --surface-dark: #131720;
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
    body { padding: 12px; max-width: 1080px; margin: 0 auto; }
    @media (min-width: 680px) { body { padding: 16px; } }
    .hidden { display: none !important; }
    .card {
      background: var(--panel);
      border: 1px solid var(--border);
      border-radius: 14px;
      padding: 13px;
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
      min-height: 56px;
      padding: 12px 14px;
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
    .song-title { font-size: 25px; font-weight: 800; margin: 6px 0; line-height: 1.15; word-break: break-word; }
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

    /* Consola vertical táctil por instrumento + Maestro fijo al final */
    .mixer-header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      gap: 8px;
      flex-wrap: wrap;
      margin-bottom: 10px;
    }
    .mixer-hint {
      font-size: 11px;
      color: var(--text-muted);
      font-weight: 600;
    }
    .mixer-console {
      display: flex;
      align-items: stretch;
      gap: 8px;
    }
    .mixer-tracks-scroll {
      flex: 1 1 auto;
      min-width: 0;
      overflow-x: auto;
      overflow-y: hidden;
      -webkit-overflow-scrolling: touch;
      overscroll-behavior-x: contain;
      touch-action: pan-x pan-y;
      padding-bottom: 8px;
      scrollbar-color: rgba(255,255,255,0.28) rgba(255,255,255,0.06);
    }
    .mixer-tracks-row {
      display: flex;
      flex-direction: row;
      align-items: stretch;
      gap: 8px;
      width: max-content;
      min-width: 100%;
    }
    .mixer-empty {
      color: var(--text-muted);
      font-size: 14px;
      padding: 20px 8px;
      width: 100%;
    }
    .mixer-master-dock {
      flex: 0 0 auto;
      padding-left: 8px;
      border-left: 1px solid var(--border-strong);
      display: flex;
      align-items: stretch;
      padding-bottom: 8px;
    }
    .channel-strip {
      width: 78px;
      flex: 0 0 auto;
      background: var(--elev);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 8px 6px 6px;
      display: flex;
      flex-direction: column;
      align-items: stretch;
      gap: 7px;
      user-select: none;
      -webkit-user-select: none;
    }
    .channel-strip.master-strip {
      width: 82px;
      border-color: rgba(36,199,115,0.45);
      background: linear-gradient(180deg, rgba(36,199,115,0.09) 0%, var(--elev) 40%);
    }
    @media (min-width: 680px) {
      .channel-strip { width: 84px; }
      .channel-strip.master-strip { width: 88px; }
    }
    .ch-db {
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 11px;
      font-weight: 700;
      color: var(--text-sec);
      text-align: center;
      line-height: 1.1;
      height: 16px;
      white-space: nowrap;
    }
    .channel-strip.is-dragging .ch-db {
      color: var(--cue);
      font-weight: 800;
    }
    .channel-strip.is-muted .ch-db {
      color: var(--text-muted);
    }
    .fader-box {
      position: relative;
      height: 184px;
      display: flex;
      align-items: stretch;
      justify-content: center;
      gap: 2px;
    }
    @media (min-width: 680px) { .fader-box { height: 200px; } }
    .fader-scale {
      position: relative;
      width: 18px;
      flex: 0 0 18px;
      pointer-events: none;
    }
    .fader-tick {
      position: absolute;
      right: 1px;
      transform: translateY(-50%);
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 8.5px;
      font-weight: 700;
      color: var(--text-muted);
      line-height: 1;
    }
    .fader-tick.unity {
      color: var(--text-sec);
    }
    .fader-rail {
      position: relative;
      flex: 1 1 auto;
      min-width: 44px;
      border-radius: 10px;
      background: var(--surface-dark);
      border: 1px solid rgba(255,255,255,0.08);
      touch-action: pan-x;
      cursor: ns-resize;
      outline: none;
    }
    .master-strip .fader-rail {
      touch-action: none;
    }
    .fader-rail:focus-visible {
      border-color: var(--cue);
      box-shadow: 0 0 0 2px rgba(51,194,235,0.35);
    }
    .fader-rail.is-disabled {
      opacity: 0.4;
      pointer-events: none;
    }
    .fader-groove {
      position: absolute;
      left: 50%;
      top: 15px;
      bottom: 15px;
      width: 6px;
      transform: translateX(-50%);
      border-radius: 999px;
      background: rgba(255,255,255,0.12);
      pointer-events: none;
    }
    .fader-unity-line {
      position: absolute;
      left: 6px;
      right: 6px;
      height: 1px;
      background: rgba(255,255,255,0.28);
      pointer-events: none;
    }
    .fader-fill {
      position: absolute;
      left: 50%;
      bottom: 15px;
      width: 6px;
      transform: translateX(-50%);
      border-radius: 999px;
      background: var(--ch-color, var(--cue));
      pointer-events: none;
    }
    .channel-strip.is-muted .fader-fill {
      background: rgba(255,255,255,0.24);
    }
    .fader-thumb {
      position: absolute;
      left: 50%;
      width: 42px;
      height: 30px;
      transform: translate(-50%, -50%);
      border-radius: 8px;
      background: linear-gradient(180deg, #4b5568 0%, #2d3544 50%, #3b4456 100%);
      border: 1px solid rgba(255,255,255,0.36);
      box-shadow: 0 3px 8px rgba(0,0,0,0.55);
      pointer-events: none;
      display: flex;
      align-items: center;
      justify-content: center;
    }
    .fader-thumb::after {
      content: "";
      width: 24px;
      height: 2.5px;
      border-radius: 2px;
      background: var(--ch-color, #ffffff);
      box-shadow: 0 0 4px rgba(0,0,0,0.6);
    }
    .channel-strip.is-dragging .fader-thumb {
      border-color: var(--cue);
      box-shadow: 0 0 0 2px rgba(51,194,235,0.38), 0 4px 10px rgba(0,0,0,0.65);
    }
    .channel-strip.is-muted .fader-thumb::after {
      background: rgba(255,255,255,0.45);
    }
    .ch-mute-btn {
      appearance: none;
      width: 100%;
      min-height: 44px;
      border-radius: 9px;
      border: 1px solid var(--border-strong);
      background: var(--surface-dark);
      color: var(--text-sec);
      font-size: 14px;
      font-weight: 900;
      letter-spacing: 0.04em;
      cursor: pointer;
      touch-action: pan-x pan-y;
    }
    .ch-mute-btn:active { transform: scale(0.97); }
    .ch-mute-btn.is-muted {
      background: var(--danger);
      border-color: var(--danger);
      color: #ffffff;
    }
    .ch-master-slot {
      min-height: 44px;
      border-radius: 9px;
      border: 1px solid rgba(36,199,115,0.32);
      background: rgba(36,199,115,0.12);
      color: var(--play);
      font-size: 10px;
      font-weight: 900;
      letter-spacing: 0.05em;
      display: flex;
      align-items: center;
      justify-content: center;
      text-align: center;
      padding: 4px;
    }
    .ch-footer {
      border-radius: 8px;
      padding: 6px 4px;
      min-height: 50px;
      background: var(--ch-color, #758599);
      display: flex;
      flex-direction: column;
      align-items: center;
      justify-content: center;
      gap: 2px;
      text-align: center;
      transition: opacity 0.15s ease;
    }
    .channel-strip.is-muted .ch-footer {
      opacity: 0.45;
    }
    .ch-name {
      font-size: 11px;
      font-weight: 800;
      color: #ffffff;
      line-height: 1.15;
      max-width: 100%;
      overflow: hidden;
      text-overflow: ellipsis;
      display: -webkit-box;
      -webkit-line-clamp: 2;
      -webkit-box-orient: vertical;
      word-break: break-word;
      text-shadow: 0 1px 2px rgba(0,0,0,0.45);
    }
    .ch-cat {
      font-size: 9px;
      font-weight: 700;
      color: rgba(255,255,255,0.92);
      background: rgba(0,0,0,0.24);
      border-radius: 4px;
      padding: 1px 5px;
      max-width: 100%;
      overflow: hidden;
      text-overflow: ellipsis;
      white-space: nowrap;
    }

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

      <section id="mixerSection" class="card">
        <div class="mixer-header">
          <div style="display:flex;align-items:center;gap:8px;">
            <span class="label-xs">Consola por pista</span>
            <span id="mixerTrackCount" class="label-xs" style="color:var(--text-sec);">0 pistas</span>
          </div>
          <span class="mixer-hint">Desliza horizontal para ver pistas • Arrastra vertical en el fader</span>
        </div>
        <div class="mixer-console">
          <div id="mixerTracksScroll" class="mixer-tracks-scroll">
            <div id="mixerTracksRow" class="mixer-tracks-row"></div>
          </div>
          <div id="mixerMasterDock" class="mixer-master-dock"></div>
        </div>
      </section>

      <section class="card">
        <div style="display:flex;justify-content:space-between;align-items:center;">
          <span class="label-xs">Setlist activo</span>
          <span class="label-xs">Solo selección</span>
        </div>
        <div id="setlistList" class="setlist-list"></div>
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
      const MAX_LINEAR_GAIN = Math.pow(10, 6 / 20);
      const FADER_CAP_PX = 30;
      const MASTER_KEY = "__master__";

      const CATEGORY_META = {
        click:      { label: "Click",      color: "#29bdeb" },
        guide:      { label: "Guía",       color: "#3d94f5" },
        drums:      { label: "Batería",    color: "#e65c47" },
        percussion: { label: "Percusión",  color: "#eb803d" },
        loops:      { label: "Loops",      color: "#b861d6" },
        bass:       { label: "Bajo",       color: "#945ceb" },
        piano:      { label: "Piano",      color: "#29bd80" },
        keys:       { label: "Teclas",     color: "#24ad99" },
        guitars:    { label: "Guitarras",  color: "#e6ad2e" },
        strings:    { label: "Cuerdas",    color: "#70ad52" },
        brass:      { label: "Metales",    color: "#d68f42" },
        pads:       { label: "Pads",       color: "#42a8bd" },
        vocals:     { label: "Voces",      color: "#e05794" },
        effects:    { label: "Efectos",    color: "#758adb" },
        other:      { label: "Otros",      color: "#758599" }
      };

      const SCALE_TICKS = [
        { label: "+6",  pos: 1.00, unity: false },
        { label: "0",   pos: 0.80, unity: true  },
        { label: "-12", pos: 0.56, unity: false },
        { label: "-24", pos: 0.34, unity: false },
        { label: "-48", pos: 0.12, unity: false }
      ];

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
      let renderedTracksSongId = null;
      let renderedTracksSignature = "";
      let trackDomMap = new Map();
      let faderControllers = {};
      let muteControllers = {};
      let masterDom = null;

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
      const mixerTrackCount = document.getElementById("mixerTrackCount");
      const mixerTracksScroll = document.getElementById("mixerTracksScroll");
      const mixerTracksRow = document.getElementById("mixerTracksRow");
      const mixerMasterDock = document.getElementById("mixerMasterDock");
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

      function clampLinearGain(val) {
        const n = Number(val);
        if (!Number.isFinite(n) || n <= 0) return 0;
        return Math.min(MAX_LINEAR_GAIN, n);
      }

      function linearToFaderPos(linear) {
        const g = clampLinearGain(linear);
        if (g <= 0.0001) return 0;
        const db = 20 * Math.log10(g);
        if (db >= 6.0) return 1.0;
        if (db >= 0.0) return 0.80 + (db / 6.0) * 0.20;
        if (db >= -12.0) return 0.56 + ((db + 12.0) / 12.0) * 0.24;
        if (db >= -24.0) return 0.34 + ((db + 24.0) / 12.0) * 0.22;
        if (db >= -48.0) return 0.12 + ((db + 48.0) / 24.0) * 0.22;
        if (db >= -72.0) return Math.max(0, ((db + 72.0) / 24.0) * 0.12);
        return 0;
      }

      function faderPosToLinear(pos) {
        const t = Math.max(0, Math.min(1, Number(pos) || 0));
        if (t <= 0.004) return 0;
        let db;
        if (t >= 0.80) db = ((t - 0.80) / 0.20) * 6.0;
        else if (t >= 0.56) db = -12.0 + ((t - 0.56) / 0.24) * 12.0;
        else if (t >= 0.34) db = -24.0 + ((t - 0.34) / 0.22) * 12.0;
        else if (t >= 0.12) db = -48.0 + ((t - 0.12) / 0.22) * 24.0;
        else db = -72.0 + (t / 0.12) * 24.0;
        return clampLinearGain(Math.pow(10, db / 20));
      }

      function formatDecibels(linear) {
        const g = clampLinearGain(linear);
        if (g <= 0.0005) return "-∞ dB";
        const db = 20 * Math.log10(g);
        if (Math.abs(db) < 0.05) return "0.0 dB";
        return (db > 0 ? "+" : "") + db.toFixed(1) + " dB";
      }

      function categoryStyle(track) {
        if (track.isCueTrack) {
          return { label: "Guía • Indic.", color: "#33c2eb" };
        }
        return CATEGORY_META[track.category] || CATEGORY_META.other;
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

      function clearAllFaderTimers() {
        Object.keys(faderControllers).forEach((key) => {
          const ctrl = faderControllers[key];
          if (ctrl && ctrl.coalesceTimer) {
            clearTimeout(ctrl.coalesceTimer);
            ctrl.coalesceTimer = null;
          }
        });
      }

      function resetSongMixerQueues() {
        clearAllFaderTimers();
        volumeDispatchQueue = [];
        Object.keys(faderControllers).forEach((key) => {
          const ctrl = faderControllers[key];
          if (!ctrl) return;
          ctrl.isDragging = false;
          ctrl.pendingValue = null;
          ctrl.pendingSongId = null;
          ctrl.holdUntilMs = 0;
        });
        Object.keys(muteControllers).forEach((key) => {
          const mc = muteControllers[key];
          if (!mc) return;
          mc.pendingMuted = null;
          mc.pendingSongId = null;
          mc.holdUntilMs = 0;
        });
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
        renderedTracksSongId = null;
        renderedTracksSignature = "";
        trackDomMap.clear();
        clearAllFaderTimers();
        activeVolumeRequests = 0;
        volumeDispatchQueue = [];
        faderControllers = {};
        muteControllers = {};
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
        ensureMasterStrip();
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
            if (res.data.status === "rejected") {
              setFeedback(res.data.message || "Orden rechazada.", true);
              if (typeof opts.onRejected === "function") {
                opts.onRejected(res.data);
              }
            } else if (res.data.status === "confirmation_required") {
              pendingSwitch = res.data.pendingSongSwitch || null;
              renderPendingSwitch();
              setFeedback(res.data.message || "Confirma el cambio de canción.", false);
            } else if (!opts.silentSuccess) {
              setFeedback(res.data.message || "", false);
            }
            if (res.data.state) {
              applyStateIfFresh(res.data.state, reqSeq, epoch);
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

      // MARK: - Cola serializada 1-a-1 por pista y maestro (último valor siempre gana)

      function getFaderController(channelKey) {
        if (!faderControllers[channelKey]) {
          faderControllers[channelKey] = {
            isDragging: false,
            inFlight: false,
            pendingValue: null,
            pendingSongId: null,
            displayValue: 1.0,
            lastConfirmedValue: null,
            coalesceTimer: null,
            holdUntilMs: 0
          };
        }
        return faderControllers[channelKey];
      }

      function getMuteController(trackId) {
        if (!muteControllers[trackId]) {
          muteControllers[trackId] = {
            inFlight: false,
            pendingMuted: null,
            pendingSongId: null,
            displayMuted: false,
            holdUntilMs: 0
          };
        }
        return muteControllers[trackId];
      }

      function scheduleVolumeQueueDrain(channelKey) {
        if (!volumeDispatchQueue.includes(channelKey)) {
          volumeDispatchQueue.push(channelKey);
        }
        pumpVolumeDispatchQueue();
      }

      function pumpVolumeDispatchQueue() {
        while (activeVolumeRequests < MAX_CONCURRENT_VOLUME_REQUESTS && volumeDispatchQueue.length > 0) {
          const nextKey = volumeDispatchQueue.shift();
          const ctrl = getFaderController(nextKey);
          if (ctrl.inFlight || ctrl.pendingValue === null) continue;
          drainFaderVolumeQueue(nextKey);
        }
      }

      function enqueueFaderVolume(channelKey, rawValue, immediate) {
        const songId = latestState && latestState.currentSongID;
        if (!songId) return;
        const clamped = clampLinearGain(rawValue);
        const ctrl = getFaderController(channelKey);
        ctrl.displayValue = clamped;
        ctrl.pendingValue = clamped;
        ctrl.pendingSongId = songId;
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
            scheduleVolumeQueueDrain(channelKey);
          }, 40);
          return;
        }

        scheduleVolumeQueueDrain(channelKey);
      }

      async function drainFaderVolumeQueue(channelKey) {
        const ctrl = getFaderController(channelKey);
        if (ctrl.inFlight || !sessionToken) return;
        if (activeVolumeRequests >= MAX_CONCURRENT_VOLUME_REQUESTS) {
          if (!volumeDispatchQueue.includes(channelKey)) {
            volumeDispatchQueue.push(channelKey);
          }
          return;
        }
        const epoch = sessionEpoch;
        ctrl.inFlight = true;
        activeVolumeRequests += 1;
        try {
          while (ctrl.pendingValue !== null && epoch === sessionEpoch && sessionToken) {
            const valueToSend = ctrl.pendingValue;
            const songIdToSend = ctrl.pendingSongId;
            ctrl.pendingValue = null;
            ctrl.pendingSongId = null;
            if (!songIdToSend) break;

            const payload = channelKey === MASTER_KEY
              ? { action: "setMasterVolume", songId: songIdToSend, volume: valueToSend }
              : { action: "setTrackVolume", songId: songIdToSend, trackId: channelKey, volume: valueToSend };

            let wasRejected = false;
            const res = await sendCommand(payload, {
              silentSuccess: true,
              silentRetry: true,
              shouldRetry: () => ctrl.pendingValue === null && epoch === sessionEpoch,
              onRejected: () => {
                wasRejected = true;
                ctrl.pendingValue = null;
                ctrl.pendingSongId = null;
                ctrl.holdUntilMs = 0;
              }
            });
            if (epoch !== sessionEpoch) return;
            if (res && res.status === "ok") {
              ctrl.lastConfirmedValue = valueToSend;
            } else if (wasRejected || ctrl.pendingValue === null) {
              break;
            }
          }
        } finally {
          ctrl.inFlight = false;
          activeVolumeRequests = Math.max(0, activeVolumeRequests - 1);
          if (!ctrl.isDragging && ctrl.pendingValue === null && ctrl.holdUntilMs > 0) {
            ctrl.holdUntilMs = Date.now() + 250;
          }
          pumpVolumeDispatchQueue();
        }
      }

      function enqueueTrackMute(trackId, desiredMuted) {
        const songId = latestState && latestState.currentSongID;
        if (!songId) return;
        const mc = getMuteController(trackId);
        mc.displayMuted = Boolean(desiredMuted);
        mc.pendingMuted = Boolean(desiredMuted);
        mc.pendingSongId = songId;
        mc.holdUntilMs = Date.now() + 500;

        const dom = trackDomMap.get(trackId);
        if (dom) {
          applyMuteVisual(dom, mc.displayMuted);
        }

        if (!mc.inFlight) {
          drainTrackMuteQueue(trackId);
        }
      }

      async function drainTrackMuteQueue(trackId) {
        const mc = getMuteController(trackId);
        if (mc.inFlight || !sessionToken) return;
        const epoch = sessionEpoch;
        mc.inFlight = true;
        try {
          while (mc.pendingMuted !== null && epoch === sessionEpoch && sessionToken) {
            const mutedToSend = mc.pendingMuted;
            const songIdToSend = mc.pendingSongId;
            mc.pendingMuted = null;
            mc.pendingSongId = null;
            if (!songIdToSend) break;

            let wasRejected = false;
            const res = await sendCommand(
              { action: "setTrackMuted", songId: songIdToSend, trackId: trackId, muted: mutedToSend },
              {
                silentSuccess: true,
                silentRetry: true,
                shouldRetry: () => mc.pendingMuted === null && epoch === sessionEpoch,
                onRejected: () => {
                  wasRejected = true;
                  mc.pendingMuted = null;
                  mc.pendingSongId = null;
                  mc.holdUntilMs = 0;
                }
              }
            );
            if (epoch !== sessionEpoch) return;
            if (!res || wasRejected) {
              break;
            }
          }
        } finally {
          mc.inFlight = false;
          if (mc.pendingMuted === null && mc.holdUntilMs > 0) {
            mc.holdUntilMs = Date.now() + 250;
          }
        }
      }

      // MARK: - Fader vertical táctil sin falsos movimientos ni desplazamiento accidental de página

      function updateFaderVisual(dom, linearValue) {
        const clamped = clampLinearGain(linearValue);
        const pos = linearToFaderPos(clamped);
        const usableExpr = "calc(100% - " + FADER_CAP_PX + "px)";
        const topExpr = "calc(" + (FADER_CAP_PX / 2) + "px + (1 - " + pos.toFixed(5) + ") * " + usableExpr + ")";
        const fillExpr = "calc(" + pos.toFixed(5) + " * " + usableExpr + ")";
        dom.thumbEl.style.top = topExpr;
        dom.fillEl.style.height = fillExpr;
        const dbText = formatDecibels(clamped);
        if (dom.dbEl.textContent !== dbText) {
          dom.dbEl.textContent = dbText;
        }
        dom.railEl.setAttribute("aria-valuenow", String(Math.round(pos * 100)));
        dom.railEl.setAttribute("aria-valuetext", dbText);
      }

      function applyMuteVisual(dom, isMuted) {
        const muted = Boolean(isMuted);
        if (muted) {
          dom.stripEl.classList.add("is-muted");
          dom.muteBtn.classList.add("is-muted");
        } else {
          dom.stripEl.classList.remove("is-muted");
          dom.muteBtn.classList.remove("is-muted");
        }
        dom.muteBtn.setAttribute("aria-pressed", muted ? "true" : "false");
      }

      function attachVerticalFaderGestures(railEl, stripEl, channelKey, isMaster) {
        let activePointerId = null;
        let mode = "idle";
        let startX = 0;
        let startY = 0;
        let startPos = 0;
        let currentPos = 0;
        let usableHeight = 150;

        railEl._cancelPendingFaderGesture = () => {
          if (mode === "pending") {
            mode = "scroll";
            activePointerId = null;
          }
        };

        function getDomForKey() {
          return isMaster ? masterDom : trackDomMap.get(channelKey);
        }

        railEl.addEventListener("pointerdown", (e) => {
          if (railEl.classList.contains("is-disabled")) return;
          if (e.pointerType === "mouse" && e.button !== 0) return;
          if (!latestState || !latestState.currentSongID) return;
          const ctrl = getFaderController(channelKey);
          activePointerId = e.pointerId;
          mode = "pending";
          startX = e.clientX;
          startY = e.clientY;
          startPos = linearToFaderPos(ctrl.displayValue);
          currentPos = startPos;
          const rect = railEl.getBoundingClientRect();
          usableHeight = Math.max(40, rect.height - FADER_CAP_PX);
        });

        railEl.addEventListener("pointermove", (e) => {
          if (activePointerId === null || e.pointerId !== activePointerId) return;
          const dx = e.clientX - startX;
          const dy = e.clientY - startY;

          if (mode === "pending") {
            const deadzone = e.pointerType === "mouse" ? 2 : 7;
            if (Math.hypot(dx, dy) < deadzone) return;

            if (!isMaster && Math.abs(dx) > Math.abs(dy) * 1.1) {
              mode = "scroll";
              activePointerId = null;
              return;
            }

            if (isMaster || Math.abs(dy) >= Math.abs(dx) * 1.05) {
              mode = "fader";
              const ctrl = getFaderController(channelKey);
              ctrl.isDragging = true;
              ctrl.holdUntilMs = Date.now() + 1000;
              stripEl.classList.add("is-dragging");
              startY = e.clientY;
              try { railEl.setPointerCapture(e.pointerId); } catch (_) {}
              return;
            }
            return;
          }

          if (mode === "fader") {
            const deltaPos = -(e.clientY - startY) / usableHeight;
            currentPos = Math.max(0, Math.min(1, startPos + deltaPos));
            const nextLinear = faderPosToLinear(currentPos);
            const ctrl = getFaderController(channelKey);
            ctrl.displayValue = nextLinear;
            const dom = getDomForKey();
            if (dom) updateFaderVisual(dom, nextLinear);
            enqueueFaderVolume(channelKey, nextLinear, false);
          }
        });

        function finishPointer(e, commitFinal) {
          if (activePointerId === null || e.pointerId !== activePointerId) return;
          const wasFader = (mode === "fader");
          activePointerId = null;
          mode = "idle";
          stripEl.classList.remove("is-dragging");
          try {
            if (railEl.hasPointerCapture && railEl.hasPointerCapture(e.pointerId)) {
              railEl.releasePointerCapture(e.pointerId);
            }
          } catch (_) {}
          if (wasFader) {
            const ctrl = getFaderController(channelKey);
            ctrl.isDragging = false;
            const finalLinear = faderPosToLinear(currentPos);
            ctrl.displayValue = finalLinear;
            const dom = getDomForKey();
            if (dom) updateFaderVisual(dom, finalLinear);
            if (commitFinal) {
              enqueueFaderVolume(channelKey, finalLinear, true);
            }
          }
        }

        railEl.addEventListener("pointerup", (e) => finishPointer(e, true));
        railEl.addEventListener("pointercancel", (e) => finishPointer(e, true));

        railEl.addEventListener("touchmove", (e) => {
          if (mode === "fader") {
            e.preventDefault();
          }
        }, { passive: false });

        railEl.addEventListener("keydown", (e) => {
          if (railEl.classList.contains("is-disabled")) return;
          if (!latestState || !latestState.currentSongID) return;
          let delta = 0;
          if (e.key === "ArrowUp") delta = 0.04;
          else if (e.key === "ArrowDown") delta = -0.04;
          else if (e.key === "PageUp") delta = 0.1;
          else if (e.key === "PageDown") delta = -0.1;
          else return;
          e.preventDefault();
          const ctrl = getFaderController(channelKey);
          const nextPos = Math.max(0, Math.min(1, linearToFaderPos(ctrl.displayValue) + delta));
          const nextLinear = faderPosToLinear(nextPos);
          ctrl.displayValue = nextLinear;
          const dom = getDomForKey();
          if (dom) updateFaderVisual(dom, nextLinear);
          enqueueFaderVolume(channelKey, nextLinear, true);
        });
      }

      function cancelPendingMixerRowGestures() {
        trackDomMap.forEach((dom) => {
          if (dom && dom.railEl && typeof dom.railEl._cancelPendingFaderGesture === "function") {
            dom.railEl._cancelPendingFaderGesture();
          }
          if (dom && dom.muteBtn && typeof dom.muteBtn._cancelPendingMuteGesture === "function") {
            dom.muteBtn._cancelPendingMuteGesture();
          }
        });
      }

      mixerTracksScroll.addEventListener("scroll", cancelPendingMixerRowGestures, { passive: true });
      window.addEventListener("scroll", cancelPendingMixerRowGestures, { passive: true });

      function buildFaderBox(channelKey, stripEl, ariaLabel, isMaster) {
        const box = document.createElement("div");
        box.className = "fader-box";

        const scale = document.createElement("div");
        scale.className = "fader-scale";
        scale.setAttribute("aria-hidden", "true");
        SCALE_TICKS.forEach((tick) => {
          const el = document.createElement("span");
          el.className = tick.unity ? "fader-tick unity" : "fader-tick";
          el.textContent = tick.label;
          el.style.top = "calc(" + (FADER_CAP_PX / 2) + "px + (1 - " + tick.pos.toFixed(2) + ") * (100% - " + FADER_CAP_PX + "px))";
          scale.appendChild(el);
        });

        const rail = document.createElement("div");
        rail.className = "fader-rail";
        rail.setAttribute("role", "slider");
        rail.setAttribute("tabindex", "0");
        rail.setAttribute("aria-orientation", "vertical");
        rail.setAttribute("aria-valuemin", "0");
        rail.setAttribute("aria-valuemax", "100");
        rail.setAttribute("aria-label", ariaLabel);

        const groove = document.createElement("div");
        groove.className = "fader-groove";

        const unityLine = document.createElement("div");
        unityLine.className = "fader-unity-line";
        unityLine.style.top = "calc(" + (FADER_CAP_PX / 2) + "px + 0.20 * (100% - " + FADER_CAP_PX + "px))";

        const fill = document.createElement("div");
        fill.className = "fader-fill";

        const thumb = document.createElement("div");
        thumb.className = "fader-thumb";

        rail.appendChild(groove);
        rail.appendChild(unityLine);
        rail.appendChild(fill);
        rail.appendChild(thumb);

        box.appendChild(scale);
        box.appendChild(rail);

        attachVerticalFaderGestures(rail, stripEl, channelKey, isMaster);
        return { boxEl: box, railEl: rail, fillEl: fill, thumbEl: thumb };
      }

      function ensureMasterStrip() {
        if (masterDom) return masterDom;
        mixerMasterDock.replaceChildren();

        const strip = document.createElement("div");
        strip.className = "channel-strip master-strip";
        strip.style.setProperty("--ch-color", "#24c773");

        const dbEl = document.createElement("div");
        dbEl.className = "ch-db";
        dbEl.textContent = "0.0 dB";

        const fader = buildFaderBox(MASTER_KEY, strip, "Fader maestro", true);

        const slot = document.createElement("div");
        slot.className = "ch-master-slot";
        slot.textContent = "TODAS";

        const footer = document.createElement("div");
        footer.className = "ch-footer";
        const nameEl = document.createElement("div");
        nameEl.className = "ch-name";
        nameEl.textContent = "MAESTRO";
        const catEl = document.createElement("div");
        catEl.className = "ch-cat";
        catEl.textContent = "General";
        footer.appendChild(nameEl);
        footer.appendChild(catEl);

        strip.appendChild(dbEl);
        strip.appendChild(fader.boxEl);
        strip.appendChild(slot);
        strip.appendChild(footer);
        mixerMasterDock.appendChild(strip);

        masterDom = {
          stripEl: strip,
          dbEl: dbEl,
          railEl: fader.railEl,
          fillEl: fader.fillEl,
          thumbEl: fader.thumbEl
        };
        updateFaderVisual(masterDom, 1.0);
        return masterDom;
      }

      function renderMixerInPlace(state) {
        const songId = state.currentSongID || null;
        const tracks = Array.isArray(state.tracks) ? state.tracks : [];
        const masterVol = typeof state.masterVolume === "number" ? state.masterVolume : 1.0;
        const nowMs = Date.now();

        mixerTrackCount.textContent = tracks.length === 1 ? "1 pista" : tracks.length + " pistas";

        if (songId !== renderedTracksSongId) {
          renderedTracksSongId = songId;
          renderedTracksSignature = "";
          resetSongMixerQueues();
          mixerTracksScroll.scrollLeft = 0;
        }

        // Maestro
        const mDom = ensureMasterStrip();
        if (!songId || state.isBusyLoadingSong) {
          mDom.railEl.classList.add("is-disabled");
        } else {
          mDom.railEl.classList.remove("is-disabled");
        }
        const mCtrl = getFaderController(MASTER_KEY);
        const masterProtected = mCtrl.isDragging || mCtrl.inFlight || mCtrl.pendingValue !== null || nowMs < mCtrl.holdUntilMs;
        if (!masterProtected) {
          mCtrl.displayValue = clampLinearGain(masterVol);
          mCtrl.lastConfirmedValue = mCtrl.displayValue;
          updateFaderVisual(mDom, mCtrl.displayValue);
        }

        // Pistas de la canción actual
        if (!songId || tracks.length === 0) {
          if (renderedTracksSignature !== "__EMPTY__") {
            mixerTracksRow.replaceChildren();
            trackDomMap.clear();
            const empty = document.createElement("div");
            empty.className = "mixer-empty";
            empty.textContent = songId
              ? "Esta canción no tiene pistas disponibles."
              : "Selecciona una canción para mezclar sus pistas.";
            mixerTracksRow.appendChild(empty);
            renderedTracksSignature = "__EMPTY__";
          }
          return;
        }

        const sig = songId + ":" + tracks.map((t) => t.id).join("|");
        if (sig !== renderedTracksSignature) {
          mixerTracksRow.replaceChildren();
          trackDomMap.clear();
          tracks.forEach((t) => {
            const style = categoryStyle(t);
            const strip = document.createElement("div");
            strip.className = "channel-strip";
            strip.dataset.trackId = t.id;
            strip.style.setProperty("--ch-color", style.color);

            const dbEl = document.createElement("div");
            dbEl.className = "ch-db";

            const fader = buildFaderBox(t.id, strip, "Volumen de " + t.name, false);

            const muteBtn = document.createElement("button");
            muteBtn.type = "button";
            muteBtn.className = "ch-mute-btn";
            muteBtn.textContent = "M";
            muteBtn.setAttribute("aria-label", "Silenciar " + t.name);
            (function attachSwipeSafeMute(btn, trackId) {
              let mutePointerId = null;
              let startX = 0;
              let startY = 0;
              let startScrollLeft = 0;
              let startScrollY = 0;
              let dragged = false;
              let suppressClickUntil = 0;

              function markDragged() {
                dragged = true;
                suppressClickUntil = Date.now() + 450;
              }

              btn._cancelPendingMuteGesture = () => {
                if (mutePointerId !== null) {
                  markDragged();
                }
              };

              btn.addEventListener("pointerdown", (e) => {
                if (e.pointerType === "mouse" && e.button !== 0) return;
                mutePointerId = e.pointerId;
                startX = e.clientX;
                startY = e.clientY;
                startScrollLeft = mixerTracksScroll.scrollLeft;
                startScrollY = window.scrollY || window.pageYOffset || 0;
                dragged = false;
              });

              btn.addEventListener("pointermove", (e) => {
                if (mutePointerId === null || e.pointerId !== mutePointerId) return;
                const dx = e.clientX - startX;
                const dy = e.clientY - startY;
                const sdx = Math.abs(mixerTracksScroll.scrollLeft - startScrollLeft);
                const sdy = Math.abs((window.scrollY || window.pageYOffset || 0) - startScrollY);
                if (Math.hypot(dx, dy) >= 8 || sdx >= 4 || sdy >= 4) {
                  markDragged();
                }
              });

              btn.addEventListener("pointerup", (e) => {
                if (mutePointerId === null || e.pointerId !== mutePointerId) return;
                const dx = e.clientX - startX;
                const dy = e.clientY - startY;
                const sdx = Math.abs(mixerTracksScroll.scrollLeft - startScrollLeft);
                const sdy = Math.abs((window.scrollY || window.pageYOffset || 0) - startScrollY);
                if (Math.hypot(dx, dy) >= 8 || sdx >= 4 || sdy >= 4) {
                  markDragged();
                }
                mutePointerId = null;
              });

              btn.addEventListener("pointercancel", () => {
                if (mutePointerId !== null) {
                  markDragged();
                }
                mutePointerId = null;
              });

              btn.addEventListener("click", (e) => {
                if (dragged || Date.now() < suppressClickUntil) {
                  dragged = false;
                  e.preventDefault();
                  return;
                }
                const mc = getMuteController(trackId);
                const nextMuted = !mc.displayMuted;
                enqueueTrackMute(trackId, nextMuted);
              });
            })(muteBtn, t.id);

            const footer = document.createElement("div");
            footer.className = "ch-footer";
            const nameEl = document.createElement("div");
            nameEl.className = "ch-name";
            nameEl.textContent = t.name;
            const catEl = document.createElement("div");
            catEl.className = "ch-cat";
            catEl.textContent = style.label;
            footer.appendChild(nameEl);
            footer.appendChild(catEl);

            strip.appendChild(dbEl);
            strip.appendChild(fader.boxEl);
            strip.appendChild(muteBtn);
            strip.appendChild(footer);
            mixerTracksRow.appendChild(strip);

            const dom = {
              stripEl: strip,
              dbEl: dbEl,
              railEl: fader.railEl,
              fillEl: fader.fillEl,
              thumbEl: fader.thumbEl,
              muteBtn: muteBtn,
              nameEl: nameEl,
              catEl: catEl
            };
            trackDomMap.set(t.id, dom);

            const fCtrl = getFaderController(t.id);
            fCtrl.displayValue = clampLinearGain(t.volume);
            fCtrl.lastConfirmedValue = fCtrl.displayValue;
            updateFaderVisual(dom, fCtrl.displayValue);

            const mTrackCtrl = getMuteController(t.id);
            mTrackCtrl.displayMuted = Boolean(t.isMuted);
            applyMuteVisual(dom, mTrackCtrl.displayMuted);
          });
          renderedTracksSignature = sig;
          return;
        }

        tracks.forEach((t) => {
          const dom = trackDomMap.get(t.id);
          if (!dom) return;
          const style = categoryStyle(t);
          dom.stripEl.style.setProperty("--ch-color", style.color);
          if (dom.nameEl.textContent !== t.name) dom.nameEl.textContent = t.name;
          if (dom.catEl.textContent !== style.label) dom.catEl.textContent = style.label;
          if (state.isBusyLoadingSong) dom.railEl.classList.add("is-disabled");
          else dom.railEl.classList.remove("is-disabled");
          dom.muteBtn.disabled = Boolean(state.isBusyLoadingSong);

          const fCtrl = getFaderController(t.id);
          const faderProtected = fCtrl.isDragging || fCtrl.inFlight || fCtrl.pendingValue !== null || nowMs < fCtrl.holdUntilMs;
          if (!faderProtected) {
            fCtrl.displayValue = clampLinearGain(t.volume);
            fCtrl.lastConfirmedValue = fCtrl.displayValue;
            updateFaderVisual(dom, fCtrl.displayValue);
          }

          const mTrackCtrl = getMuteController(t.id);
          const muteProtected = mTrackCtrl.inFlight || mTrackCtrl.pendingMuted !== null || nowMs < mTrackCtrl.holdUntilMs;
          if (!muteProtected) {
            mTrackCtrl.displayMuted = Boolean(t.isMuted);
            applyMuteVisual(dom, mTrackCtrl.displayMuted);
          }
        });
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

        renderMixerInPlace(s);
        renderSetlistInPlace(s.setlistItems || []);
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
