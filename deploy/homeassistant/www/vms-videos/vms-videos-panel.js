/*
 * VMS Videos - YouTube-style test page for Home Assistant (custom panel), v2.
 * Shows the VMS camera devices as "channels" and their event clips as videos.
 * Data comes only through the Home Assistant Frigate integration (websocket + signed proxy URLs).
 * No external libraries, no build step. Registered in configuration.yaml under panel_custom.
 *
 * v2 (30 Nov 2026): camera cards are built once and updated in place (no flashing pictures),
 * background refresh only redraws the video grid when the list changed, camera row is a
 * horizontal strip, thumbnails use the full camera frame, layout follows the page width
 * (container queries), Home Assistant icons and locale, no technical ids on screen.
 */
const DEFAULTS = {
  instance_id: "frigate",
  exclude_cameras: [],
  page_size: 24,
};

const LABEL_TITLES = {
  person: "Person detected",
  car: "Car detected",
  motorcycle: "Motorcycle detected",
  bicycle: "Bicycle detected",
  dog: "Dog detected",
  cat: "Cat detected",
  license_plate: "Number plate seen",
  face: "Face seen",
};

const RANGES = [
  { id: "today", label: "Today", word: "today" },
  { id: "24h", label: "Last 24 hours", word: "in 24 hours" },
  { id: "7d", label: "Last 7 days", word: "in 7 days" },
];

const AVATAR_COLORS = ["#e53935", "#1e88e5", "#43a047", "#fb8c00", "#8e24aa", "#00897b"];
const RECORDING_DELAY = 90; // seconds a finished clip may still be waiting for its recording to be written

const esc = (s) =>
  String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

const cap = (s) => String(s || "").replace(/_/g, " ").replace(/\b\w/g, (c) => c.toUpperCase());

class VmsVideosPanel extends HTMLElement {
  constructor() {
    super();
    this.attachShadow({ mode: "open" });
    this._state = {
      view: "home", // home | channel | watch
      camera: null,
      label: null,
      range: "today",
      search: "",
      limit: DEFAULTS.page_size,
      events: [],
      loading: false,
      error: null,
      current: null,
      counts: {},
    };
    this._signed = new Map(); // path -> Promise<signed path>
    this._coverage = {}; // camera -> [[start,end],...] or null (unknown)
    this._stack = [];
    this._snapTick = 0;
    this._gridKey = "";
  }

  /* ---------- Home Assistant properties ---------- */
  set hass(hass) {
    const first = !this._hass;
    this._hass = hass;
    if (first) {
      this._renderShell();
      // Wait one turn so Home Assistant can also hand over `panel` (our config) before the first load.
      setTimeout(() => this._load(), 0);
      this._startTimer();
    } else {
      this._queueLive();
    }
  }

  set narrow(n) {
    this._narrow = n;
    const btn = this.shadowRoot.querySelector(".menu");
    if (btn) btn.hidden = !n;
  }

  set panel(p) {
    this._cfg = { ...DEFAULTS, ...((p && p.config) || {}) };
  }

  get cfg() {
    return this._cfg || DEFAULTS;
  }

  connectedCallback() {
    if (this._hass) this._startTimer();
  }

  disconnectedCallback() {
    clearInterval(this._timer);
    this._timer = null;
    if (this._visHandler) {
      document.removeEventListener("visibilitychange", this._visHandler);
      this._visHandler = null;
    }
  }

  _startTimer() {
    if (!this._timer) this._timer = setInterval(() => this._tick(), 10000);
  }

