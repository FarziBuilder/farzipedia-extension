// FarziPedia capture script — injected into m.youtube.com at document start
// (page world, so it sees YouTube's real globals). Port of the extension's
// page-world helpers in background/service-worker.js, adapted for the mobile
// site that iOS loads.
//
// Swift calls everything through window.__fp.call(name, args), which always
// resolves to a JSON string: {ok:true, value} or {ok:false, error}.

(() => {
  if (window.__fp) return;

  const sleep = (ms) => new Promise(r => setTimeout(r, ms));

  // ==========================================================================
  //   Passive timedtext capture. YouTube now signs caption URLs with a
  //   per-session token, so the most reliable transcript source is the
  //   player's own caption request. Hook fetch + XHR before YouTube's
  //   scripts run and keep every /api/timedtext response.
  // ==========================================================================
  const captured = [];
  const isTimedtext = (u) => typeof u === 'string' && u.includes('/api/timedtext');

  // Bound, so our own direct calls don't throw "Illegal invocation".
  const origFetch = window.fetch.bind(window);
  window.fetch = function (input, init) {
    const p = origFetch.apply(this, arguments);
    try {
      const url = typeof input === 'string' ? input : (input && input.url) || '';
      if (isTimedtext(url)) {
        p.then(res => res.clone().text())
         .then(text => captured.push({ url, text }))
         .catch(() => {});
      }
    } catch {}
    return p;
  };

  const origOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (method, url) {
    this.__fpUrl = String(url || '');
    return origOpen.apply(this, arguments);
  };
  const origSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function () {
    if (isTimedtext(this.__fpUrl)) {
      this.addEventListener('load', () => {
        try {
          let text = '';
          if (this.responseType === '' || this.responseType === 'text') text = this.responseText;
          else if (this.responseType === 'json') text = JSON.stringify(this.response);
          else if (this.response instanceof ArrayBuffer) text = new TextDecoder().decode(this.response);
          if (text) captured.push({ url: this.__fpUrl, text });
        } catch {}
      });
    }
    return origSend.apply(this, arguments);
  };

  // ==========================================================================
  //   Player data
  // ==========================================================================
  function playerResponse() {
    const urlVid = new URLSearchParams(location.search).get('v');
    const candidates = [];
    try {
      const p = document.getElementById('movie_player');
      if (p && typeof p.getPlayerResponse === 'function') candidates.push(p.getPlayerResponse());
    } catch {}
    if (window.ytInitialPlayerResponse) candidates.push(window.ytInitialPlayerResponse);
    try {
      const el = document.querySelector('ytd-watch-flexy');
      if (el?.__data?.playerData) candidates.push(el.__data.playerData);
    } catch {}
    if (urlVid) {
      const match = candidates.find(c => c?.videoDetails?.videoId === urlVid);
      if (match) return match;
    }
    return candidates.find(c => c?.videoDetails?.videoId) || null;
  }

  function readPlayerData() {
    const pr = playerResponse();
    const vd = pr?.videoDetails;
    if (!vd?.videoId) throw new Error('Player data not ready yet.');
    return {
      videoId: vd.videoId,
      title: vd.title || '',
      channel: vd.author || '',
      duration: parseFloat(vd.lengthSeconds || '0') || 0,
      isLive: !!vd.isLive,
      isPrivate: !!vd.isPrivate,
    };
  }

  // ==========================================================================
  //   Caption parsing (verbatim from the extension)
  // ==========================================================================
  function withFmt(baseUrl, fmt) {
    const stripped = baseUrl.replace(/([?&])fmt=[^&]*&?/g, (m, p1) => p1 === '?' ? '?' : '').replace(/[?&]$/, '');
    const sep = stripped.includes('?') ? '&' : '?';
    return fmt ? `${stripped}${sep}fmt=${fmt}` : stripped;
  }

  function decodeHtmlEntities(s) {
    return (s || '')
      .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&apos;/g, "'")
      .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(parseInt(n, 10)));
  }

  function parseXmlCaptions(xml) {
    const out = [];
    const re = /<text([^>]*)>([\s\S]*?)<\/text>/g;
    let m;
    while ((m = re.exec(xml)) !== null) {
      const attrs = m[1] || '';
      const startMatch = attrs.match(/\bstart="([\d.]+)"/);
      const durMatch = attrs.match(/\bdur="([\d.]+)"/);
      if (!startMatch) continue;
      const text = decodeHtmlEntities(m[2]).replace(/\s+/g, ' ').trim();
      if (!text) continue;
      out.push({ start: parseFloat(startMatch[1]) || 0, duration: parseFloat(durMatch?.[1] || '0') || 0, text });
    }
    // srv3 XML uses <p t="ms" d="ms">…</p>
    if (!out.length) {
      const re3 = /<p\b([^>]*)>([\s\S]*?)<\/p>/g;
      while ((m = re3.exec(xml)) !== null) {
        const t = m[1].match(/\bt="(\d+)"/), d = m[1].match(/\bd="(\d+)"/);
        if (!t) continue;
        const text = decodeHtmlEntities(m[2].replace(/<[^>]+>/g, '')).replace(/\s+/g, ' ').trim();
        if (!text) continue;
        out.push({ start: parseInt(t[1], 10) / 1000, duration: d ? parseInt(d[1], 10) / 1000 : 0, text });
      }
    }
    return out;
  }

  function parseJson3Captions(data) {
    if (!data || !Array.isArray(data.events)) return [];
    const out = [];
    for (const ev of data.events) {
      if (!ev.segs) continue;
      const text = ev.segs.map(s => s.utf8 || '').join('').replace(/\s+/g, ' ').trim();
      if (!text) continue;
      out.push({ start: (ev.tStartMs || 0) / 1000, duration: (ev.dDurationMs || 0) / 1000, text });
    }
    return out;
  }

  function parseAnyCaptions(text) {
    if (!text || !text.trim()) return [];
    try { const s = parseJson3Captions(JSON.parse(text)); if (s.length) return s; } catch {}
    return parseXmlCaptions(text);
  }

  function rankTracks(tracks) {
    const score = (t) => (t.languageCode === 'en' ? 100 : 0) + (t.kind !== 'asr' ? 30 : 0) + (t.isTranslatable ? 5 : 0);
    return [...tracks].sort((a, b) => score(b) - score(a));
  }

  function bestCaptured() {
    let best = [];
    for (const c of captured) {
      const s = parseAnyCaptions(c.text);
      if (s.length > best.length) best = s;
    }
    return best;
  }

  // ==========================================================================
  //   InnerTube /get_transcript (same API YouTube's "Show transcript" uses)
  // ==========================================================================
  function makeTranscriptParams(videoId) {
    const len = videoId.length;
    const bytes = new Uint8Array(4 + len);
    bytes[0] = 0x0a; bytes[1] = len;
    for (let i = 0; i < len; i++) bytes[2 + i] = videoId.charCodeAt(i);
    bytes[2 + len] = 0x18; bytes[3 + len] = 0x00;
    let bin = '';
    for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
    return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }

  function findTranscriptParams(pr) {
    for (const panel of (pr?.engagementPanels || [])) {
      const r = panel?.engagementPanelSectionListRenderer;
      if (!(r?.targetId || '').toLowerCase().includes('transcript')) continue;
      for (const sec of (r?.content?.sectionListRenderer?.contents || [])) {
        for (const item of (sec?.itemSectionRenderer?.contents || [])) {
          const p = item?.continuationItemRenderer?.continuationEndpoint?.getTranscriptEndpoint?.params;
          if (p) return p;
        }
      }
    }
    return null;
  }

  function extractRunsText(obj) {
    if (!obj) return '';
    if (typeof obj === 'string') return obj;
    if (obj.simpleText) return obj.simpleText;
    if (Array.isArray(obj.runs)) return obj.runs.map(r => r.text || '').join('');
    if (Array.isArray(obj)) return obj.map(extractRunsText).join('');
    if (obj.text) return typeof obj.text === 'string' ? obj.text : extractRunsText(obj.text);
    return '';
  }

  function parseSegmentsArray(arr) {
    const out = [];
    for (const s of arr) {
      if (!s || typeof s !== 'object') continue;
      const segR = s.transcriptSegmentRenderer;
      if (segR) {
        const startMs = parseInt(segR.startMs || '0', 10), endMs = parseInt(segR.endMs || '0', 10);
        const text = extractRunsText(segR.snippet).replace(/\s+/g, ' ').trim();
        if (text) out.push({ start: startMs / 1000, duration: Math.max(0, (endMs - startMs) / 1000), text });
        continue;
      }
      const grp = s.transcriptCueGroupRenderer;
      if (grp && Array.isArray(grp.cues)) {
        for (const c of grp.cues) {
          const cr = c.transcriptCueRenderer;
          if (!cr) continue;
          const text = extractRunsText(cr.cue).replace(/\s+/g, ' ').trim();
          if (text) out.push({ start: parseInt(cr.startOffsetMs || '0', 10) / 1000, duration: parseInt(cr.durationMs || '0', 10) / 1000, text });
        }
      }
    }
    return out;
  }

  function deepFindSegmentArray(root, maxDepth = 25) {
    const stack = [{ obj: root, depth: 0 }];
    while (stack.length) {
      const { obj, depth } = stack.shift();
      if (!obj || depth > maxDepth) continue;
      if (Array.isArray(obj)) {
        const first = obj[0];
        if (first && typeof first === 'object' && (first.transcriptSegmentRenderer || first.transcriptCueGroupRenderer)) return obj;
        for (const item of obj) stack.push({ obj: item, depth: depth + 1 });
      } else if (typeof obj === 'object') {
        for (const k of Object.keys(obj)) stack.push({ obj: obj[k], depth: depth + 1 });
      }
    }
    return null;
  }

  async function fetchTranscriptInnerTube(pr) {
    const cfg = window.ytcfg && typeof window.ytcfg.get === 'function' ? window.ytcfg : null;
    const ctx = cfg?.get('INNERTUBE_CONTEXT');
    if (!ctx) throw new Error('no INNERTUBE_CONTEXT');
    const key = cfg.get('INNERTUBE_API_KEY');
    const videoId = pr?.videoDetails?.videoId;
    const params = findTranscriptParams(pr) || makeTranscriptParams(videoId);
    const url = `${location.origin}/youtubei/v1/get_transcript?prettyPrint=false${key ? `&key=${key}` : ''}`;
    const r = await origFetch(url, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      credentials: 'include',
      body: JSON.stringify({ context: ctx, params }),
    });
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    const found = deepFindSegmentArray(await r.json());
    const snippets = found ? parseSegmentsArray(found) : [];
    if (!snippets.length) throw new Error('0 segments');
    return snippets;
  }

  /** Layers: player-captured timedtext → direct timedtext → turn captions on → InnerTube. */
  async function fetchTranscript() {
    const errors = [];
    const pr = playerResponse();
    if (!pr) throw new Error('Player data disappeared.');

    // Layer 0: anything the player already fetched.
    let s = bestCaptured();
    if (s.length >= 8) return { snippets: s, source: 'captured' };

    // Layer 0b: re-fetch the player's own signed (pot=) caption URL.
    const signed = performance.getEntriesByType('resource')
      .map(e => e.name).filter(u => isTimedtext(u) && u.includes('pot='));
    for (const u of signed) {
      try {
        const r = await origFetch(u, { credentials: 'include' });
        s = parseAnyCaptions(await r.text());
        if (s.length >= 8) return { snippets: s, source: 'signed-refetch' };
      } catch {}
    }

    // Layer 1: caption track baseUrls.
    const tracks = rankTracks(pr?.captions?.playerCaptionsTracklistRenderer?.captionTracks || []);
    if (!tracks.length) errors.push('no captionTracks listed');
    for (const track of tracks) {
      const useTlang = track.languageCode && track.languageCode !== 'en';
      for (const fmt of ['json3', 'srv3', '']) {
        try {
          const url = withFmt(track.baseUrl, fmt) + (useTlang ? '&tlang=en' : '');
          const r = await origFetch(url, { credentials: 'include' });
          if (!r.ok) continue;
          s = parseAnyCaptions(await r.text());
          if (s.length) return { snippets: s, source: 'timedtext-' + (fmt || 'xml') };
        } catch {}
      }
    }
    if (tracks.length) errors.push(`timedtext: ${tracks.length} tracks empty`);

    // Layer 2: ask the player to turn captions on, then wait for its request.
    if (tracks.length) {
      try {
        const p = document.getElementById('movie_player');
        const v = document.querySelector('video');
        if (v) { v.muted = true; try { await v.play(); } catch {} }
        try { p?.loadModule?.('captions'); } catch {}
        try { p?.setOption?.('captions', 'track', { languageCode: tracks[0].languageCode }); } catch {}
        try { p?.toggleSubtitlesOn?.(); } catch {}
        for (let i = 0; i < 16; i++) {
          await sleep(500);
          s = bestCaptured();
          if (s.length >= 8) break;
        }
        try { p?.unloadModule?.('captions'); } catch {}
        if (v) v.pause();
        if (s.length) return { snippets: s, source: 'captured-after-toggle' };
        errors.push('player caption request not seen');
      } catch (e) {
        errors.push('caption toggle: ' + (e?.message || e));
      }
    }

    // Layer 3: InnerTube.
    try {
      s = await fetchTranscriptInnerTube(pr);
      return { snippets: s, source: 'innertube' };
    } catch (e) {
      errors.push('innertube: ' + (e?.message || e));
    }

    throw new Error(`Couldn't get a transcript (${errors.join(' | ')}). The video may have no captions.`);
  }

  // ==========================================================================
  //   Player prep + frame capture
  // ==========================================================================
  const video = () => document.querySelector('video.html5-main-video') || document.querySelector('video');

  function hideChrome() {
    const STYLE_ID = 'fp-hide-chrome';
    if (document.getElementById(STYLE_ID)) return;
    const s = document.createElement('style');
    s.id = STYLE_ID;
    s.textContent = `
      /* page chrome that can sit over or push the player */
      ytm-mobile-topbar-renderer, header.mobile-topbar-header, #header-bar,
      ytm-pivot-bar-renderer, ytm-mealbar-promo-renderer, ytm-upsell-dialog-renderer,
      ytm-consent-bump-v2-renderer, .mealbar-promo-renderer, ytm-statement-banner-renderer,
      ytd-masthead, #masthead-container, ytd-popup-container {
        display: none !important;
      }
      /* in-player chrome (mobile + desktop class names) */
      .player-controls-background, .player-controls-content, .player-controls-top,
      .player-controls-middle, .player-controls-bottom, .player-controls-background-container,
      .ytp-unmute, .ytp-cued-thumbnail-overlay, .ytp-spinner, .ytp-caption-window-container,
      .caption-window, .ytmCuedOverlayHost, .ytm-autonav-bar, ytm-custom-control,
      .ytp-chrome-top, .ytp-chrome-bottom, .ytp-gradient-top, .ytp-gradient-bottom,
      .ytp-pause-overlay, .ytp-watermark, .ytp-bezel, .ytp-large-play-button,
      .ytp-ce-element, .ytp-endscreen-content, .ytp-paid-content-overlay,
      .ytp-suggested-action, .iv-branding, .annotation {
        visibility: hidden !important;
        opacity: 0 !important;
        pointer-events: none !important;
      }
    `;
    (document.head || document.documentElement).appendChild(s);
  }

  function restoreUi() {
    document.getElementById('fp-hide-chrome')?.remove();
    return true;
  }

  function isAdShowing() {
    return !!document.querySelector('.ad-showing, .ad-interrupting, .ytp-ad-player-overlay, .ytp-ad-text');
  }

  async function preflight() {
    const v = video();
    if (!v) return { ok: false, reason: 'No video element on the page yet.' };
    if (isAdShowing()) return { ok: false, reason: 'An ad is playing. Tap "Skip" in the player if you can.' };

    v.muted = true;
    v.playsInline = true;
    try { document.getElementById('movie_player')?.setPlaybackQualityRange?.('hd1080', 'hd1080'); } catch {}
    if (v.readyState < 2) {
      try { await v.play(); } catch {}
      for (let i = 0; i < 20 && v.readyState < 2; i++) await sleep(400);
      v.pause();
    }
    if (v.readyState < 2) return { ok: false, reason: "Video isn't ready yet — it may still be buffering." };

    window.scrollTo(0, 0);
    const r = v.getBoundingClientRect();
    if (r.width < 100 || r.height < 60) return { ok: false, reason: 'Video player is hidden or too small.' };
    return { ok: true, duration: v.duration };
  }

  function brightnessOf(ctx, w, h) {
    const d = ctx.getImageData(0, 0, w, h).data;
    let sum = 0, n = 0;
    for (let i = 0; i < d.length; i += 4 * 37) { sum += (d[i] + d[i + 1] + d[i + 2]) / 3; n++; }
    return n ? sum / n : 0;
  }

  /** Seek to t, hide overlays, then try a direct canvas grab of the frame.
   *  Always returns the on-screen video rect so Swift can fall back to a
   *  WKWebView snapshot when the canvas is blocked (cross-origin taint). */
  async function seekAndPrepare(t) {
    const v = video();
    if (!v) throw new Error('Video element disappeared.');
    hideChrome();
    v.pause();
    window.scrollTo(0, 0);

    await new Promise((resolve, reject) => {
      const safeT = Math.min(Math.max(0.1, t), (v.duration || t + 1) - 0.5);
      if (Math.abs(v.currentTime - safeT) < 0.05) return resolve();
      const timer = setTimeout(() => { cleanup(); reject(new Error(`Seek to ${t}s timed out.`)); }, 10000);
      const onSeeked = () => { cleanup(); resolve(); };
      const onError = () => { cleanup(); reject(new Error('Video errored during seek.')); };
      const cleanup = () => {
        v.removeEventListener('seeked', onSeeked);
        v.removeEventListener('error', onError);
        clearTimeout(timer);
      };
      v.addEventListener('seeked', onSeeked, { once: true });
      v.addEventListener('error', onError, { once: true });
      try { v.currentTime = safeT; } catch (e) { cleanup(); reject(e); }
    });
    await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
    await sleep(150);

    const r = v.getBoundingClientRect();
    const out = {
      x: r.left, y: r.top, w: r.width, h: r.height,
      currentTime: v.currentTime,
      canvasB64: null, canvasBrightness: null, canvasError: null,
    };

    try {
      const vw = v.videoWidth, vh = v.videoHeight;
      if (!vw || !vh) throw new Error('video has no dimensions');
      const scale = Math.min(1, 1280 / vw);
      const cw = Math.round(vw * scale), ch = Math.round(vh * scale);
      const c = document.createElement('canvas');
      c.width = cw; c.height = ch;
      const ctx = c.getContext('2d');
      ctx.drawImage(v, 0, 0, cw, ch);
      out.canvasBrightness = brightnessOf(ctx, cw, ch);   // throws if tainted
      out.canvasB64 = c.toDataURL('image/jpeg', 0.88).split(',')[1];
    } catch (e) {
      out.canvasError = String(e?.message || e);
    }
    return out;
  }

  const api = { readPlayerData, fetchTranscript, preflight, seekAndPrepare, restoreUi, isAdShowing };

  window.__fp = {
    async call(name, args) {
      try {
        if (!api[name]) throw new Error(`unknown function ${name}`);
        const value = await api[name](...(args || []));
        return JSON.stringify({ ok: true, value });
      } catch (e) {
        return JSON.stringify({ ok: false, error: String(e?.message || e) });
      }
    },
  };
})();
