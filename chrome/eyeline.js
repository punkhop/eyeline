// Eyeline for Google Meet — sends the other person's live video straight to the Eyeline app on
// this Mac, which shows it frameless under the webcam. It's their own stream, frame for frame:
// no name labels, pin or menu icons, no window, and nothing lost to screen-capturing Meet.
// Runs in the add-on's private side of the page, which Meet's security rules let reach the app.
(() => {
  const PORT = 47231;
  let ws = null, shownTrack = null, candidate = null, candidateHits = 0, reader = null, clone = null;
  let stats = { frames: 0, dropped: 0, size: null, format: null };

  // Other people's tracks are labeled "remote video"; yours carries your camera's name.
  // When you switch away from the tab, Meet moves the call into its floating window, videos and all.
  function remoteVideos() {
    let pip = null;
    try { pip = window.documentPictureInPicture?.window?.document || null; } catch {}
    return [document, pip].filter(Boolean).flatMap(d => [...d.querySelectorAll('video')]).filter(v => {
      const t = v.srcObject?.getVideoTracks?.()[0];
      return t && t.readyState === 'live' && t.label === 'remote video' && v.videoWidth > 0;
    });
  }

  // A shared screen is also "remote video"; Meet gives its tile zoom controls, which camera tiles
  // don't have (the icon's name, so it holds in every language).
  function isPresentation(v) {
    const tile = v.closest('[data-participant-id]');
    return !!tile && [...tile.querySelectorAll('i, span')].some(e => !e.childElementCount && e.textContent === 'zoom_in');
  }

  // The person Meet draws biggest is the one to show — in a call with several people that's the speaker.
  function pickTrack() {
    const area = v => { const r = v.getBoundingClientRect(); return r.width * r.height; };
    const best = remoteVideos().filter(v => !isPresentation(v)).sort((a, b) => area(b) - area(a))[0];
    return best?.srcObject.getVideoTracks()[0] || null;
  }

  function connect() {
    if (ws && ws.readyState <= 1) return;
    ws = new WebSocket(`ws://127.0.0.1:${PORT}`);
    ws.binaryType = 'arraybuffer';
    const s = ws;
    s.onclose = () => { if (ws === s) ws = null; };
  }

  // Each frame goes over as a 32-byte header and its pixel planes, exactly as Chrome decoded them.
  const FORMATS = { I420: 0, NV12: 1, BGRA: 2, BGRX: 2 };
  async function send(frame) {
    try {
      if (!ws || ws.readyState !== 1 || ws.bufferedAmount > 8e6) { stats.dropped++; return; }
      let format = frame.format, opts = {};
      if (!(format in FORMATS)) { format = 'BGRA'; opts = { format: 'BGRA' }; }
      const w = frame.visibleRect.width, h = frame.visibleRect.height;
      const size = frame.allocationSize(opts);
      const buf = new ArrayBuffer(32 + size);
      await frame.copyTo(new Uint8Array(buf, 32), opts);
      const cs = frame.colorSpace || {};
      const head = new DataView(buf);
      head.setUint32(0, 0x45594c31);                 // "EYL1"
      head.setUint32(4, w); head.setUint32(8, h);
      head.setUint32(12, FORMATS[format]);
      head.setUint32(16, cs.matrix === 'bt709' ? 1 : cs.matrix === 'bt2020-ncl' ? 2 : 0);
      head.setUint32(20, cs.fullRange ? 1 : 0);
      ws.send(buf);
      stats.frames++; stats.size = [w, h]; stats.format = format;
    } finally { frame.close(); }
  }

  async function play(track) {
    if (reader) { reader.cancel().catch(() => {}); reader = null; }
    clone?.stop(); clone = null;
    shownTrack = track;
    if (!track) return;
    clone = track.clone();
    const r = new MediaStreamTrackProcessor({ track: clone }).readable.getReader();
    reader = r;
    while (reader === r) {
      const { value, done } = await r.read().catch(() => ({ done: true }));
      if (done) break;
      if (reader !== r) { value.close(); break; }
      await send(value);
    }
    if (reader === r) { reader = null; shownTrack = null; }
  }

  function tick() {
    connect();
    const track = pickTrack();
    // No one's camera to show: say so every second, so Eyeline hides instead of showing Meet's tile.
    if (!track) {
      if (shownTrack) play(null);
      if (ws?.readyState === 1) ws.send('idle');
      return;
    }
    if (track === shownTrack) { candidate = null; return; }
    // Switch people only after the same one stays biggest for two checks in a row.
    if (track !== candidate) { candidate = track; candidateHits = 1; if (shownTrack) return; }
    else if (++candidateHits < 2) return;
    play(track);
  }

  // For checking from the console: what the add-on is sending.
  document.documentElement.dataset.eyeline = 'on';
  window.addEventListener('eyeline-state', () => {
    document.documentElement.dataset.eyelineState = JSON.stringify({ ws: ws?.readyState ?? -1, ...stats, track: shownTrack?.label || null });
  });
  setInterval(() => { try { tick(); } catch (e) { stats.error = String(e); } }, 1000);
})();
