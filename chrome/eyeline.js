// Eyeline for Google Meet — plays the other person's live video in a small helper window
// ("Eyeline video") that the Eyeline app shows frameless under the webcam. Their stream is used
// directly, so there are no name labels, pin or menu icons, and no loss from screen-capturing Meet.
(() => {
  if (window.__eyeline) return;
  window.__eyeline = true;

  let popup = null, video = null, shownTrack = null, candidate = null, candidateHits = 0;

  // Other people's tracks are labeled "remote video"; yours carries your camera's name.
  function remoteVideos() {
    return [...document.querySelectorAll('video')].filter(v => {
      const t = v.srcObject?.getVideoTracks?.()[0];
      return t && t.readyState === 'live' && t.label === 'remote video' && v.videoWidth > 0;
    });
  }

  // The person Meet draws biggest is the one to show — in a call with several people that's the
  // speaker. Switch only after the same person stays biggest for two checks in a row.
  function pickVideo() {
    const area = v => { const r = v.getBoundingClientRect(); return r.width * r.height; };
    const best = remoteVideos().sort((a, b) => area(b) - area(a))[0];
    return best || null;
  }

  function openPopup() {
    if (!popup || popup.closed) {
      popup = window.open('', 'eyeline-video', 'popup=yes,width=960,height=540,left=4100,top=860');
      video = null; shownTrack = null;
      if (!popup) return null;
    }
    const d = popup.document;
    if (!video || !video.isConnected) {
      // Meet's security rules forbid writing HTML as text, so build the page element by element.
      if (!d.body) d.documentElement.appendChild(d.createElement('body'));
      d.body.replaceChildren();
      d.title = 'Eyeline video';
      d.body.style.cssText = 'margin:0;background:#000;overflow:hidden';
      video = d.createElement('video');
      video.autoplay = true; video.muted = true; video.playsInline = true;
      video.style.cssText = 'position:fixed;inset:0;width:100%;height:100%;object-fit:contain;background:#000';
      d.body.appendChild(video);
      video.addEventListener('resize', fitPopup);
      video.addEventListener('loadedmetadata', fitPopup);
      popup.addEventListener('resize', report);
      shownTrack = null;
    }
    return popup;
  }

  // Shape the helper window to the video at its own resolution, so nothing is scaled or letterboxed.
  function fitPopup() {
    if (!popup || popup.closed || !video.videoWidth) return;
    // Size in screen pixels = CSS pixels x devicePixelRatio (which includes Chrome's zoom for Meet).
    const dpr = popup.devicePixelRatio || 1;
    const px = Math.min(video.videoWidth, 1920);
    const w = Math.round(px / dpr), h = Math.round(w * video.videoHeight / video.videoWidth);
    const dw = w - popup.innerWidth, dh = h - popup.innerHeight;
    if (popup.innerWidth > 0 && (Math.abs(dw) > 2 || Math.abs(dh) > 2)) popup.resizeBy(dw, dh);
    report();
  }

  // The window title tells the Eyeline app where the video sits inside the window.
  function report() {
    if (!popup || popup.closed) return;
    const v = video && video.videoWidth ? ` v${video.videoWidth}x${video.videoHeight}` : " idle";
    popup.document.title = `Eyeline video ${popup.innerWidth}x${popup.innerHeight}@${popup.devicePixelRatio}${v}`;
  }

  function tick() {
    const inCall = !!document.querySelector('[data-participant-id]');
    if (!inCall) { if (popup && !popup.closed) popup.close(); popup = null; return; }
    if (!openPopup()) return;   // blocked: waits for your next click in Meet
    const v = pickVideo();
    const track = v?.srcObject.getVideoTracks()[0] || null;
    if (track === shownTrack) { candidate = null; return; }
    if (track !== candidate) { candidate = track; candidateHits = 1; if (shownTrack) return; }
    else if (++candidateHits < 2) return;
    shownTrack = track;
    video.srcObject = track ? new popup.MediaStream([track]) : null;
    report();
  }

  // Chrome only lets a page open a window right after a click; until Meet's pop-ups are allowed,
  // the first click in the call opens it.
  // For checking from the console: what the helper window is doing.
  window.__eyelineState = () => popup && !popup.closed
    ? { title: popup.document.title, video: video && [video.videoWidth, video.videoHeight], inner: [popup.innerWidth, popup.innerHeight],
        outer: [popup.outerWidth, popup.outerHeight], at: [popup.screenX, popup.screenY], dpr: popup.devicePixelRatio }
    : null;
  window.__eyelineStop = () => { clearInterval(timer); if (popup && !popup.closed) popup.close(); window.__eyeline = false; };

  document.addEventListener('pointerdown', () => { if (!popup || popup.closed) tick(); }, true);
  let lastError = null;
  const timer = setInterval(() => { try { tick(); } catch (e) { lastError = String(e.stack || e); } }, 1000);
  window.__eyelineError = () => lastError;
})();