  /* ---------- data ---------- */
  _cameras() {
    const hass = this._hass;
    const ex = this.cfg.exclude_cameras || [];
    const list = Object.values(hass.entities || {})
      .filter((e) => e.platform === "frigate" && e.entity_id.startsWith("camera."))
      .map((e) => {
        const cam = e.entity_id.slice(7);
        const st = hass.states[e.entity_id];
        const dev = e.device_id && hass.devices ? hass.devices[e.device_id] : null;
        const name = (dev && (dev.name_by_user || dev.name)) || (st && st.attributes.friendly_name) || cap(cam);
        return { cam, entity_id: e.entity_id, name, state: st ? st.state : "unavailable", picture: st && st.attributes.entity_picture };
      })
      .filter((c) => !ex.includes(c.cam) && c.state !== "unavailable")
      .sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true }));
    list.forEach((c, i) => {
      c.color = AVATAR_COLORS[i % AVATAR_COLORS.length];
      const m = c.name.match(/(\d+)\s*$/);
      c.initials = (c.name[0] || "?").toUpperCase() + (m ? m[1] : ((c.name.split(" ")[1] || "")[0] || ""));
      const motion = hass.states[`binary_sensor.${c.cam}_motion`];
      c.motion = !!motion && motion.state === "on";
      const people = hass.states[`sensor.${c.cam}_person_count`];
      const n = people ? parseInt(people.state, 10) : NaN;
      c.people = Number.isFinite(n) ? n : 0;
    });
    return list;
  }

  _camera(cam) {
    return this._cameras().find((c) => c.cam === cam) || { cam, name: cap(cam), color: "#777", initials: "?" };
  }

  _range() {
    return RANGES.find((r) => r.id === this._state.range) || RANGES[0];
  }

  _after() {
    const now = new Date();
    if (this._state.range === "today") return Math.floor(new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime() / 1000);
    if (this._state.range === "24h") return Math.floor(Date.now() / 1000) - 86400;
    return Math.floor(Date.now() / 1000) - 7 * 86400;
  }

  _ws(msg) {
    return this._hass.callWS(msg).then((r) => (typeof r === "string" ? JSON.parse(r) : r));
  }

  _sign(path) {
    if (!this._signed.has(path)) {
      const p = this._ws({ type: "auth/sign_path", path, expires: 3600 }).then((r) => r.path);
      p.catch(() => this._signed.delete(path));
      this._signed.set(path, p);
      // Signed links expire after an hour; forget them after 50 minutes.
      setTimeout(() => this._signed.delete(path), 50 * 60 * 1000);
    }
    return this._signed.get(path);
  }

  /** Load videos. silent = background refresh: no loading state, redraw the grid only if the list changed. */
  async _load(silent = false) {
    const s = this._state;
    const token = (this._loadToken = (this._loadToken || 0) + 1);
    if (!silent) {
      s.loading = true;
      s.error = null;
      this._render();
    }
    const inst = this.cfg.instance_id;
    const cams = this._cameras().map((c) => c.cam);
    const wanted = s.camera ? [s.camera] : cams;
    let events = s.events;
    let error = null;
    try {
      const msg = { type: "frigate/events/get", instance_id: inst, after: this._after(), limit: s.limit, has_clip: true };
      if (wanted.length) msg.cameras = wanted;
      if (s.label) msg.labels = [s.label];
      events = ((await this._ws(msg)) || []).filter((e) => cams.includes(e.camera));
      await this._loadCoverage(events);
    } catch (err) {
      const raw = String((err && (err.message || err.code)) || err || "");
      error = /instance|not.?found|unavailable|connect/i.test(raw)
        ? "The VMS is not reachable right now. Start the VMS, wait a minute, then reload this page."
        : `Could not load videos from the VMS (${raw.replace(/frigate/gi, "VMS")}).`;
      if (!silent) events = [];
    }
    if (token !== this._loadToken) return; // a newer load started meanwhile
    s.events = events;
    s.error = silent && error ? s.error : error;
    s.loading = false;
    if (silent) {
      if (s.view !== "watch") this._renderGrid();
    } else {
      this._render();
    }
    this._loadCounts();
  }

  async _loadCoverage(events) {
    const inst = this.cfg.instance_id;
    const byCam = {};
    events.forEach((e) => {
      const end = e.end_time || Date.now() / 1000;
      const b = (byCam[e.camera] = byCam[e.camera] || [Infinity, 0]);
      b[0] = Math.min(b[0], e.start_time);
      b[1] = Math.max(b[1], end);
    });
    await Promise.all(
      Object.entries(byCam).map(async ([cam, [a, b]]) => {
        try {
          const rec = await this._ws({ type: "frigate/recordings/get", instance_id: inst, camera: cam, after: Math.floor(a) - 10, before: Math.ceil(b) + 10 });
          this._coverage[cam] = (rec || []).map((r) => [r.start_time, r.end_time]);
        } catch (err) {
          this._coverage[cam] = null; // unknown - let the player try
        }
      })
    );
  }

  /** false only when we are sure there is no recording for a finished clip. */
  _hasVideo(e) {
    const now = Date.now() / 1000;
    if (!e.end_time || now - e.end_time < RECORDING_DELAY) return true; // still running or recording not written yet
    const cov = this._coverage[e.camera];
    if (!cov) return true;
    return cov.some(([a, b]) => a < e.end_time && b > e.start_time);
  }

  async _loadCounts() {
    const inst = this.cfg.instance_id;
    const counts = {};
    await Promise.all(
      this._cameras().map(async (c) => {
        try {
          const ev = await this._ws({ type: "frigate/events/get", instance_id: inst, cameras: [c.cam], after: this._after(), limit: 1000, has_clip: true });
          counts[c.cam] = { n: ev.length, last: ev.length ? ev[0].start_time : null };
        } catch (err) {
          counts[c.cam] = null;
        }
      })
    );
    this._state.counts = counts;
    this._updateCameras();
  }

  /* ---------- formatting ---------- */
  _lang() {
    return (this._hass && this._hass.locale && this._hass.locale.language) || undefined;
  }

  _sub(e) {
    const s = e.sub_label;
    if (!s) return "";
    return Array.isArray(s) ? s[0] || "" : String(s);
  }

  _title(e) {
    const sub = this._sub(e);
    const plate = e.data && e.data.recognized_license_plate;
    if (e.label === "door") return `Door ${sub || "changed"}`;
    let t = LABEL_TITLES[e.label] || `${cap(e.label)} detected`;
    if (e.label === "person" && sub) t = `${cap(sub)} recognised`;
    if (plate) t += ` · ${plate}`;
    else if (sub && e.label !== "person") t += ` · ${sub}`;
    return t;
  }

  _score(e) {
    const v = (e.data && (e.data.top_score ?? e.data.score)) ?? e.top_score ?? e.score;
    return v != null ? `${Math.round(v * 100)}%` : "";
  }

  _duration(e) {
    if (!e.end_time) return "LIVE";
    const d = Math.max(1, Math.round(e.end_time - e.start_time));
    return `${Math.floor(d / 60)}:${String(d % 60).padStart(2, "0")}`;
  }

  _ago(ts) {
    const d = Math.max(0, Date.now() / 1000 - ts);
    if (d < 60) return "just now";
    if (d < 3600) return `${Math.floor(d / 60)} min ago`;
    if (d < 86400) {
      const h = Math.floor(d / 3600);
      return `${h} hour${h > 1 ? "s" : ""} ago`;
    }
    const days = Math.floor(d / 86400);
    return `${days} day${days > 1 ? "s" : ""} ago`;
  }

  _when(ts) {
    return new Date(ts * 1000).toLocaleString(this._lang(), { day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit", second: "2-digit" });
  }

  _visible() {
    const q = this._state.search.trim().toLowerCase();
    if (!q) return this._state.events;
    return this._state.events.filter((e) =>
      [this._title(e), this._camera(e.camera).name, e.label, this._sub(e)].join(" ").toLowerCase().includes(q)
    );
  }

  _countText(c) {
    const k = this._state.counts[c.cam];
    if (k === undefined) return "…";
    if (k === null) return "";
    const word = this._range().word;
    return `${k.n} video${k.n === 1 ? "" : "s"} ${word}${k.last ? ` · last ${this._ago(k.last)}` : ""}`;
  }

  _badgesHtml(c) {
    const rec = c.state === "recording";
    return [
      rec ? `<span class="badge rec"><ha-icon icon="mdi:record"></ha-icon>REC</span>` : `<span class="badge idle">${esc(cap(c.state))}</span>`,
      c.motion ? `<span class="badge motion"><ha-icon icon="mdi:motion-sensor"></ha-icon>Motion</span>` : "",
      c.people > 0 ? `<span class="badge people"><ha-icon icon="mdi:account"></ha-icon>${c.people}</span>` : "",
    ].join("");
  }

  _snapUrl(c) {
    if (!c.picture) return "";
    return `${c.picture}${c.picture.includes("?") ? "&" : "?"}_=${this._snapTick}`;
  }

  /** Swap an <img> to a new URL only after the new picture has loaded (no grey flash). */
  _swapImg(img, url) {
    if (!img || !url || img.dataset.want === url) return;
    img.dataset.want = url;
    if (!img.getAttribute("src")) {
      img.src = url;
      return;
    }
    const pre = new Image();
    pre.onload = () => {
      if (img.dataset.want === url) img.src = url;
    };
    pre.src = url;
  }

  /* ---------- rendering ---------- */
  _renderShell() {
    this.shadowRoot.innerHTML = `
      <style>${STYLES}</style>
      <div class="wrap">
        <div class="top">
          <button class="icon menu" data-act="menu" title="Menu" aria-label="Menu" ${this._narrow ? "" : "hidden"}><ha-icon icon="mdi:menu"></ha-icon></button>
          <button class="icon back" data-act="back" title="Back" aria-label="Back" hidden><ha-icon icon="mdi:arrow-left"></ha-icon></button>
          <div class="brand" data-act="home">VMS Videos</div>
          <label class="search"><input type="search" placeholder="Search videos" aria-label="Search videos"><span class="search-icon"><ha-icon icon="mdi:magnify"></ha-icon></span></label>
          <select class="range" aria-label="Time range">${RANGES.map((r) => `<option value="${r.id}">${r.label}</option>`).join("")}</select>
        </div>
        <div class="body"></div>
      </div>`;
    const root = this.shadowRoot;
    root.addEventListener("click", (ev) => this._onClick(ev));
    root.addEventListener("keydown", (ev) => {
      if ((ev.key === "Enter" || ev.key === " ") && ev.target.matches && ev.target.matches(".card")) {
        ev.preventDefault();
        this._onClick(ev);
      }
    });
    root.querySelector("input").addEventListener("input", (ev) => {
      this._state.search = ev.target.value;
      if (this._state.view === "watch") this._back();
      else this._renderGrid();
    });
    root.querySelector(".range").addEventListener("change", (ev) => {
      this._state.range = ev.target.value;
      this._state.limit = this.cfg.page_size;
      this._state.counts = {};
      this._load();
    });
  }

  _render() {
    const s = this._state;
    const body = this.shadowRoot.querySelector(".body");
    if (!body) return;
    this.shadowRoot.querySelector(".back").hidden = s.view === "home";
    if (s.view === "watch" && s.current) {
      this._pageKey = "";
      this._gridKey = "";
      this._liveCard = null;
      body.innerHTML = this._watchHtml();
      this._startPlayer();
      return;
    }
    // Same page (only filters changed): keep the header - and the live video - and redraw the list only.
    const pageKey = `${s.view}:${s.camera || ""}`;
    if (pageKey === this._pageKey && body.querySelector(".grid")) {
      this._renderGrid();
      return;
    }
    this._pageKey = pageKey;
    this._gridKey = "";
    this._camKey = "";
    this._liveCard = null;
    body.innerHTML = `
      ${s.view === "channel" ? `<div class="channel"></div>` : `<h2 class="section">Cameras</h2><div class="cams"></div>`}
      <div class="chips"></div>
      <div class="error" hidden></div>
      <h2 class="section">${s.view === "channel" ? "Videos" : "Latest videos"}</h2>
      <div class="grid"></div>
      <div class="more"></div>`;
    if (s.view === "channel") this._buildChannelHeader();
    this._updateCameras();
    this._renderGrid();
  }

  _chipsHtml() {
    const s = this._state;
    const chips = [`<button class="chip ${!s.label && (s.view === "channel" || !s.camera) ? "on" : ""}" data-act="chip-all">All</button>`];
    if (s.view !== "channel") {
      this._cameras().forEach((c) => chips.push(`<button class="chip ${s.camera === c.cam ? "on" : ""}" data-act="chip-cam" data-cam="${esc(c.cam)}">${esc(c.name)}</button>`));
    }
    const labels = new Set(["person", "car", "motorcycle"]);
    s.events.forEach((e) => labels.add(e.label));
    if (s.label) labels.add(s.label);
    [...labels].forEach((l) => chips.push(`<button class="chip ${s.label === l ? "on" : ""}" data-act="chip-label" data-label="${esc(l)}">${esc(cap(l))}</button>`));
    return chips.join("");
  }

  /** Camera strip: build the cards once, afterwards only update text, badges and pictures. */
  _updateCameras() {
    const s = this._state;
    if (s.view === "channel") return this._updateChannelHeader();
    const box = this.shadowRoot.querySelector(".cams");
    if (!box) return;
    const cams = this._cameras();
    const key = cams.map((c) => c.cam).join(",");
    if (!cams.length) {
      box.innerHTML = `<div class="empty">No cameras yet. They appear once Home Assistant is connected to the VMS.</div>`;
      this._camKey = "";
      return;
    }
    if (key !== this._camKey) {
      this._camKey = key;
      box.innerHTML = cams
        .map(
          (c) => `
          <div class="card cam" data-act="channel" data-cam="${esc(c.cam)}" tabindex="0" role="button" aria-label="${esc(c.name)}">
            <div class="thumb"><img alt=""><div class="badges"></div></div>
            <div class="meta">
              <div class="avatar" style="background:${c.color}">${esc(c.initials)}</div>
              <div><div class="title">${esc(c.name)}</div><div class="sub count"></div></div>
            </div>
          </div>`
        )
        .join("");
      this._setupCardLive(box);
    }
    cams.forEach((c) => {
      const card = box.querySelector(`.card[data-cam="${CSS.escape(c.cam)}"]`);
      if (!card) return;
      const badges = this._badgesHtml(c);
      const b = card.querySelector(".badges");
      if (b.dataset.html !== badges) {
        b.dataset.html = badges;
        b.innerHTML = badges;
      }
      card.querySelector(".count").textContent = this._countText(c);
      this._swapImg(card.querySelector("img"), this._snapUrl(c));
      const player = card.querySelector("ha-camera-stream");
      const st = this._hass.states[c.entity_id];
      if (player && st && player.stateObj?.state !== st.state) player.stateObj = st;
    });
  }

  /**
   * Live video on the home camera cards, with Home Assistant's <ha-camera-stream>.
   * To keep the load down, a card only streams while it is on screen and the browser tab is visible;
   * 5 s after it scrolls away (or the tab is hidden) its stream is stopped. The snapshot stays underneath.
   */
  _setupCardLive(box) {
    if (this._cardObserver) this._cardObserver.disconnect();
    if (!this._visHandler) {
      this._visHandler = () => {
        const cards = this.shadowRoot.querySelectorAll(".cams .card.cam");
        if (document.hidden) cards.forEach((card) => this._stopCardLive(card, 0));
        else if (this._cardObserver) cards.forEach((card) => { this._cardObserver.unobserve(card); this._cardObserver.observe(card); });
      };
      document.addEventListener("visibilitychange", this._visHandler);
    }
    this._cardObserver = new IntersectionObserver(
      (entries) =>
        entries.forEach((en) => {
          if (en.isIntersecting && !document.hidden) this._startCardLive(en.target);
          else this._stopCardLive(en.target, 5000);
        }),
      { threshold: 0.3 }
    );
    box.querySelectorAll(".card.cam").forEach((card) => this._cardObserver.observe(card));
  }

  async _startCardLive(card) {
    clearTimeout(card._stopTimer);
    if (card.querySelector("ha-camera-stream")) return;
    const st = this._hass.states[`camera.${card.dataset.cam}`];
    if (!st || st.state === "unavailable") return;
    const ok = await Promise.race([
      customElements.whenDefined("ha-camera-stream").then(() => true),
      new Promise((res) => setTimeout(() => res(false), 5000)),
    ]);
    if (!ok || !card.isConnected || card.querySelector("ha-camera-stream")) return;
    const player = document.createElement("ha-camera-stream");
    player.stateObj = st;
    player.muted = true;
    player.controls = false;
    player.fitMode = "cover";
    player.className = "card-live";
    card.querySelector(".thumb").insertBefore(player, card.querySelector(".badges"));
  }

  _stopCardLive(card, delay) {
    clearTimeout(card._stopTimer);
    card._stopTimer = setTimeout(() => card.querySelector("ha-camera-stream")?.remove(), delay);
  }

  _buildChannelHeader() {
    const box = this.shadowRoot.querySelector(".channel");
    const c = this._camera(this._state.camera);
    box.innerHTML = `
      <div class="live"><img class="live-snap" alt=""><span class="live-tag"><ha-icon icon="mdi:access-point"></ha-icon>LIVE</span></div>
      <div class="chan-meta">
        <div class="avatar big" style="background:${c.color}">${esc(c.initials)}</div>
        <div>
          <div class="chan-name">${esc(c.name)}</div>
          <div class="chan-line"><span class="badges inline"></span><span class="sub count"></span></div>
        </div>
      </div>`;
    this._updateChannelHeader();
    this._mountLive(c);
  }

  /**
   * Live video: Home Assistant's own camera player <ha-camera-stream> (the one in the camera dialog).
   * It picks WebRTC or HLS itself, through the VMS restream, and gets its connection from Home
   * Assistant (Lit context) - we only hand it the camera's state. The snapshot stays underneath.
   */
  async _mountLive(c) {
    const box = this.shadowRoot.querySelector(".channel .live");
    if (!box || !c.entity_id) return;
    const defined = await Promise.race([
      customElements.whenDefined("ha-camera-stream").then(() => true),
      new Promise((res) => setTimeout(() => res(false), 5000)),
    ]);
    if (!defined || this._state.view !== "channel" || this._state.camera !== c.cam || !box.isConnected) return;
    const player = document.createElement("ha-camera-stream");
    player.stateObj = this._hass.states[c.entity_id];
    player.muted = true;
    player.controls = true;
    player.fitMode = "contain";
    player.classList.add("live-card");
    box.appendChild(player);
    this._liveCard = player;
  }

  _updateChannelHeader() {
    const box = this.shadowRoot.querySelector(".channel");
    if (!box) return;
    const c = this._camera(this._state.camera);
    const badges = this._badgesHtml(c);
    const b = box.querySelector(".badges");
    if (b.dataset.html !== badges) {
      b.dataset.html = badges;
      b.innerHTML = badges;
    }
    box.querySelector(".count").textContent = this._countText(c);
    this._swapImg(box.querySelector(".live-snap"), this._snapUrl(c));
    const st = c.entity_id && this._hass.states[c.entity_id];
    // Hand over a new state only when it really changed, so the stream is not restarted.
    if (this._liveCard && st && this._liveCard.stateObj !== st && this._liveCard.stateObj?.state !== st.state) this._liveCard.stateObj = st;
  }

  _renderGrid() {
    const root = this.shadowRoot;
    const grid = root.querySelector(".grid");
    if (!grid) return;
    const s = this._state;
    const chips = root.querySelector(".chips");
    const chipsHtml = this._chipsHtml();
    if (chips && chips.dataset.html !== chipsHtml) {
      chips.dataset.html = chipsHtml;
      chips.innerHTML = chipsHtml;
    }
    const errBox = root.querySelector(".error");
    if (errBox) {
      errBox.hidden = !s.error;
      errBox.textContent = s.error || "";
    }
    const more = root.querySelector(".more");
    if (s.loading && !s.events.length) {
      this._gridKey = "loading";
      grid.innerHTML = Array.from({ length: 8 }, () => `<div class="card skel"><div class="thumb"></div><div class="line"></div><div class="line short"></div></div>`).join("");
      if (more) more.innerHTML = "";
      return;
    }
    const list = this._visible();
    const key = list.map((e) => `${e.id}:${e.end_time ? 1 : 0}:${this._hasVideo(e) ? 1 : 0}`).join("|") + `#${s.view}`;
    if (key !== this._gridKey) {
      this._gridKey = key;
      grid.innerHTML = list.length
        ? list.map((e) => this._videoCardHtml(e, s.view === "channel")).join("")
        : `<div class="empty">${s.search ? "No loaded videos match your search." : "No videos for this selection."}</div>`;
      this._fillThumbs(grid);
    } else {
      // Same list: only refresh the "x min ago" texts.
      grid.querySelectorAll(".card.video").forEach((card) => {
        const e = list.find((x) => x.id === card.dataset.id);
        if (e) card.querySelector(".sub").textContent = this._details(e, s.view === "channel");
      });
    }
    if (more) more.innerHTML = s.events.length >= s.limit ? `<button class="btn" data-act="more">${s.loading ? "Loading…" : "Load more"}</button>` : "";
  }

  _details(e, inChannel) {
    return [inChannel ? "" : this._camera(e.camera).name, this._score(e), this._ago(e.start_time)].filter(Boolean).join(" · ");
  }

  _videoCardHtml(e, noAvatar = false, compact = false) {
    const c = this._camera(e.camera);
    const ok = this._hasVideo(e);
    return `
      <div class="card video ${compact ? "compact" : ""}" data-act="watch" data-id="${esc(e.id)}" tabindex="0" role="button" aria-label="${esc(this._title(e))}">
        <div class="thumb"><img data-thumb="${esc(e.id)}" data-snap="${e.has_snapshot ? 1 : 0}" alt="">
          <span class="dur ${e.end_time ? "" : "live"}">${this._duration(e)}</span>
          ${ok ? "" : `<span class="novideo"><ha-icon icon="mdi:video-off"></ha-icon>No video</span>`}
        </div>
        <div class="meta">
          ${noAvatar || compact ? "" : `<div class="avatar" style="background:${c.color}">${esc(c.initials)}</div>`}
          <div><div class="title">${esc(this._title(e))}</div><div class="sub">${esc(this._details(e, noAvatar && !compact))}</div></div>
        </div>
      </div>`;
  }

  /**
   * Thumbnails: the full camera frame (event snapshot resized to 270 px high, ~25 KB) fetched with the
   * logged-in session - Home Assistant's signed links drop the `height` option. Falls back to the
   * small object crop. Pictures are kept in memory as object URLs (max 300, oldest released first).
   */
  _snapThumb(id) {
    this._thumbCache = this._thumbCache || new Map();
    if (!this._thumbCache.has(id)) {
      const p = this._hass
        .fetchWithAuth(`/api/frigate/${this.cfg.instance_id}/snapshot/${encodeURIComponent(id)}?bbox=0&height=270`)
        .then((r) => {
          if (!r.ok) throw new Error(`HTTP ${r.status}`);
          return r.blob();
        })
        .then((b) => URL.createObjectURL(b));
      p.catch(() => this._thumbCache.delete(id));
      this._thumbCache.set(id, p);
      if (this._thumbCache.size > 300) {
        const [oldId, oldP] = this._thumbCache.entries().next().value;
        this._thumbCache.delete(oldId);
        oldP.then((u) => setTimeout(() => URL.revokeObjectURL(u), 60000)).catch(() => {});
      }
    }
    return this._thumbCache.get(id);
  }

  async _fillThumbs(root) {
    if (!root) return;
    const inst = this.cfg.instance_id;
    const imgs = [...root.querySelectorAll("img[data-thumb]")];
    await Promise.all(
      imgs.map(async (img) => {
        const id = img.dataset.thumb;
        try {
          img.src = img.dataset.snap === "1" ? await this._snapThumb(id) : await this._sign(`/api/frigate/${inst}/thumbnail/${id}`);
        } catch (err) {
          try {
            img.src = await this._sign(`/api/frigate/${inst}/thumbnail/${id}`);
          } catch (err2) {
            /* leave grey */
          }
        }
      })
    );
  }

  _watchHtml() {
    const e = this._state.current;
    const c = this._camera(e.camera);
    const ok = this._hasVideo(e);
    const sub = this._sub(e);
    const facts = [
      ["Camera", c.name],
      ["Started", this._when(e.start_time)],
      ["Event length", e.end_time ? `${Math.max(1, Math.round(e.end_time - e.start_time))} s` : "still running"],
      ["Object", cap(e.label)],
      ["Score", this._score(e)],
      sub ? [e.label === "person" ? "Recognised" : "Detail", sub] : null,
      e.data && e.data.recognized_license_plate ? ["Number plate", e.data.recognized_license_plate] : null,
      e.zones && e.zones.length ? ["Zones", e.zones.map(cap).join(", ")] : null,
    ].filter(Boolean);
    const next = this._visible().filter((x) => x.id !== e.id).slice(0, 12);
    return `
      <div class="watch">
        <div class="main">
          <div class="player">${ok ? `<video controls autoplay muted playsinline></video>` : ""}
            <div class="player-msg" ${ok ? "hidden" : ""}>No video was recorded for this time. The VMS was not recording when this was detected.</div></div>
          <h1 class="wtitle">${esc(this._title(e))}</h1>
          <div class="wmeta">
            <div class="wchan" data-act="channel" data-cam="${esc(c.cam)}" role="button" tabindex="0">
              <div class="avatar" style="background:${c.color}">${esc(c.initials)}</div>
              <div><div class="title">${esc(c.name)}</div><div class="sub">${this._ago(e.start_time)}</div></div>
            </div>
            <div class="actions">
              <button class="btn" data-act="snapshot" data-id="${esc(e.id)}" ${e.has_snapshot ? "" : "disabled"}><ha-icon icon="mdi:image"></ha-icon>Snapshot</button>
              <button class="btn" data-act="download" data-id="${esc(e.id)}" ${ok ? "" : "disabled"}><ha-icon icon="mdi:download"></ha-icon>Download clip</button>
            </div>
          </div>
          <div class="desc">${facts.map(([k, v]) => `<div><b>${esc(k)}</b><span>${esc(v)}</span></div>`).join("")}</div>
        </div>
        <div class="side"><h3>Up next</h3>${next.map((x) => this._videoCardHtml(x, true, true)).join("") || `<div class="empty">No other videos.</div>`}</div>
      </div>`;
  }

  async _startPlayer() {
    const e = this._state.current;
    const root = this.shadowRoot;
    this._fillThumbs(root.querySelector(".side"));
    const video = root.querySelector("video");
    const msg = root.querySelector(".player-msg");
    if (!video) return;
    const fail = (text) => {
      video.remove();
      msg.hidden = false;
      msg.textContent = text;
    };
    video.addEventListener("error", () =>
      fail(e.end_time ? "This video could not be played. The VMS may not have a recording for this time." : "This clip is still being recorded. Try again in a minute.")
    );
    try {
      video.src = await this._sign(`/api/frigate/${this.cfg.instance_id}/notifications/${e.id}/clip.mp4`);
    } catch (err) {
      fail("Could not get a playback link from Home Assistant.");
    }
  }

  /* ---------- live updates ---------- */
  _queueLive() {
    // Home Assistant calls `hass` on every state change; update camera info at most every 2 s.
    if (this._liveQueued) return;
    this._liveQueued = true;
    setTimeout(() => {
      this._liveQueued = false;
      this._updateCameras();
    }, 2000);
  }

  _tick() {
    this._snapTick++;
    this._updateCameras();
    const s = this._state;
    // Look for new videos every minute on the list pages (not while watching or searching).
    if (this._snapTick % 6 === 0 && s.view !== "watch" && !s.search) this._load(true);
  }

  /* ---------- navigation ---------- */
  _go(view, opts = {}) {
    const s = this._state;
    this._stack.push({ view: s.view, camera: s.camera, current: s.current, label: s.label, scroll: this._getScroll() });
    s.view = view;
    if ("camera" in opts) s.camera = opts.camera;
    if ("current" in opts) s.current = opts.current;
    if (view === "channel") s.label = null;
    if (view !== "watch") {
      s.limit = this.cfg.page_size;
      this._load();
    } else {
      this._render();
    }
    this._setScroll(0);
  }

  // Home Assistant scrolls the whole document for custom panels (not the panel element itself).
  _getScroll() {
    return (document.scrollingElement || document.documentElement).scrollTop || this.scrollTop || 0;
  }

  _setScroll(y) {
    this.scrollTop = y;
    (document.scrollingElement || document.documentElement).scrollTop = y;
  }

  _back() {
    const prev = this._stack.pop();
    if (!prev) return;
    const s = this._state;
    const needsLoad = prev.view !== "watch" && (s.view !== "watch" || prev.camera !== s.camera || prev.label !== s.label);
    Object.assign(s, { view: prev.view, camera: prev.camera, current: prev.current, label: prev.label });
    if (needsLoad) this._load();
    else this._render();
    // Restore the scroll position once the list has been drawn again.
    setTimeout(() => this._setScroll(prev.scroll || 0), needsLoad ? 600 : 0);
  }

  async _onClick(ev) {
    const el = ev.target.closest("[data-act]");
    if (!el) return;
    const act = el.dataset.act;
    const s = this._state;
    if (act === "menu") {
      this.dispatchEvent(new Event("hass-toggle-menu", { bubbles: true, composed: true }));
    } else if (act === "back") {
      this._back();
    } else if (act === "home") {
      this._stack = [];
      Object.assign(s, { view: "home", camera: null, label: null, search: "" });
      this.shadowRoot.querySelector("input").value = "";
      this._load();
    } else if (act === "channel") {
      if (s.view === "channel" && s.camera === el.dataset.cam) return;
      this._go("channel", { camera: el.dataset.cam });
    } else if (act === "watch") {
      const e = s.events.find((x) => x.id === el.dataset.id);
      if (!e) return;
      if (s.view === "watch") {
        s.current = e;
        this._render();
        this._setScroll(0);
      } else {
        this._go("watch", { current: e });
      }
    } else if (act === "chip-all") {
      s.label = null;
      if (s.view !== "channel") s.camera = null;
      this._load();
    } else if (act === "chip-cam") {
      s.camera = s.camera === el.dataset.cam ? null : el.dataset.cam;
      this._load();
    } else if (act === "chip-label") {
      s.label = s.label === el.dataset.label ? null : el.dataset.label;
      this._load();
    } else if (act === "more") {
      s.limit += this.cfg.page_size;
      this._load(true);
      el.textContent = "Loading…";
    } else if (act === "snapshot" || act === "download") {
      const file = act === "snapshot" ? "snapshot.jpg" : "clip.mp4";
      const url = await this._sign(`/api/frigate/${this.cfg.instance_id}/notifications/${el.dataset.id}/${file}`);
      window.open(url, "_blank");
    }
  }
}

const STYLES = `
:host { display:block; height:100%; overflow:auto; background:var(--primary-background-color); color:var(--primary-text-color);
  font-family:var(--ha-font-family-body, var(--paper-font-body1_-_font-family, Roboto, sans-serif)); }
* { box-sizing:border-box; }
[hidden] { display:none !important; }
button { font:inherit; color:inherit; }
ha-icon { display:inline-flex; }
.wrap { container-type:inline-size; min-height:100%; }

/* top bar */
.top { position:sticky; top:0; z-index:2; display:flex; align-items:center; gap:12px; padding:0 16px; height:56px;
  background:var(--app-header-background-color, var(--primary-background-color)); color:var(--app-header-text-color, var(--primary-text-color));
  border-bottom:1px solid var(--app-header-border-bottom, var(--divider-color)); }
.icon { flex:none; background:none; border:0; width:40px; height:40px; border-radius:50%; cursor:pointer; display:inline-flex;
  align-items:center; justify-content:center; --mdc-icon-size:24px; }
.icon:hover { background:rgba(127,127,127,.15); }
.brand { font-size:20px; font-weight:500; cursor:pointer; white-space:nowrap; }
.search { flex:1 1 auto; min-width:0; max-width:600px; margin:0 auto; display:flex; height:40px; border:1px solid var(--divider-color);
  border-radius:20px; overflow:hidden; background:var(--card-background-color, var(--primary-background-color)); }
.search:focus-within { border-color:var(--primary-color); }
.search input { flex:1 1 auto; min-width:0; width:100%; border:0; padding:0 16px; background:transparent; color:var(--primary-text-color);
  font-size:15px; outline:none; }
.search-icon { flex:none; display:flex; align-items:center; padding:0 18px; border-left:1px solid var(--divider-color);
  background:rgba(127,127,127,.08); color:var(--secondary-text-color); --mdc-icon-size:22px; }
.range { flex:none; height:36px; border:1px solid var(--divider-color); border-radius:18px; padding:0 10px;
  background:var(--card-background-color, var(--primary-background-color)); color:var(--primary-text-color); font:inherit; font-size:14px; }

/* page */
.body { padding:4px 24px 40px; }
.section { font-size:18px; font-weight:500; margin:20px 0 12px; }
.chips { display:flex; gap:8px; overflow-x:auto; padding:16px 0 4px; scrollbar-width:none; }
.chip { flex:none; border:0; border-radius:8px; padding:6px 12px; background:rgba(127,127,127,.15); cursor:pointer; white-space:nowrap; font-size:14px; font-weight:500; }
.chip:hover { background:rgba(127,127,127,.25); }
.chip.on { background:var(--primary-text-color); color:var(--primary-background-color); }

/* camera strip: one row, scrolls sideways when it does not fit */
.cams { display:grid; grid-auto-flow:column; grid-auto-columns:minmax(220px, 1fr); gap:16px; overflow-x:auto;
  scroll-snap-type:x mandatory; padding-bottom:6px; scrollbar-width:thin; }
.cams .card { scroll-snap-align:start; }
.cams .empty { grid-column:1 / -1; }

.grid { display:grid; gap:28px 16px; grid-template-columns:repeat(auto-fill, minmax(260px, 1fr)); }
.card { cursor:pointer; outline:none; min-width:0; }
.card:focus-visible .thumb { box-shadow:0 0 0 3px var(--primary-color); }
.thumb { position:relative; aspect-ratio:16/9; border-radius:12px; overflow:hidden; background:rgba(127,127,127,.2); }
.thumb img { width:100%; height:100%; object-fit:cover; display:block; transition:transform .2s; }
.thumb img:not([src]) { visibility:hidden; }
.card.video:hover .thumb img { transform:scale(1.03); }
.dur { position:absolute; right:6px; bottom:6px; background:rgba(0,0,0,.8); color:#fff; font-size:12px; font-weight:500; padding:1px 5px; border-radius:4px; }
.dur.live { background:#e53935; }
.novideo { position:absolute; left:6px; bottom:6px; display:inline-flex; align-items:center; gap:3px; background:rgba(40,40,40,.9); color:#fff;
  font-size:12px; padding:1px 6px; border-radius:4px; --mdc-icon-size:14px; }
.badges { position:absolute; left:8px; top:8px; display:flex; gap:6px; }
.badges.inline { position:static; display:inline-flex; vertical-align:middle; margin-right:8px; }
.badge { display:inline-flex; align-items:center; gap:2px; font-size:12px; font-weight:500; padding:2px 6px; border-radius:4px; color:#fff; --mdc-icon-size:13px; }
.badge.rec { background:#e53935; } .badge.idle { background:#616161; } .badge.motion { background:#fb8c00; } .badge.people { background:rgba(0,0,0,.65); }
.meta { display:flex; gap:12px; padding-top:12px; }
.avatar { flex:none; width:36px; height:36px; border-radius:50%; color:#fff; display:flex; align-items:center; justify-content:center; font-weight:600; font-size:14px; }
.avatar.big { width:72px; height:72px; font-size:26px; }
.title { font-size:15px; font-weight:500; line-height:1.35; display:-webkit-box; -webkit-line-clamp:2; -webkit-box-orient:vertical; overflow:hidden; }
.sub { font-size:13px; color:var(--secondary-text-color); margin-top:4px; }
.empty { padding:24px 0; color:var(--secondary-text-color); grid-column:1 / -1; }
.error { padding:12px 16px; margin-top:12px; border-radius:8px; color:var(--error-color, #db4437); background:rgba(219,68,55,.08); }
.more { display:flex; justify-content:center; padding:28px 0 0; }
.btn { display:inline-flex; align-items:center; gap:6px; border:0; border-radius:18px; padding:8px 16px; background:rgba(127,127,127,.15);
  cursor:pointer; font-size:14px; font-weight:500; --mdc-icon-size:18px; }
.btn:hover:not([disabled]) { background:rgba(127,127,127,.28); }
.btn[disabled] { opacity:.45; cursor:default; }
.skel { cursor:default; }
.skel .line { height:14px; margin-top:12px; border-radius:4px; background:rgba(127,127,127,.2); }
.skel .line.short { width:60%; }

/* channel */
.live { position:relative; aspect-ratio:16/9; max-height:62vh; margin:16px auto 0; border-radius:12px; overflow:hidden; background:#000; }
.card-live { position:absolute; inset:0; display:block; pointer-events:none; }
.card-live ~ .badges { z-index:1; }
.live-snap { position:absolute; inset:0; width:100%; height:100%; object-fit:contain; }
.live-card { position:absolute; inset:0; display:flex; align-items:center; justify-content:center; background:#000; }
.live-tag { position:absolute; left:10px; top:10px; z-index:1; display:inline-flex; align-items:center; gap:3px; background:#e53935; color:#fff;
  font-size:12px; font-weight:600; padding:2px 7px; border-radius:4px; --mdc-icon-size:14px; pointer-events:none; }
.chan-meta { display:flex; gap:16px; align-items:center; padding:16px 0 0; }
.chan-name { font-size:26px; font-weight:600; }
.chan-line { margin-top:6px; display:flex; align-items:center; flex-wrap:wrap; }
.chan-line .sub { margin:0; }

/* watch */
.watch { display:flex; gap:24px; padding-top:20px; align-items:flex-start; }
.main { flex:1; min-width:0; }
.player { position:relative; aspect-ratio:16/9; background:#000; border-radius:12px; overflow:hidden; display:flex; align-items:center; justify-content:center; }
.player video { width:100%; height:100%; }
.player-msg { color:#eee; padding:24px; text-align:center; max-width:440px; line-height:1.5; }
.wtitle { font-size:20px; font-weight:600; margin:14px 0 10px; }
.wmeta { display:flex; align-items:center; gap:12px; flex-wrap:wrap; }
.wchan { display:flex; gap:12px; align-items:center; cursor:pointer; }
.wchan .sub { margin-top:2px; }
.actions { margin-left:auto; display:flex; gap:8px; flex-wrap:wrap; }
.desc { margin-top:14px; padding:12px 16px; border-radius:12px; background:rgba(127,127,127,.12);
  display:grid; grid-template-columns:repeat(auto-fill,minmax(180px,1fr)); gap:10px 16px; font-size:14px; }
.desc div { display:flex; flex-direction:column; } .desc b { font-size:12px; color:var(--secondary-text-color); font-weight:500; }
.side { width:380px; flex:none; }
.side h3 { margin:0 0 12px; font-size:16px; font-weight:500; }
.card.compact { display:flex; gap:10px; margin-bottom:10px; }
.card.compact .thumb { width:168px; flex:none; border-radius:8px; }
.card.compact .meta { padding-top:0; min-width:0; }
.card.compact .title { font-size:14px; }

/* follow the page width (not the window), because the sidebar takes space */
@container (max-width: 1100px) {
  .watch { flex-direction:column; } .side { width:100%; }
}
@container (max-width: 600px) {
  .top { gap:8px; padding:0 8px; } .brand { display:none; } .range { max-width:104px; }
  .search-icon { padding:0 12px; }
  .body { padding:4px 12px 32px; }
  .cams { grid-auto-columns:78%; }
  .grid { grid-template-columns:1fr; }
  .actions { margin-left:0; width:100%; }
  .card.compact .thumb { width:140px; }
}
`;

customElements.define("vms-videos-panel", VmsVideosPanel);
