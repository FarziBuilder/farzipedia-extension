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
  //   Video only. The app shows this page in a 16:9 frame while it works, so
  //   cover the rest of YouTube's mobile site (header, title, comments, popups:
  //   all inside ytm-app) with the player, pinned to fill the view. ytm-app is
  //   made invisible, not removed, so the page lays out and behaves exactly as
  //   before. Player controls stay, so "Skip ad" works.
  //
  //   Sized with 100vw/100vh, the video sat too low in the app's web view
  //   (black band on top, bottom cut off). So sizes come from inset: 0, and
  //   the <video> itself is pinned over the player's own inline size and
  //   offset, letterboxed with object-fit.
  // ==========================================================================
  (function videoOnly() {
    const s = document.createElement('style');
    s.id = 'fp-video-only';
    s.textContent = `
      ytm-app { visibility: hidden !important; pointer-events: none !important; }
      #global-loader, #watch7-content, .ytp-unmute { display: none !important; }
      /* captions the transcript step switches on; the player still fetches them */
      .ytp-caption-window-container, .caption-window { visibility: hidden !important; opacity: 0 !important; }
      html, body { background: #000 !important; overflow: hidden !important; margin: 0 !important; }
      #player-container-id {
        position: fixed !important; inset: 0 !important; width: auto !important; height: auto !important;
        min-height: 0 !important; max-height: none !important; padding: 0 !important; margin: 0 !important;
        transform: none !important; z-index: 2147483647 !important; background: #000 !important;
        visibility: visible !important; pointer-events: auto !important;
      }
      #player-container-id #player, #movie_player, #movie_player .html5-video-container {
        position: absolute !important; inset: 0 !important; width: auto !important; height: auto !important;
        padding: 0 !important; margin: 0 !important; transform: none !important;
      }
      #movie_player video {
        position: absolute !important; left: 0 !important; top: 0 !important;
        width: 100% !important; height: 100% !important; object-fit: contain !important;
        transform: none !important; margin: 0 !important;
      }
    `;
    document.documentElement.appendChild(s);
  })();

  // ==========================================================================
  //   Passive timedtext capture. YouTube now signs caption URLs with a
  //   per-session token, so the most reliable transcript source is the
  //   player's own caption request. Hook fetch + XHR before YouTube's
  //   scripts run and keep every /api/timedtext response.
  // ==========================================================================
  const captured = [];
  const isTimedtext = (u) => typeof u === 'string' && u.includes('/api/timedtext');
  // Keep every request in resource timing: the default 250-entry buffer fills
  // up on a YouTube page and would hide the player's caption URL.
  try { performance.setResourceTimingBufferSize(2000); } catch {}

  // Bound, so our own direct calls don't throw "Illegal invocation".
  const origFetch = window.fetch.bind(window);
  window.fetch = function (input, init) {
    const p = origFetch.apply(this, arguments);
    try {
      const url = (input && input.url) || String(input || '');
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
  //   Caption parsing (from the extension, v0.5.4)
  // ==========================================================================
  /** Set (or, for null/'', delete) query params on a URL. */
  function withQuery(baseUrl, params) {
    const u = new URL(baseUrl, location.href);
    for (const [k, v] of Object.entries(params)) {
      if (v == null || v === '') u.searchParams.delete(k);
      else u.searchParams.set(k, v);
    }
    return u.toString();
  }

  /** Decode the HTML entities YouTube uses in caption XML and page titles.
   * One pass, so "&amp;lt;" stays "&lt;" instead of being decoded twice. */
  function decodeHtmlEntities(s) {
    const named = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ' };
    return (s || '').replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, ent) => {
      if (ent[0] === '#') {
        const hex = ent[1] === 'x' || ent[1] === 'X';
        const cp = parseInt(ent.slice(hex ? 2 : 1), hex ? 16 : 10);
        return cp >= 0 && cp <= 0x10ffff ? String.fromCodePoint(cp) : m;
      }
      return named[ent.toLowerCase()] ?? m;
    });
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

  /** A caption URL's language: the translation target if any, else the track's. */
  function langOf(u) {
    try {
      const q = new URL(u, location.href).searchParams;
      return q.get('tlang') || q.get('lang') || '';
    } catch { return ''; }
  }

  /** The fullest caption response the player fetched, English first. */
  function bestCaptured() {
    let best = [], bestScore = 0;
    for (const c of captured) {
      const s = parseAnyCaptions(c.text);
      const score = s.length + (/^en\b/i.test(langOf(c.url)) ? 1e6 : 0);
      if (s.length && score > bestScore) { best = s; bestScore = score; }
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

  /** Caption URLs the page has requested for this video, oldest first. */
  function timedtextUrls() {
    const vid = new URLSearchParams(location.search).get('v') || '';
    const urls = captured.map(c => c.url)
      .concat(performance.getEntriesByType('resource').map(e => e.name))
      .filter(u => {
        if (!isTimedtext(u)) return false;
        const v = new URL(u, location.href).searchParams.get('v');
        return !vid || !v || v === vid;
      });
    return [...new Set(urls)];
  }

  /**
   * Port of the extension's fetchTranscriptViaPlayer() (v0.5.3/v0.5.4), made
   * sturdier for the mobile player. /api/timedtext only answers requests that
   * carry a proof-of-origin ("pot") token, which only the page's own player
   * can mint. The token isn't tied to a language, so: get the player to make
   * one signed caption request (any track), then rewrite that URL to the best
   * track — English first, else translated to English — and fetch it as
   * json3. Waiting for the player to request the best track itself isn't
   * enough: muted autoplay switches on the first track in the list (often
   * Arabic), and the player skips the request for a track it has cached.
   */
  async function fetchTranscriptViaPlayer() {
    const player = document.getElementById('movie_player');
    if (!player || typeof player.loadModule !== 'function') throw new Error('no #movie_player with a loadModule API');
    // The caption and pot machinery only wakes up once playback has started.
    const v = video();
    if (v && v.paused) { v.muted = true; try { await v.play(); } catch {} }

    player.loadModule('captions');
    let tracklist = [];
    for (let i = 0; i < 12 && !tracklist.length; i++) {
      try { tracklist = player.getOption('captions', 'tracklist', { includeAsr: true }) || []; } catch {}
      if (!tracklist.length) { try { tracklist = player.getOption('captions', 'tracklist') || []; } catch {} }
      if (!tracklist.length) await sleep(250);
    }
    const track = rankTracks(tracklist)[0] || null;
    // Selecting a track makes the player fetch it, with a pot, unless cached.
    if (track) { try { player.setOption('captions', 'track', track); } catch {} }

    // On iOS the captions module can sit idle with a track selected and
    // nothing requested (it may expect captions from the SABR stream).
    // Reloading the module and selecting the language again makes the player
    // fetch the track from /api/timedtext, so do that if nothing shows up.
    const reload = async () => {
      try { player.unloadModule('captions'); } catch {}
      await sleep(300);
      try { player.loadModule('captions'); } catch {}
      await sleep(300);
      if (track) { try { player.setOption('captions', 'track', { languageCode: track.languageCode }); } catch {} }
    };
    // When the player answers, its signed request comes within a few seconds. In
    // testing, when none came early, waiting the old 20 s didn't help, but a page
    // reload (which the app does next) did. So give up after 12 s.
    const signed = () => timedtextUrls().filter(u => new URL(u, location.href).searchParams.get('pot'));
    for (let i = 0; i < 24 && !signed().length; i++) {
      if (i === 6 || i === 14) {
        if (v && v.paused) { try { await v.play(); } catch {} }
        await reload();
      }
      await sleep(500);
    }
    const urls = signed().reverse().slice(0, 3);
    const where = `${tracklist.length} tracks, best ${track ? track.languageCode + (track.kind === 'asr' ? ' (auto)' : '') : 'none'}`;
    if (!urls.length) {
      throw new Error(`no signed caption request from the player in 12s (${where}, ${timedtextUrls().length} unsigned)`);
    }

    // For each signed URL: first rewritten to the best track, then as it was.
    // A request made around an ad can come back empty, so try a few.
    let lastError = '';
    for (const url of urls) {
      const variants = [];
      if (track) {
        variants.push({ lang: track.languageCode, kind: track.kind === 'asr' ? 'asr' : null, name: null,
                        fmt: 'json3', tlang: /^en\b/i.test(track.languageCode) ? null : 'en' });
      }
      variants.push({ fmt: 'json3', tlang: /^en\b/i.test(langOf(url)) ? null : 'en' });
      for (const params of variants) {
        const r = await origFetch(withQuery(url, params), { credentials: 'include' });
        const body = r.ok ? await r.text() : '';
        const s = parseAnyCaptions(body);
        if (s.length) return s;
        lastError = r.ok ? `empty response (${body.length} bytes)` : `HTTP ${r.status}`;
      }
    }
    throw new Error(`${lastError}; ${where}, ${urls.length} signed request${urls.length > 1 ? 's' : ''} tried`);
  }

  /** Layers: player captions (pot-aware) → whatever the player fetched → timedtext baseUrls → InnerTube. */
  async function fetchTranscript() {
    const errors = [];
    const pr = playerResponse();
    if (!pr) throw new Error('Player data disappeared.');

    // Layer 0: the player's own caption fetch, best track first.
    let s = [];
    try {
      s = await fetchTranscriptViaPlayer();
      if (s.length >= 8) return { snippets: s, source: 'player-pot' };
      errors.push(`player: only ${s.length} snippets`);
    } catch (e) {
      errors.push('player: ' + (e?.message || e));
    }

    // Layer 1: any caption response the player fetched (maybe not English).
    s = bestCaptured();
    if (s.length >= 8) return { snippets: s, source: 'captured' };

    // Layer 2: caption track baseUrls. Without a pot token these come back
    // empty now, so only try the best few instead of every translation.
    const tracks = rankTracks(pr?.captions?.playerCaptionsTracklistRenderer?.captionTracks || []);
    if (!tracks.length) errors.push('no captionTracks listed');
    for (const track of tracks.slice(0, 3)) {
      const useTlang = track.languageCode && track.languageCode !== 'en';
      for (const fmt of ['json3', 'srv3', '']) {
        try {
          const url = withQuery(track.baseUrl, { fmt, ...(useTlang ? { tlang: 'en' } : {}) });
          const r = await origFetch(url, { credentials: 'include' });
          if (!r.ok) continue;
          s = parseAnyCaptions(await r.text());
          if (s.length) return { snippets: s, source: 'timedtext-' + (fmt || 'xml') };
        } catch {}
      }
    }
    if (tracks.length) errors.push(`timedtext: best ${Math.min(3, tracks.length)} of ${tracks.length} tracks empty`);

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

  /** True while an ad holds the player. Given the real video's length, also
   *  catches ads the class names miss: during an ad the <video> element plays
   *  the ad, so its duration doesn't match (mid-roll ads start when a seek
   *  crosses an ad break). */
  function isAdShowing(expectedDuration) {
    if (document.querySelector('.ad-showing, .ad-interrupting, .ytp-ad-player-overlay, .ytp-ad-text, ' +
                               '.ytp-ad-preview-container, .ytp-ad-skip-button-container, .ytp-skip-ad-button')) return true;
    const v = video();
    return !!(expectedDuration > 0 && v && isFinite(v.duration) && v.duration > 0 &&
              Math.abs(v.duration - expectedDuration) > 3);
  }

  async function preflight() {
    const v = video();
    if (!v) return { ok: false, reason: 'No video element on the page yet.' };
    if (isAdShowing()) return { ok: false, reason: 'An ad is playing. Tap "Skip" in the player if you can.' };

    v.muted = true;
    v.playsInline = true;
    // 720p: frames are scaled to 1280 px wide anyway, and each seek then loads
    // about half the data it would at 1080p.
    try { document.getElementById('movie_player')?.setPlaybackQualityRange?.('hd720', 'hd720'); } catch {}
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

  /** iOS app only: iOS suspends the page's media while the app is in the
   *  background, and afterwards seeks never fire 'seeked'. A short muted play
   *  restarts the media pipeline. */
  async function wake() {
    const v = video();
    if (!v) return false;
    v.muted = true;
    v.playsInline = true;
    try { await v.play(); } catch {}
    for (let i = 0; i < 10 && v.readyState < 3; i++) await sleep(200);
    await sleep(300);
    v.pause();
    return v.readyState >= 2;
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

    const seekStart = performance.now();
    let nudged = false;
    await new Promise((resolve, reject) => {
      const safeT = Math.min(Math.max(0.1, t), (v.duration || t + 1) - 0.5);
      if (Math.abs(v.currentTime - safeT) < 0.05) return resolve();
      // In testing most seeks took 0.1-2 s, a nudged one up to 8 s, and a stuck one never
      // finished but the retry after wake() took well under a second. So give up at 6 s.
      const timer = setTimeout(() => { cleanup(); reject(new Error(`Seek to ${t}s timed out.`)); }, 6000);
      // A paused player now and then never loads the new position, and the seek sits
      // until the timeout (then wake() and a retry). Most seeks finish in about a
      // second, so after 2 s play muted for a moment to get its media moving.
      const nudge = setTimeout(() => { nudged = true; v.muted = true; v.play().catch(() => {}); }, 2000);
      const onSeeked = () => { cleanup(); resolve(); };
      const onError = () => { cleanup(); reject(new Error('Video errored during seek.')); };
      const cleanup = () => {
        v.removeEventListener('seeked', onSeeked);
        v.removeEventListener('error', onError);
        clearTimeout(timer);
        clearTimeout(nudge);
      };
      v.addEventListener('seeked', onSeeked, { once: true });
      v.addEventListener('error', onError, { once: true });
      try { v.currentTime = safeT; } catch (e) { cleanup(); reject(e); }
    });
    const seekMs = Math.round(performance.now() - seekStart);
    if (nudged) v.pause();
    await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
    await sleep(150);

    const r = v.getBoundingClientRect();
    const out = {
      x: r.left, y: r.top, w: r.width, h: r.height,
      currentTime: v.currentTime,
      canvasB64: null, canvasBrightness: null, canvasError: null,
      seekMs, nudged,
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
      out.canvasB64 = c.toDataURL('image/jpeg', 0.82).split(',')[1];
    } catch (e) {
      out.canvasError = String(e?.message || e);
    }
    return out;
  }

  const api = { readPlayerData, fetchTranscript, preflight, seekAndPrepare, restoreUi, isAdShowing, wake };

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
