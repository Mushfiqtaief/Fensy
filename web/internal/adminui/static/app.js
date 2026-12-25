(() => {
  'use strict';

  const VIEW_TITLES = {
    overview: 'Overview',
    users: 'Users',
    access: 'Access & GeoIP',
    catalog: 'Catalog Engine',
    audit: 'Audit Log',
  };

  const VIEW_CTAS = {
    overview: { label: 'Push Sync', run: () => triggerBroadcast() },
    users: { label: 'New User', run: () => openUserDialog(null) },
    access: { label: 'Sync GeoIP', run: () => $('geo-sync-btn').click() },
    catalog: { label: 'New Plugin', run: () => { switchCatalogTab('plugins'); openPluginDialog(null); } },
    audit: { label: 'Refresh Logs', run: () => loadAudit() },
  };

  const PLUGIN_TEMPLATES = {
    movie: `id: example.movies
name: Example Movies
version: 1.0.0
category: MOVIE
type: rest-json
base_url: http://example.local:8080
endpoints:
  categories: /api/categories
  list: /api/posts?categoryExact={category}&page={page}&limit={limit}&order=desc
  search: /api/posts?search={query}&page={page}&limit={limit}
  detail: /api/posts/{id}
`,
    livetv: `id: example.livetv
name: Example Live TV
version: 1.0.0
category: LIVETV
type: html-live
base_url: http://tv.example.local
live:
  list_url: /channels
  item_selector: .channel-card
  title_selector: .title
  stream_selector: source
`,
  };

  const state = {
    admin: null,
    view: 'overview',
    catalogTab: 'plugins',
    loaded: {
      users: false,
      access: false,
      plugins: false,
      databases: false,
      crawler: false,
      concord: false,
      audit: false,
    },
    stats: null,
    lastSessionsKey: '',
    users: [],
    userFilter: 'all',
    userSearch: '',
    userSort: { col: 'username', dir: 'ascending' },
    selectedUserIds: new Set(),
    liveSearch: '',
    livePlatform: '',
    liveSort: { col: 'connected_at', dir: 'descending' },
    rules: [],
    geo: null,
    plugins: [],
    pluginSearch: '',
    pluginCat: '',
    databases: [],
    crawler: null,
    crawlerTimer: null,
    concord: null,
    auditFilter: '',
    auditSearch: '',
    auditLogs: [],
    sse: null,
    editingUserId: null,
    editingPluginId: null,
    editingDbFilename: null,
    editingRuleId: null,
    sessionsUserId: null,
    cmdIndex: 0,
    cmdItems: [],
  };

  const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' });
  const $ = (id) => document.getElementById(id);
  const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  }[c]));

  function debounce(fn, ms) {
    let t = null;
    return (...args) => {
      clearTimeout(t);
      t = setTimeout(() => fn(...args), ms);
    };
  }

  // Sonner-style toast with status SVG icon & pause-on-hover
  function toast(message, kind = 'info') {
    const stack = $('toast-stack');
    const el = document.createElement('div');
    el.className = `toast toast-${kind}`;
    const icons = {
      ok: '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M22 11.08V12a10 10 0 1 1-5.93-9.14"/><polyline points="22 4 12 14.01 9 11.01"/></svg>',
      error: '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="10"/><line x1="12" y1="8" x2="12" y2="12"/><line x1="12" y1="16" x2="12.01" y2="16"/></svg>',
      info: '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="10"/><line x1="12" y1="16" x2="12" y2="12"/><line x1="12" y1="8" x2="12.01" y2="8"/></svg>',
    };
    const ico = document.createElement('span');
    ico.className = 'toast-icon';
    ico.innerHTML = icons[kind] || icons.info;
    const text = document.createElement('span');
    text.textContent = message;
    el.append(ico, text);
    stack.appendChild(el);

    let timer = null;
    const dismiss = () => {
      el.classList.add('is-leaving');
      setTimeout(() => el.remove(), 280);
    };
    const schedule = () => { timer = setTimeout(dismiss, 3600); };
    el.addEventListener('mouseenter', () => clearTimeout(timer));
    el.addEventListener('mouseleave', schedule);
    schedule();
  }

  // Animated top-layer dialog exit fallback for browsers without overlay/discrete display transitions
  let _supportsDisplayTransition;
  function canTransitionDisplay() {
    if (_supportsDisplayTransition !== undefined) return _supportsDisplayTransition;
    if (!window.CSS?.supports?.('transition-behavior', 'allow-discrete') || !document.body) return false;
    const probe = document.createElement('div');
    probe.style.cssText = 'transition: display 1s allow-discrete !important; display: block;';
    document.body.appendChild(probe);
    getComputedStyle(probe).display;
    probe.style.display = 'none';
    _supportsDisplayTransition = getComputedStyle(probe).display === 'block';
    probe.remove();
    return _supportsDisplayTransition;
  }

  function supportsTopLayerExit() {
    return window.CSS?.supports?.('overlay', 'auto') && canTransitionDisplay();
  }

  async function closeTopLayer(dialog) {
    if (!dialog || !dialog.open) return;
    if (dialog.classList.contains('modal-instant') || supportsTopLayerExit()) {
      dialog.close();
      return;
    }
    dialog.setAttribute('data-closing', '');
    const anims = dialog.getAnimations({ subtree: true });
    if (anims.length > 0) {
      await Promise.race([
        Promise.allSettled(anims.map((a) => a.finished)),
        new Promise((r) => setTimeout(r, 400)),
      ]);
    }
    if (!dialog.hasAttribute('data-closing')) return;
    dialog.removeAttribute('data-closing');
    dialog.close();
  }

  function formatBytes(bytes) {
    const n = Number(bytes || 0);
    if (n <= 0) return '0 B';
    if (n < 1024) return `${n} B`;
    if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
    if (n < 1024 * 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(2)} MB`;
    return `${(n / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  function formatUptime(sec) {
    const s = Math.max(0, Number(sec || 0));
    const d = Math.floor(s / 86400);
    const h = Math.floor((s % 86400) / 3600);
    const m = Math.floor((s % 3600) / 60);
    if (d > 0) return `${d}d ${h}h`;
    if (h > 0) return `${h}h ${m}m`;
    if (m > 0) return `${m}m ${s % 60}s`;
    return `${s}s`;
  }

  function formatRelative(iso) {
    if (!iso) return 'Never';
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return 'N/A';
    const diff = Math.round((Date.now() - d.getTime()) / 1000);
    if (diff < 0) {
      const ahead = Math.abs(diff);
      if (ahead < 60) return `in ${ahead}s`;
      if (ahead < 3600) return `in ${Math.round(ahead / 60)}m`;
      if (ahead < 86400) return `in ${Math.round(ahead / 3600)}h`;
      return `in ${Math.round(ahead / 86400)}d`;
    }
    if (diff < 45) return 'Just now';
    if (diff < 3600) return `${Math.round(diff / 60)}m ago`;
    if (diff < 86400) return `${Math.round(diff / 3600)}h ago`;
    if (diff < 86400 * 30) return `${Math.round(diff / 86400)}d ago`;
    return d.toLocaleDateString();
  }

  function formatDateTime(iso) {
    if (!iso) return 'N/A';
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return 'N/A';
    return d.toLocaleString(undefined, {
      month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit',
    });
  }

  function shortHash(h) {
    if (!h) return 'pending';
    return String(h).slice(0, 12);
  }

  function initialLetter(name) {
    const clean = String(name || '?').replace(/^auto_/, '').trim();
    return (clean.charAt(0) || '?').toUpperCase();
  }

  async function api(url, opts = {}) {
    const init = {
      credentials: 'same-origin',
      headers: { Accept: 'application/json', ...(opts.headers || {}) },
      ...opts,
    };
    if (opts.body && typeof opts.body === 'object' && !(opts.body instanceof FormData)) {
      init.headers['Content-Type'] = 'application/json';
      init.body = JSON.stringify(opts.body);
    }
    const resp = await fetch(url, init);
    if (resp.status === 401 && !url.endsWith('/api/admin/login')) {
      showLogin();
      throw new Error('Session expired');
    }
    const data = await resp.json().catch(() => ({}));
    if (!resp.ok) {
      throw new Error(data.error || `Request failed (${resp.status})`);
    }
    return data;
  }

  function confirmAction(title, message, confirmLabel = 'Confirm') {
    const dlg = $('confirm-dialog');
    $('confirm-title').textContent = title;
    $('confirm-message').textContent = message;
    $('confirm-accept-btn').textContent = confirmLabel;
    dlg.returnValue = '';
    return new Promise((resolve) => {
      const onClose = () => {
        dlg.removeEventListener('close', onClose);
        const ok = dlg.returnValue === 'confirm';
        dlg.returnValue = '';
        resolve(ok);
      };
      dlg.addEventListener('close', onClose);
      dlg.showModal();
    });
  }

  // Theme Toggle (default dark obsidian; toggles cleanly between dark and light)
  function initThemeToggle() {
    const meta = document.querySelector('meta[name="color-scheme"]');
    const current = () => (meta.getAttribute('content') === 'light' ? 'light' : 'dark');

    $('theme-toggle-btn').addEventListener('click', () => {
      const next = current() === 'dark' ? 'light' : 'dark';
      meta.setAttribute('content', next);
      try {
        localStorage.setItem('fensy_color_scheme', next);
      } catch (_) {}
    });

    window.addEventListener('storage', (e) => {
      if (e.key !== 'fensy_color_scheme') return;
      meta.setAttribute('content', e.newValue === 'light' ? 'light' : 'dark');
    });
  }

  function initDialogHelpers() {
    document.querySelectorAll('[data-close-dialog]').forEach((btn) => {
      btn.addEventListener('click', () => closeTopLayer(btn.closest('dialog')));
    });

    document.querySelectorAll('dialog.modal').forEach((dialog) => {
      dialog.addEventListener('cancel', (e) => {
        if (!dialog.classList.contains('modal-instant') && !supportsTopLayerExit()) {
          e.preventDefault();
          closeTopLayer(dialog);
        }
      });
    });

    if (!('closedBy' in HTMLDialogElement.prototype)) {
      const outside = (e, dialog) => {
        const r = dialog.getBoundingClientRect();
        return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
      };
      for (const dialog of document.querySelectorAll('dialog[closedby="any"]')) {
        let pressedOutside = false;
        dialog.addEventListener('pointerdown', (e) => { pressedOutside = outside(e, dialog); });
        dialog.addEventListener('pointerup', (e) => {
          if (pressedOutside && outside(e, dialog)) closeTopLayer(dialog);
        });
      }
    }
  }

  function setSidebarOpen(open) {
    $('sidebar').classList.toggle('is-open', open);
    $('sidebar-backdrop').hidden = !open;
  }

  function updateTopbarCTA(view) {
    const cta = VIEW_CTAS[view];
    const btn = $('topbar-cta-btn');
    if (!cta) {
      btn.hidden = true;
      return;
    }
    btn.hidden = false;
    btn.textContent = cta.label;
  }

  function switchView(view) {
    if (!VIEW_TITLES[view]) return;
    state.view = view;
    $('view-title').textContent = VIEW_TITLES[view];
    updateTopbarCTA(view);
    setSidebarOpen(false);

    document.querySelectorAll('.nav-item').forEach((btn) => {
      const active = btn.dataset.nav === view;
      btn.classList.toggle('is-active', active);
      if (active) btn.setAttribute('aria-current', 'page');
      else btn.removeAttribute('aria-current');
    });

    document.querySelectorAll('.view').forEach((sec) => {
      const active = sec.id === `view-${view}`;
      sec.hidden = !active;
      sec.classList.toggle('is-active', active);
    });

    updateCrawlerPolling();
    ensureViewData(view);
  }

  function switchCatalogTab(tab) {
    state.catalogTab = tab;
    document.querySelectorAll('[data-catalog-tab]').forEach((btn) => {
      const active = btn.dataset.catalogTab === tab;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-selected', String(active));
    });
    document.querySelectorAll('.catalog-pane').forEach((pane) => {
      const active = pane.id === `catalog-${tab}`;
      pane.hidden = !active;
      pane.classList.toggle('is-active', active);
    });
    updateCrawlerPolling();
    ensureCatalogTabData(tab);
  }

  function ensureViewData(view) {
    if (view === 'overview') {
      loadRecentActivity();
    } else if (view === 'users' && !state.loaded.users) {
      loadUsers();
    } else if (view === 'access' && !state.loaded.access) {
      loadAccessAndGeo();
    } else if (view === 'catalog') {
      ensureCatalogTabData(state.catalogTab);
    } else if (view === 'audit' && !state.loaded.audit) {
      loadAudit();
    }
  }

  function ensureCatalogTabData(tab) {
    if (tab === 'plugins' && !state.loaded.plugins) loadPlugins();
    if (tab === 'databases' && !state.loaded.databases) loadDatabases();
    if (tab === 'crawler' && !state.loaded.crawler) loadCrawler();
    if (tab === 'concord' && !state.loaded.concord) loadConcord();
  }

  function showLogin() {
    closeSSE();
    stopCrawlerPolling();
    state.admin = null;
    $('app-shell').hidden = true;
    $('login-view').hidden = false;
    $('login-password').value = '';
    setTimeout(() => $('login-username').focus(), 20);
  }

  function showApp(admin) {
    state.admin = admin;
    const uname = admin?.username || 'admin';
    $('admin-username').textContent = uname;
    $('admin-avatar').textContent = initialLetter(uname);
    $('login-view').hidden = true;
    $('app-shell').hidden = false;
    updateTopbarCTA(state.view);
    connectSSE();
    loadStats();
    loadRecentActivity();
  }

  async function bootstrap() {
    initThemeToggle();
    initDialogHelpers();
    bindEvents();

    try {
      const data = await api('/api/admin/me');
      showApp(data.admin);
    } catch (_) {
      showLogin();
    }
  }

  function setSSEState(st, label) {
    const pill = $('sse-indicator');
    pill.dataset.state = st;
    $('sse-label').textContent = label;
  }

  function connectSSE() {
    closeSSE();
    setSSEState('connecting', 'Connecting');
    const es = new EventSource('/api/admin/events');
    state.sse = es;

    es.onopen = () => setSSEState('connected', 'Live');
    es.onerror = () => setSSEState('error', 'Reconnecting');
    es.addEventListener('stats', (e) => {
      try {
        const snap = JSON.parse(e.data);
        applyStats(snap);
        setSSEState('connected', 'Live');
      } catch (_) {}
    });
  }

  function closeSSE() {
    if (state.sse) {
      state.sse.close();
      state.sse = null;
    }
  }

  async function loadStats() {
    try {
      const data = await api('/api/admin/stats');
      applyStats(data);
    } catch (_) {}
  }

  function applyStats(snap) {
    state.stats = snap;
    const liveUsers = Number(snap.live_users || 0);
    const liveConns = Number(snap.live_connections || 0);
    $('kpi-live-users').textContent = String(liveUsers);
    $('kpi-live-card').classList.toggle('has-live', liveUsers > 0);
    $('kpi-live-conns').textContent = String(liveConns);
    $('kpi-total-users').textContent = String(snap.total_users ?? 0);
    $('kpi-users-meta').textContent = `${snap.active_users ?? 0} active`;
    $('kpi-active-24h').textContent = String(snap.active_24h ?? 0);
    $('kpi-disabled-meta').textContent = `${snap.disabled_users ?? 0} disabled`;

    const liveBadge = $('nav-badge-live');
    liveBadge.textContent = String(liveUsers);
    liveBadge.hidden = liveUsers === 0;
    $('nav-badge-users').textContent = String(snap.total_users ?? 0);

    const sys = snap.system || {};
    $('health-uptime').textContent = formatUptime(sys.uptime_sec);
    $('health-memory').textContent = formatBytes(sys.mem_alloc_bytes);
    $('health-goroutines').textContent = String(sys.goroutines ?? 0);
    const vaultEl = $('health-vault');
    vaultEl.textContent = sys.vault_fingerprint ? sys.vault_fingerprint.slice(0, 12) : 'None';
    vaultEl.dataset.full = sys.vault_fingerprint || '';
    $('health-ledger').textContent = `Height ${sys.ledger_height ?? 0}`;
    $('health-plugins').textContent = `${sys.plugins_enabled ?? 0} / ${sys.plugins_total ?? 0}`;
    $('health-dbs').textContent = String(sys.hosted_db_count ?? 0);
    $('health-geo').innerHTML = sys.geoip_ready
      ? '<span class="badge badge-ok">Ready</span>'
      : '<span class="badge badge-warn">Not synced</span>';

    renderTelemetryChart(snap.history || []);

    const sessKey = JSON.stringify((snap.sessions || []).map((s) => `${s.conn_id}:${s.last_ping_at}`));
    if (sessKey !== state.lastSessionsKey) {
      state.lastSessionsKey = sessKey;
      renderLiveSessions();
    }
  }

  // Smooth monotone cubic-Bezier SVG path builder
  function smoothPath(pts) {
    if (pts.length === 0) return '';
    if (pts.length === 1) return `M${pts[0][0].toFixed(1)},${pts[0][1].toFixed(1)}`;
    let d = `M${pts[0][0].toFixed(1)},${pts[0][1].toFixed(1)}`;
    for (let i = 0; i < pts.length - 1; i++) {
      const p0 = pts[i];
      const p1 = pts[i + 1];
      const cx = (p0[0] + p1[0]) / 2;
      d += ` C${cx.toFixed(1)},${p0[1].toFixed(1)} ${cx.toFixed(1)},${p1[1].toFixed(1)} ${p1[0].toFixed(1)},${p1[1].toFixed(1)}`;
    }
    return d;
  }

  function renderTelemetryChart(history) {
    const svg = $('telemetry-svg');
    const empty = $('telemetry-empty');
    const tip = $('telemetry-tooltip');

    if (!history.length) {
      svg.innerHTML = '';
      empty.hidden = false;
      $('telemetry-peak').textContent = '0';
      $('telemetry-samples').textContent = '0';
      return;
    }
    empty.hidden = true;

    const W = 680;
    const H = 220;
    const padL = 34;
    const padR = 14;
    const padT = 18;
    const padB = 28;
    const innerW = W - padL - padR;
    const innerH = H - padT - padB;

    const maxVal = Math.max(2, ...history.map((p) => Math.max(p.live_connections || 0, p.live_users || 0)));
    const peak = Math.max(...history.map((p) => p.live_connections || 0));
    $('telemetry-peak').textContent = String(peak);
    $('telemetry-samples').textContent = String(history.length);

    const xFor = (i) => history.length === 1 ? padL + innerW / 2 : padL + (i / (history.length - 1)) * innerW;
    const yFor = (v) => padT + innerH - (v / maxVal) * innerH;

    let grid = '';
    const steps = 4;
    for (let i = 0; i <= steps; i++) {
      const val = Math.round((maxVal * i) / steps);
      const y = yFor(val);
      grid += `<line class="chart-grid-line" x1="${padL}" y1="${y.toFixed(1)}" x2="${W - padR}" y2="${y.toFixed(1)}"/>`;
      grid += `<text class="chart-axis-text" x="${padL - 9}" y="${(y + 3).toFixed(1)}" text-anchor="end">${val}</text>`;
    }

    const connPts = history.map((p, i) => [xFor(i), yFor(p.live_connections || 0)]);
    const userPts = history.map((p, i) => [xFor(i), yFor(p.live_users || 0)]);
    const connLine = smoothPath(connPts);
    const userLine = smoothPath(userPts);
    const areaPath = history.length > 1
      ? `${connLine} L${connPts[connPts.length - 1][0].toFixed(1)},${(padT + innerH).toFixed(1)} L${connPts[0][0].toFixed(1)},${(padT + innerH).toFixed(1)} Z`
      : '';

    const firstLabel = new Date(history[0].timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    const lastLabel = new Date(history[history.length - 1].timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    const xLabels = `<text class="chart-axis-text" x="${padL}" y="${H - 6}">${esc(firstLabel)}</text>`
      + (history.length > 1 ? `<text class="chart-axis-text" x="${W - padR}" y="${H - 6}" text-anchor="end">${esc(lastLabel)}</text>` : '');

    const colW = history.length > 1 ? Math.max(10, innerW / (history.length - 1)) : innerW;
    let dots = '';
    let hits = '';
    history.forEach((p, i) => {
      const x = xFor(i);
      const y = yFor(p.live_connections || 0);
      if (history.length === 1 || i === history.length - 1) {
        dots += `<circle class="chart-dot" cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="4"/>`;
      }
      const hx = Math.max(padL, x - colW / 2);
      hits += `<rect class="chart-hit" data-idx="${i}" x="${hx.toFixed(1)}" y="${padT}" width="${colW.toFixed(1)}" height="${innerH}"/>`;
    });

    const defs = `<defs><linearGradient id="fensyAreaGrad" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="var(--accent)" stop-opacity="0.28"/><stop offset="100%" stop-color="var(--accent)" stop-opacity="0.01"/></linearGradient></defs>`;

    svg.innerHTML = `${defs}${grid}${areaPath ? `<path d="${areaPath}" fill="url(#fensyAreaGrad)"/>` : ''}`
      + `<path class="chart-line-users" d="${userLine}"/>`
      + `<path class="chart-line-conns" d="${connLine}"/>`
      + `${dots}<line id="chart-xhair" class="chart-crosshair" x1="0" y1="${padT}" x2="0" y2="${padT + innerH}" visibility="hidden"/>`
      + `<circle id="chart-hdot" class="chart-hover-dot" cx="0" cy="0" r="4.5" visibility="hidden"/>`
      + `${xLabels}${hits}`;

    const xhair = svg.querySelector('#chart-xhair');
    const hdot = svg.querySelector('#chart-hdot');

    svg.querySelectorAll('.chart-hit').forEach((rect) => {
      rect.addEventListener('mouseenter', () => {
        const idx = Number(rect.dataset.idx);
        const pt = history[idx];
        if (!pt) return;
        const cx = xFor(idx).toFixed(1);
        const cy = yFor(pt.live_connections || 0).toFixed(1);
        xhair.setAttribute('x1', cx);
        xhair.setAttribute('x2', cx);
        xhair.setAttribute('visibility', 'visible');
        hdot.setAttribute('cx', cx);
        hdot.setAttribute('cy', cy);
        hdot.setAttribute('visibility', 'visible');
        const ts = new Date(pt.timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
        tip.textContent = `${ts} | ${pt.live_connections} conns, ${pt.live_users} users`;
        tip.hidden = false;
      });
    });

    svg.onmouseleave = () => {
      tip.hidden = true;
      xhair.setAttribute('visibility', 'hidden');
      hdot.setAttribute('visibility', 'hidden');
    };
  }

  function renderLiveSessions() {
    const tbody = $('live-tbody');
    const all = state.stats?.sessions || [];
    const q = state.liveSearch.trim().toLowerCase();
    const plat = state.livePlatform.toLowerCase();

    let rows = all.filter((s) => {
      if (plat && !(s.platform || '').toLowerCase().includes(plat)) return false;
      if (!q) return true;
      return `${s.username} ${s.display_name} ${s.device_name} ${s.platform} ${s.remote_ip}`.toLowerCase().includes(q);
    });

    const { col, dir } = state.liveSort;
    const factor = dir === 'ascending' ? 1 : -1;
    rows = [...rows].sort((a, b) => {
      if (col === 'connected_at') {
        return factor * (new Date(a.connected_at).getTime() - new Date(b.connected_at).getTime());
      }
      return factor * collator.compare(a[col] || '', b[col] || '');
    });

    if (!rows.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="table-empty">No matching live sessions.</td></tr>';
      return;
    }

    tbody.innerHTML = rows.map((s) => `
      <tr>
        <td>
          <div class="user-cell">
            <span class="row-avatar is-online" aria-hidden="true">${esc(initialLetter(s.username))}</span>
            <div>
              <div class="cell-primary">${esc(s.username)}</div>
              ${s.display_name && s.display_name !== s.username ? `<div class="cell-sub">${esc(s.display_name)}</div>` : ''}
            </div>
          </div>
        </td>
        <td>${esc(s.device_name || 'Unknown')}</td>
        <td><span class="badge">${esc(s.platform || 'unknown')}</span></td>
        <td class="mono">${esc(s.remote_ip || 'N/A')}</td>
        <td class="tabular" title="${esc(formatDateTime(s.connected_at))}">${esc(formatRelative(s.connected_at))}</td>
        <td class="col-actions">
          <button type="button" class="btn btn-danger btn-xs" data-kick-conn="${esc(s.conn_id)}">Kick</button>
        </td>
      </tr>
    `).join('');
  }

  async function loadRecentActivity() {
    try {
      const data = await api('/api/admin/audit?limit=6');
      const list = $('recent-activity-list');
      const logs = data.logs || [];
      if (!logs.length) {
        list.innerHTML = '<li class="activity-empty">No activity recorded yet.</li>';
        return;
      }
      list.innerHTML = logs.map((l) => `
        <li class="activity-item">
          <div class="activity-top">
            <span class="activity-action">${esc(l.action)}</span>
            <span class="activity-time tabular">${esc(formatRelative(l.created_at))}</span>
          </div>
          <div class="activity-meta">${esc(l.actor)}${l.target ? ` -> ${esc(l.target)}` : ''}${l.detail ? ` (${esc(l.detail)})` : ''}</div>
        </li>
      `).join('');
    } catch (_) {}
  }

  // Users View
  async function loadUsers() {
    try {
      const data = await api('/api/admin/users');
      state.users = data.users || [];
      state.loaded.users = true;
      renderUsers();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function isExpiringSoon(u) {
    if (!u.expires_at) return false;
    return new Date(u.expires_at).getTime() - Date.now() <= 7 * 86400 * 1000;
  }

  function getFilteredUsers() {
    const q = state.userSearch.trim().toLowerCase();
    let list = state.users.filter((u) => {
      if (state.userFilter === 'online' && !u.is_online) return false;
      if (state.userFilter === 'auto' && !u.username.startsWith('auto_')) return false;
      if (state.userFilter === 'disabled' && u.is_active) return false;
      if (state.userFilter === 'expiring' && !isExpiringSoon(u)) return false;
      if (!q) return true;
      return `${u.username} ${u.display_name} ${u.note}`.toLowerCase().includes(q);
    });

    const { col, dir } = state.userSort;
    const factor = dir === 'ascending' ? 1 : -1;
    return [...list].sort((a, b) => {
      if (col === 'devices') return factor * ((a.online_connections || 0) - (b.online_connections || 0));
      if (col === 'last_seen') return factor * ((a.last_seen_at ? new Date(a.last_seen_at).getTime() : 0) - (b.last_seen_at ? new Date(b.last_seen_at).getTime() : 0));
      if (col === 'expires') return factor * ((a.expires_at ? new Date(a.expires_at).getTime() : Number.MAX_SAFE_INTEGER) - (b.expires_at ? new Date(b.expires_at).getTime() : Number.MAX_SAFE_INTEGER));
      if (col === 'status') {
        const sa = a.is_online ? '0' : a.is_active ? '1' : '2';
        const sb = b.is_online ? '0' : b.is_active ? '1' : '2';
        return factor * collator.compare(sa, sb);
      }
      return factor * collator.compare(a.username, b.username);
    });
  }

  function updateBulkBar() {
    const n = state.selectedUserIds.size;
    $('bulk-bar').hidden = n === 0;
    $('bulk-selected-count').textContent = String(n);
  }

  function renderUsers() {
    const all = state.users;
    $('uc-all').textContent = String(all.length);
    $('uc-online').textContent = String(all.filter((u) => u.is_online).length);
    $('uc-auto').textContent = String(all.filter((u) => u.username.startsWith('auto_')).length);
    $('uc-disabled').textContent = String(all.filter((u) => !u.is_active).length);
    $('uc-expiring').textContent = String(all.filter(isExpiringSoon).length);

    const rows = getFilteredUsers();
    const tbody = $('users-tbody');
    if (!rows.length) {
      tbody.innerHTML = '<tr><td colspan="7" class="table-empty">No matching accounts. Adjust your filter or create a new user.</td></tr>';
      updateBulkBar();
      return;
    }

    tbody.innerHTML = rows.map((u) => {
      const expired = u.expires_at && new Date(u.expires_at).getTime() < Date.now();
      let badge = '<span class="badge">Active</span>';
      if (!u.is_active) badge = '<span class="badge badge-danger">Disabled</span>';
      else if (expired) badge = '<span class="badge badge-warn">Expired</span>';
      else if (u.is_online) badge = '<span class="badge badge-ok">Online</span>';
      const checked = state.selectedUserIds.has(u.id) ? 'checked' : '';
      return `
        <tr>
          <td class="col-check"><input type="checkbox" class="user-row-check" data-uid="${u.id}" ${checked} aria-label="Select ${esc(u.username)}"></td>
          <td>
            <div class="user-cell">
              <span class="row-avatar ${u.is_online ? 'is-online' : ''}" aria-hidden="true">${esc(initialLetter(u.display_name || u.username))}</span>
              <div>
                <div class="cell-primary mono">${esc(u.username)}</div>
                <div class="cell-sub">${esc(u.display_name || u.note || 'Standard account')}</div>
              </div>
            </div>
          </td>
          <td>${badge}</td>
          <td class="tabular">${u.online_connections || 0} / ${u.max_devices}</td>
          <td class="tabular" title="${esc(formatDateTime(u.last_seen_at))}">${esc(formatRelative(u.last_seen_at))}</td>
          <td class="tabular">${u.expires_at ? esc(u.expires_at.slice(0, 10)) : 'Never'}</td>
          <td class="col-actions">
            <div class="row-actions">
              <button type="button" class="btn btn-ghost btn-xs" data-u-sessions="${u.id}">Sessions</button>
              <button type="button" class="btn btn-ghost btn-xs" data-u-edit="${u.id}">Edit</button>
              <button type="button" class="btn btn-ghost btn-xs" data-u-toggle="${u.id}">${u.is_active ? 'Disable' : 'Enable'}</button>
              <button type="button" class="btn btn-danger btn-xs" data-u-delete="${u.id}">Delete</button>
            </div>
          </td>
        </tr>
      `;
    }).join('');
    updateBulkBar();
  }

  function exportUsersCSV() {
    const rows = getFilteredUsers();
    const header = ['username', 'display_name', 'active', 'online', 'max_devices', 'last_seen_at', 'expires_at', 'note'];
    const csvCell = (v) => `"${String(v ?? '').replace(/"/g, '""')}"`;
    const lines = [header.join(',')];
    rows.forEach((u) => {
      lines.push([
        u.username, u.display_name, u.is_active, u.is_online, u.max_devices,
        u.last_seen_at || '', u.expires_at || '', u.note || '',
      ].map(csvCell).join(','));
    });
    const blob = new Blob([lines.join('\r\n')], { type: 'text/csv;charset=utf-8;' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `fensy-users-${new Date().toISOString().slice(0, 10)}.csv`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    URL.revokeObjectURL(url);
  }

  function openUserDialog(user = null) {
    state.editingUserId = user ? user.id : null;
    $('user-dialog-title').textContent = user ? `Edit ${user.username}` : 'New User';
    $('u-username').value = user ? user.username : '';
    $('u-username').disabled = Boolean(user);
    $('u-display-name').value = user ? (user.display_name || '') : '';
    $('u-password').value = '';
    $('u-password').placeholder = user ? 'Leave blank to keep current' : 'Minimum 4 characters';
    $('u-max-devices').value = user ? user.max_devices : 3;
    $('u-expires').value = user && user.expires_at ? user.expires_at.slice(0, 10) : '';
    $('u-note').value = user ? (user.note || '') : '';
    $('user-form-error').hidden = true;
    $('user-dialog').showModal();
  }

  async function openSessionsDialog(userId) {
    state.sessionsUserId = userId;
    const tbody = $('sessions-tbody');
    tbody.innerHTML = '<tr><td colspan="6" class="table-empty">Loading sessions…</td></tr>';
    $('sessions-subtitle').textContent = '';
    $('sessions-dialog').showModal();
    try {
      const data = await api(`/api/admin/users/${userId}/sessions`);
      const u = data.user || {};
      $('sessions-subtitle').textContent = `${u.username}, max ${u.max_devices} devices`;
      const list = data.sessions || [];
      if (!list.length) {
        tbody.innerHTML = '<tr><td colspan="6" class="table-empty">No recorded sessions.</td></tr>';
        return;
      }
      tbody.innerHTML = list.map((s) => `
        <tr>
          <td>${esc(s.device_name || 'Unknown')}</td>
          <td><span class="badge">${esc(s.platform || 'unknown')}</span></td>
          <td class="mono">${esc(s.ip_address || 'N/A')}</td>
          <td class="tabular">${esc(s.app_version || 'N/A')}</td>
          <td class="tabular">${esc(formatRelative(s.last_seen_at))}</td>
          <td>${s.revoked ? '<span class="badge badge-danger">Revoked</span>' : '<span class="badge badge-ok">Active</span>'}</td>
        </tr>
      `).join('');
    } catch (err) {
      tbody.innerHTML = `<tr><td colspan="6" class="table-empty">${esc(err.message)}</td></tr>`;
    }
  }

  function generatePassword() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
    const arr = new Uint8Array(12);
    crypto.getRandomValues(arr);
    return Array.from(arr, (b) => chars[b % chars.length]).join('');
  }

  // Access & GeoIP
  async function loadAccessAndGeo() {
    try {
      const [rData, gData] = await Promise.all([
        api('/api/admin/access-rules'),
        api('/api/admin/geo/status'),
      ]);
      state.rules = rData.rules || [];
      state.geo = gData;
      state.loaded.access = true;
      renderRules();
      renderGeoStatus();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function renderRules() {
    const rules = state.rules;
    $('rules-count').textContent = `${rules.length} rule${rules.length === 1 ? '' : 's'}`;
    const tbody = $('rules-tbody');
    if (!rules.length) {
      tbody.innerHTML = '<tr><td colspan="5" class="table-empty">No auto-login rules configured yet.</td></tr>';
      return;
    }
    tbody.innerHTML = rules.map((r) => `
      <tr>
        <td><span class="badge badge-accent">${esc(r.rule_type.toUpperCase())}</span></td>
        <td class="mono cell-primary">${esc(r.value)}</td>
        <td>${esc(r.label || 'None')}</td>
        <td>${r.is_enabled ? '<span class="badge badge-ok">Active</span>' : '<span class="badge">Paused</span>'}</td>
        <td class="col-actions">
          <div class="row-actions">
            <button type="button" class="btn btn-ghost btn-xs" data-r-edit="${r.id}">Edit</button>
            <button type="button" class="btn btn-ghost btn-xs" data-r-toggle="${r.id}">${r.is_enabled ? 'Pause' : 'Enable'}</button>
            <button type="button" class="btn btn-danger btn-xs" data-r-delete="${r.id}">Delete</button>
          </div>
        </td>
      </tr>
    `).join('');
  }

  function renderGeoStatus() {
    const g = state.geo;
    if (!g) return;
    $('geo-country-status').textContent = g.country?.loaded ? `Loaded (${formatBytes(g.country.size_bytes)})` : 'Missing';
    $('geo-asn-status').textContent = g.asn?.loaded ? `Loaded (${formatBytes(g.asn.size_bytes)})` : 'Missing';
    $('geo-last-sync').textContent = g.last_sync_at ? formatRelative(g.last_sync_at) : 'Never';
    const errEl = $('geo-last-error');
    if (g.last_sync_error) {
      errEl.textContent = g.last_sync_error;
      errEl.hidden = false;
    } else {
      errEl.hidden = true;
    }
    const s = g.settings || {};
    $('geo-auto-enabled').checked = Boolean(s.auto_sync_enabled);
    $('geo-interval').value = s.sync_interval_hours || 168;
    $('geo-country-url').value = s.country_url || '';
    $('geo-asn-url').value = s.asn_url || '';
  }

  function openRuleDialog(rule) {
    state.editingRuleId = rule.id;
    $('r-edit-value').value = rule.value;
    $('r-edit-label').value = rule.label || '';
    $('r-edit-enabled').checked = Boolean(rule.is_enabled);
    $('rule-form-error').hidden = true;
    $('rule-dialog').showModal();
  }

  // Plugins
  async function loadPlugins() {
    try {
      const data = await api('/api/admin/plugins');
      state.plugins = data.plugins || [];
      state.loaded.plugins = true;
      renderPlugins();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function renderPlugins() {
    const q = state.pluginSearch.trim().toLowerCase();
    const cat = state.pluginCat;
    const rows = state.plugins.filter((p) => {
      if (cat && p.category !== cat) return false;
      if (!q) return true;
      return `${p.id} ${p.name} ${p.category}`.toLowerCase().includes(q);
    });
    const tbody = $('plugins-tbody');
    if (!rows.length) {
      tbody.innerHTML = '<tr><td colspan="7" class="table-empty">No matching plugins found.</td></tr>';
      return;
    }
    tbody.innerHTML = rows.map((p) => `
      <tr>
        <td>
          <div class="cell-primary">${esc(p.name)}</div>
          <div class="cell-sub mono">${esc(p.id)}</div>
        </td>
        <td><span class="badge ${p.category === 'LIVETV' ? 'badge-warn' : 'badge-accent'}">${esc(p.category)}</span></td>
        <td class="tabular">${esc(p.version)}</td>
        <td class="tabular">${p.sort_order}</td>
        <td>${p.is_enabled ? '<span class="badge badge-ok">Enabled</span>' : '<span class="badge">Disabled</span>'}</td>
        <td class="mono">${esc(shortHash(p.sha256))}</td>
        <td class="col-actions">
          <div class="row-actions">
            <button type="button" class="btn btn-ghost btn-xs" data-p-edit="${esc(p.id)}">Edit</button>
            <button type="button" class="btn btn-ghost btn-xs" data-p-toggle="${esc(p.id)}">${p.is_enabled ? 'Disable' : 'Enable'}</button>
            <button type="button" class="btn btn-danger btn-xs" data-p-delete="${esc(p.id)}">Delete</button>
          </div>
        </td>
      </tr>
    `).join('');
  }

  async function openPluginDialog(plugin = null) {
    state.editingPluginId = plugin ? plugin.id : null;
    $('plugin-dialog-title').textContent = plugin ? `Edit ${plugin.name}` : 'New Plugin';
    $('p-category').value = plugin ? plugin.category : 'MOVIE';
    $('p-order').value = plugin ? plugin.sort_order : 0;
    $('p-enabled').checked = plugin ? Boolean(plugin.is_enabled) : true;
    $('p-yaml').value = plugin ? plugin.yaml_content : PLUGIN_TEMPLATES.movie;
    $('plugin-form-error').hidden = true;

    if (!state.loaded.databases) {
      await loadDatabases();
    }
    const sel = $('p-link-db-select');
    sel.innerHTML = '<option value="">Link Hosted DB…</option>'
      + state.databases.map((d) => `<option value="${esc(d.filename)}">${esc(d.display_name || d.filename)}</option>`).join('');
    $('plugin-dialog').showModal();
  }

  // Hosted Databases
  async function loadDatabases() {
    try {
      const data = await api('/api/admin/databases');
      state.databases = data.databases || [];
      state.loaded.databases = true;
      renderDatabases();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function renderDatabases() {
    const tbody = $('db-tbody');
    if (!state.databases.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="table-empty">No hosted databases uploaded yet.</td></tr>';
      return;
    }
    tbody.innerHTML = state.databases.map((d) => {
      const linked = (d.linked_plugins || []).length
        ? d.linked_plugins.map((id) => `<span class="badge">${esc(id)}</span>`).join(' ')
        : '<span class="cell-sub">Unlinked</span>';
      return `
        <tr>
          <td>
            <div class="cell-primary">${esc(d.display_name || d.filename)}</div>
            <div class="cell-sub mono">${esc(d.filename)}</div>
          </td>
          <td>${linked}</td>
          <td class="tabular">${esc(formatBytes(d.size_bytes))}</td>
          <td class="mono">${esc(shortHash(d.sha256))}</td>
          <td class="tabular">${esc(formatRelative(d.updated_at))}</td>
          <td class="col-actions">
            <div class="row-actions">
              <button type="button" class="btn btn-ghost btn-xs" data-db-copy="${esc(d.download_url)}">Copy URL</button>
              <button type="button" class="btn btn-ghost btn-xs" data-db-edit="${esc(d.filename)}">Rename / Edit</button>
              <button type="button" class="btn btn-danger btn-xs" data-db-delete="${esc(d.filename)}">Delete</button>
            </div>
          </td>
        </tr>
      `;
    }).join('');
  }

  function openDbDialog(db) {
    state.editingDbFilename = db.filename;
    $('db-edit-filename').value = db.filename;
    $('db-edit-display').value = db.display_name || '';
    $('db-edit-update-refs').checked = true;
    $('db-form-error').hidden = true;
    $('db-dialog').showModal();
  }

  // Crawler
  async function loadCrawler() {
    try {
      const data = await api('/api/admin/crawler/status');
      state.crawler = data;
      state.loaded.crawler = true;
      renderCrawler();
      updateCrawlerPolling();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function renderCrawler() {
    const c = state.crawler;
    if (!c) return;
    const badge = $('crawler-stage-badge');
    badge.textContent = c.stage || 'idle';
    badge.className = 'badge ' + (c.running ? 'badge-accent' : c.stage === 'error' ? 'badge-danger' : c.stage === 'done' ? 'badge-ok' : '');
    $('crawler-progress-text').textContent = c.progress || 'Ready';
    $('crawler-run-btn').disabled = Boolean(c.running);

    const stages = ['connecting', 'crawling', 'imdb', 'compiling', 'compressing'];
    const curIdx = stages.indexOf(c.stage);
    document.querySelectorAll('#crawler-pipeline li').forEach((li, idx) => {
      li.classList.toggle('is-active', c.running && idx === curIdx);
      li.classList.toggle('is-done', c.stage === 'done' || (curIdx >= 0 && idx < curIdx));
    });

    $('cr-items').textContent = String(c.last_item_count || 0);
    $('cr-cats').textContent = String(c.last_cat_count || 0);
    $('cr-imdb').textContent = String(c.last_imdb_count || 0);
    $('cr-duration').textContent = c.last_duration_ms ? `${(c.last_duration_ms / 1000).toFixed(1)}s` : '0.0s';
    $('cr-size').textContent = c.last_size_bytes ? formatBytes(c.last_size_bytes) : '0 B';
    $('cr-next').textContent = c.next_run_at ? formatRelative(c.next_run_at) : 'Manual';
    $('cr-proxy').textContent = c.active_proxy || 'direct';
    $('cr-last-success').textContent = c.last_success_at ? formatRelative(c.last_success_at) : 'Never';

    const errEl = $('cr-error');
    if (c.last_error) {
      errEl.textContent = c.last_error;
      errEl.hidden = false;
    } else {
      errEl.hidden = true;
    }

    const logBox = $('cr-logs');
    const code = logBox.querySelector('code');
    code.textContent = (c.logs && c.logs.length) ? c.logs.join('\n') : 'No logs yet.';
    if (c.running) logBox.scrollTop = logBox.scrollHeight;

    const s = c.settings || {};
    $('cr-enabled').checked = Boolean(s.enabled);
    $('cr-imdb-enabled').checked = Boolean(s.enable_imdb_enrichment);
    $('cr-base-url').value = s.base_url || '';
    $('cr-output').value = s.output_filename || 'circleftp.db.gz';
    $('cr-interval').value = s.interval_hours || 6;
    $('cr-proxy-override').value = s.proxy_override || '';
    $('cr-max-pages').value = s.max_pages_per_category || 0;
  }

  function stopCrawlerPolling() {
    if (state.crawlerTimer) {
      clearInterval(state.crawlerTimer);
      state.crawlerTimer = null;
    }
  }

  function updateCrawlerPolling() {
    const shouldPoll = state.view === 'catalog' && state.catalogTab === 'crawler' && Boolean(state.crawler?.running);
    if (shouldPoll && !state.crawlerTimer) {
      state.crawlerTimer = setInterval(loadCrawler, 2500);
    } else if (!shouldPoll) {
      stopCrawlerPolling();
    }
  }

  // Concord Core
  async function loadConcord() {
    try {
      const data = await api('/api/admin/mihomo');
      state.concord = data;
      state.loaded.concord = true;
      $('concord-editor').value = data.content || '';
      $('concord-meta').textContent = `Version ${data.version || 0}, SHA-256 ${shortHash(data.sha256)}`;
      $('concord-updated').textContent = data.updated_at ? `Updated ${formatRelative(data.updated_at)}` : 'Never updated';
      updateConcordEditorStats();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function updateConcordEditorStats() {
    const txt = $('concord-editor').value || '';
    const lines = txt ? txt.split('\n').length : 0;
    $('concord-stats').textContent = `${lines} lines, ${formatBytes(new Blob([txt]).size)}`;
  }

  // Audit Log
  async function loadAudit() {
    try {
      const params = new URLSearchParams({ limit: '150' });
      if (state.auditFilter) params.set('action', state.auditFilter);
      if (state.auditSearch.trim()) params.set('search', state.auditSearch.trim());
      const data = await api(`/api/admin/audit?${params}`);
      state.auditLogs = data.logs || [];
      state.loaded.audit = true;
      renderAudit();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function renderAudit() {
    const tbody = $('audit-tbody');
    if (!state.auditLogs.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="table-empty">No matching audit events.</td></tr>';
      return;
    }
    tbody.innerHTML = state.auditLogs.map((l) => `
      <tr>
        <td class="tabular" title="${esc(formatDateTime(l.created_at))}">${esc(formatRelative(l.created_at))}</td>
        <td class="mono">${esc(l.actor)}</td>
        <td><span class="badge badge-accent mono">${esc(l.action)}</span></td>
        <td class="mono">${esc(l.target || 'None')}</td>
        <td>${esc(l.detail || 'None')}</td>
        <td class="mono">${esc(l.ip_address || 'N/A')}</td>
      </tr>
    `).join('');
  }

  // Command Palette
  function getCommands() {
    return [
      { label: 'Go to Overview', hint: '1', run: () => switchView('overview') },
      { label: 'Go to Users', hint: '2', run: () => switchView('users') },
      { label: 'Go to Access & GeoIP', hint: '3', run: () => switchView('access') },
      { label: 'Go to Catalog Engine / Plugins', hint: '4', run: () => { switchView('catalog'); switchCatalogTab('plugins'); } },
      { label: 'Go to Catalog Engine / Hosted Databases', hint: '', run: () => { switchView('catalog'); switchCatalogTab('databases'); } },
      { label: 'Go to Catalog Engine / Automated Crawler', hint: '', run: () => { switchView('catalog'); switchCatalogTab('crawler'); } },
      { label: 'Go to Catalog Engine / Concord Core', hint: '', run: () => { switchView('catalog'); switchCatalogTab('concord'); } },
      { label: 'Go to Audit Log', hint: '5', run: () => switchView('audit') },
      { label: 'Create New User', hint: 'Action', run: () => { switchView('users'); openUserDialog(null); } },
      { label: 'Create New Plugin', hint: 'Action', run: () => { switchView('catalog'); switchCatalogTab('plugins'); openPluginDialog(null); } },
      { label: 'Push Sync to All Live Clients', hint: 'Action', run: () => triggerBroadcast() },
      { label: 'Toggle Light / Dark Theme', hint: 'Theme', run: () => $('theme-toggle-btn').click() },
    ];
  }

  function openCommandPalette() {
    const dlg = $('cmd-dialog');
    $('cmd-input').value = '';
    state.cmdIndex = 0;
    renderCmdList('');
    dlg.showModal();
    $('cmd-input').focus();
  }

  function renderCmdList(query) {
    const q = query.trim().toLowerCase();
    state.cmdItems = getCommands().filter((c) => !q || c.label.toLowerCase().includes(q));
    state.cmdIndex = Math.min(state.cmdIndex, Math.max(0, state.cmdItems.length - 1));
    const list = $('cmd-list');
    if (!state.cmdItems.length) {
      list.innerHTML = '<li class="activity-empty">No matching commands.</li>';
      return;
    }
    list.innerHTML = state.cmdItems.map((c, i) => `
      <li>
        <button type="button" class="cmd-item ${i === state.cmdIndex ? 'is-focused' : ''}" data-cmd-idx="${i}">
          <span>${esc(c.label)}</span>
          <span class="cmd-hint">${esc(c.hint)}</span>
        </button>
      </li>
    `).join('');
  }

  async function triggerBroadcast() {
    try {
      const res = await api('/api/admin/broadcast', { method: 'POST' });
      toast(`Sync event pushed to ${res.notified} live client(s)`, 'ok');
      loadRecentActivity();
    } catch (err) {
      toast(err.message, 'error');
    }
  }

  function bindTableSort(tableId, sortState, rerender) {
    const table = $(tableId);
    table.tHead.querySelectorAll('th[data-sort-col] .sort-btn').forEach((btn) => {
      btn.addEventListener('click', () => {
        const th = btn.closest('th');
        const col = th.dataset.sortCol;
        const nextDir = sortState.col === col && sortState.dir === 'ascending' ? 'descending' : 'ascending';
        sortState.col = col;
        sortState.dir = nextDir;
        table.tHead.querySelectorAll('th').forEach((h) => h.removeAttribute('aria-sort'));
        th.setAttribute('aria-sort', nextDir);
        rerender();
      });
    });
  }

  function bindEvents() {
    // Password visibility toggles
    document.querySelectorAll('[data-toggle-pw]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const input = $(btn.dataset.togglePw);
        if (!input) return;
        const show = input.type === 'password';
        input.type = show ? 'text' : 'password';
        btn.dataset.visible = String(show);
        btn.setAttribute('aria-label', show ? 'Hide password' : 'Show password');
      });
    });

    // Vault copy button with icon feedback
    $('copy-vault-btn').addEventListener('click', async () => {
      const btn = $('copy-vault-btn');
      const val = $('health-vault').dataset.full || $('health-vault').textContent;
      if (!val || val === 'None' || val === 'Pending') return;
      await navigator.clipboard.writeText(val).catch(() => {});
      btn.dataset.copied = 'true';
      toast('Vault fingerprint copied', 'ok');
      setTimeout(() => { btn.dataset.copied = 'false'; }, 1800);
    });

    // Topbar contextual CTA
    $('topbar-cta-btn').addEventListener('click', () => {
      const cta = VIEW_CTAS[state.view];
      if (cta) cta.run();
    });

    // Login
    $('login-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const errEl = $('login-error');
      errEl.hidden = true;
      const btn = $('login-submit');
      btn.disabled = true;
      try {
        const data = await api('/api/admin/login', {
          method: 'POST',
          body: {
            username: $('login-username').value.trim(),
            password: $('login-password').value,
          },
        });
        showApp(data.admin);
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      } finally {
        btn.disabled = false;
      }
    });

    $('logout-btn').addEventListener('click', async () => {
      try { await api('/api/admin/logout', { method: 'POST' }); } catch (_) {}
      showLogin();
    });

    $('change-password-btn').addEventListener('click', () => {
      $('pw-current').value = '';
      $('pw-new').value = '';
      $('pw-form-error').hidden = true;
      $('password-dialog').showModal();
    });

    $('password-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const errEl = $('pw-form-error');
      errEl.hidden = true;
      try {
        await api('/api/admin/password', {
          method: 'POST',
          body: {
            current_password: $('pw-current').value,
            new_password: $('pw-new').value,
          },
        });
        closeTopLayer($('password-dialog'));
        toast('Admin password updated', 'ok');
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      }
    });

    // Navigation
    $('sidebar-open-btn').addEventListener('click', () => setSidebarOpen(true));
    $('sidebar-close-btn').addEventListener('click', () => setSidebarOpen(false));
    $('sidebar-backdrop').addEventListener('click', () => setSidebarOpen(false));

    document.querySelectorAll('.nav-item').forEach((btn) => {
      btn.addEventListener('click', () => switchView(btn.dataset.nav));
    });
    document.querySelectorAll('[data-catalog-tab]').forEach((btn) => {
      btn.addEventListener('click', () => switchCatalogTab(btn.dataset.catalogTab));
    });
    $('recent-activity-all-btn').addEventListener('click', () => switchView('audit'));
    $('broadcast-btn').addEventListener('click', triggerBroadcast);

    // Command Palette
    $('cmd-trigger-btn').addEventListener('click', openCommandPalette);
    $('cmd-input').addEventListener('input', (e) => {
      state.cmdIndex = 0;
      renderCmdList(e.target.value);
    });
    $('cmd-input').addEventListener('keydown', (e) => {
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        state.cmdIndex = Math.min(state.cmdItems.length - 1, state.cmdIndex + 1);
        renderCmdList($('cmd-input').value);
      } else if (e.key === 'ArrowUp') {
        e.preventDefault();
        state.cmdIndex = Math.max(0, state.cmdIndex - 1);
        renderCmdList($('cmd-input').value);
      } else if (e.key === 'Enter' && state.cmdItems[state.cmdIndex]) {
        e.preventDefault();
        $('cmd-dialog').close();
        state.cmdItems[state.cmdIndex].run();
      }
    });
    $('cmd-list').addEventListener('click', (e) => {
      const btn = e.target.closest('[data-cmd-idx]');
      if (!btn) return;
      const item = state.cmdItems[Number(btn.dataset.cmdIdx)];
      $('cmd-dialog').close();
      if (item) item.run();
    });

    // Global keyboard shortcuts
    document.addEventListener('keydown', (e) => {
      if (!state.admin) return;
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        openCommandPalette();
        return;
      }
      const tag = (document.activeElement?.tagName || '').toLowerCase();
      if (tag === 'input' || tag === 'textarea' || tag === 'select' || document.querySelector('dialog[open]')) return;
      const map = { '1': 'overview', '2': 'users', '3': 'access', '4': 'catalog', '5': 'audit' };
      if (map[e.key]) switchView(map[e.key]);
    });

    // Overview live filters & kick
    $('live-search').addEventListener('input', debounce((e) => {
      state.liveSearch = e.target.value;
      renderLiveSessions();
    }, 150));
    $('live-platform-filter').addEventListener('change', (e) => {
      state.livePlatform = e.target.value;
      renderLiveSessions();
    });
    bindTableSort('live-table', state.liveSort, renderLiveSessions);

    $('live-tbody').addEventListener('click', async (e) => {
      const btn = e.target.closest('[data-kick-conn]');
      if (!btn) return;
      const ok = await confirmAction('Kick Live Session', 'Disconnect this active client immediately?', 'Kick');
      if (!ok) return;
      try {
        await api(`/api/admin/live/${encodeURIComponent(btn.dataset.kickConn)}/kick`, { method: 'POST' });
        toast('Session disconnected', 'ok');
      } catch (err) {
        toast(err.message, 'error');
      }
    });

    // Users controls
    document.querySelectorAll('[data-user-filter]').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.userFilter = btn.dataset.userFilter;
        document.querySelectorAll('[data-user-filter]').forEach((b) => b.classList.toggle('is-active', b === btn));
        renderUsers();
      });
    });
    $('users-search').addEventListener('input', debounce((e) => {
      state.userSearch = e.target.value;
      renderUsers();
    }, 180));
    bindTableSort('users-table', state.userSort, renderUsers);
    $('users-export-btn').addEventListener('click', exportUsersCSV);
    $('users-refresh-btn').addEventListener('click', loadUsers);
    $('users-new-btn').addEventListener('click', () => openUserDialog(null));
    $('u-gen-pass-btn').addEventListener('click', () => { $('u-password').value = generatePassword(); });
    document.querySelectorAll('[data-exp-days]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const days = Number(btn.dataset.expDays);
        if (days === 0) { $('u-expires').value = ''; return; }
        $('u-expires').value = new Date(Date.now() + days * 86400 * 1000).toISOString().slice(0, 10);
      });
    });
    $('cred-copy-btn').addEventListener('click', async () => {
      const txt = `Username: ${$('cred-username').textContent}\nPassword: ${$('cred-password').textContent}`;
      await navigator.clipboard.writeText(txt).catch(() => {});
      toast('Credentials copied', 'ok');
    });
    $('cred-dismiss-btn').addEventListener('click', () => { $('credentials-banner').hidden = true; });

    $('users-select-all').addEventListener('change', (e) => {
      const rows = getFilteredUsers();
      if (e.target.checked) rows.forEach((u) => state.selectedUserIds.add(u.id));
      else rows.forEach((u) => state.selectedUserIds.delete(u.id));
      renderUsers();
    });
    $('bulk-clear-btn').addEventListener('click', () => {
      state.selectedUserIds.clear();
      $('users-select-all').checked = false;
      renderUsers();
    });
    document.querySelectorAll('[data-bulk-action]').forEach((btn) => {
      btn.addEventListener('click', async () => {
        const action = btn.dataset.bulkAction;
        const ids = Array.from(state.selectedUserIds);
        if (!ids.length) return;
        const ok = await confirmAction(
          `Bulk ${action}`,
          `Apply "${action}" to ${ids.length} selected account(s)?`,
          action.charAt(0).toUpperCase() + action.slice(1),
        );
        if (!ok) return;
        try {
          const res = await api('/api/admin/users/bulk', { method: 'POST', body: { ids, action } });
          state.selectedUserIds.clear();
          $('users-select-all').checked = false;
          toast(`Updated ${res.affected} account(s)`, 'ok');
          loadUsers();
          loadStats();
        } catch (err) {
          toast(err.message, 'error');
        }
      });
    });

    $('users-tbody').addEventListener('change', (e) => {
      const cb = e.target.closest('.user-row-check');
      if (!cb) return;
      const uid = Number(cb.dataset.uid);
      if (cb.checked) state.selectedUserIds.add(uid);
      else state.selectedUserIds.delete(uid);
      updateBulkBar();
    });

    $('users-tbody').addEventListener('click', async (e) => {
      const sBtn = e.target.closest('[data-u-sessions]');
      if (sBtn) return openSessionsDialog(Number(sBtn.dataset.uSessions));
      const eBtn = e.target.closest('[data-u-edit]');
      if (eBtn) {
        const u = state.users.find((x) => x.id === Number(eBtn.dataset.uEdit));
        if (u) openUserDialog(u);
        return;
      }
      const tBtn = e.target.closest('[data-u-toggle]');
      if (tBtn) {
        const u = state.users.find((x) => x.id === Number(tBtn.dataset.uToggle));
        if (!u) return;
        try {
          await api(`/api/admin/users/${u.id}`, { method: 'PATCH', body: { is_active: !u.is_active } });
          toast(u.is_active ? 'Account disabled' : 'Account enabled', 'ok');
          loadUsers();
          loadStats();
        } catch (err) {
          toast(err.message, 'error');
        }
        return;
      }
      const dBtn = e.target.closest('[data-u-delete]');
      if (dBtn) {
        const u = state.users.find((x) => x.id === Number(dBtn.dataset.uDelete));
        if (!u) return;
        const ok = await confirmAction('Delete Account', `Permanently delete "${u.username}" and all sessions?`, 'Delete');
        if (!ok) return;
        try {
          await api(`/api/admin/users/${u.id}`, { method: 'DELETE' });
          state.selectedUserIds.delete(u.id);
          toast('Account deleted', 'ok');
          loadUsers();
          loadStats();
        } catch (err) {
          toast(err.message, 'error');
        }
      }
    });

    $('user-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const errEl = $('user-form-error');
      errEl.hidden = true;
      const isEdit = state.editingUserId != null;
      const password = $('u-password').value;
      const body = {
        display_name: $('u-display-name').value.trim(),
        max_devices: Number($('u-max-devices').value) || 3,
        note: $('u-note').value.trim(),
        expires_at: $('u-expires').value.trim(),
      };
      if (!isEdit) {
        body.username = $('u-username').value.trim();
        body.password = password;
      } else if (password) {
        body.password = password;
      }
      try {
        if (isEdit) {
          await api(`/api/admin/users/${state.editingUserId}`, { method: 'PATCH', body });
          toast('Account updated', 'ok');
        } else {
          const res = await api('/api/admin/users', { method: 'POST', body });
          $('cred-username').textContent = res.user.username;
          $('cred-password').textContent = password;
          $('credentials-banner').hidden = false;
          toast('Account created', 'ok');
        }
        closeTopLayer($('user-dialog'));
        loadUsers();
        loadStats();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      }
    });

    $('sessions-revoke-all-btn').addEventListener('click', async () => {
      if (!state.sessionsUserId) return;
      const ok = await confirmAction('Revoke All Sessions', 'Sign out every device for this user?', 'Revoke All');
      if (!ok) return;
      try {
        const res = await api(`/api/admin/users/${state.sessionsUserId}/revoke`, { method: 'POST' });
        toast(`Revoked sessions (kicked ${res.kicked} live)`, 'ok');
        openSessionsDialog(state.sessionsUserId);
      } catch (err) {
        toast(err.message, 'error');
      }
    });

    // Access & GeoIP
    $('rule-type').addEventListener('change', (e) => {
      const ph = { asn: 'AS13335', ip_cidr: '103.108.140.0/22', country: 'BD' };
      $('rule-value').placeholder = ph[e.target.value] || '';
    });
    $('rule-add-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      try {
        await api('/api/admin/access-rules', {
          method: 'POST',
          body: {
            rule_type: $('rule-type').value,
            value: $('rule-value').value.trim(),
            label: $('rule-label').value.trim(),
            is_enabled: true,
          },
        });
        $('rule-value').value = '';
        $('rule-label').value = '';
        toast('Access rule added', 'ok');
        loadAccessAndGeo();
      } catch (err) {
        toast(err.message, 'error');
      }
    });
    $('rules-tbody').addEventListener('click', async (e) => {
      const eBtn = e.target.closest('[data-r-edit]');
      if (eBtn) {
        const r = state.rules.find((x) => x.id === Number(eBtn.dataset.rEdit));
        if (r) openRuleDialog(r);
        return;
      }
      const tBtn = e.target.closest('[data-r-toggle]');
      if (tBtn) {
        const r = state.rules.find((x) => x.id === Number(tBtn.dataset.rToggle));
        if (!r) return;
        try {
          await api(`/api/admin/access-rules/${r.id}`, { method: 'PATCH', body: { is_enabled: !r.is_enabled } });
          toast(r.is_enabled ? 'Rule paused' : 'Rule enabled', 'ok');
          loadAccessAndGeo();
        } catch (err) {
          toast(err.message, 'error');
        }
        return;
      }
      const dBtn = e.target.closest('[data-r-delete]');
      if (dBtn) {
        const r = state.rules.find((x) => x.id === Number(dBtn.dataset.rDelete));
        if (!r) return;
        const ok = await confirmAction('Delete Rule', `Remove rule "${r.value}"?`, 'Delete');
        if (!ok) return;
        try {
          await api(`/api/admin/access-rules/${r.id}`, { method: 'DELETE' });
          toast('Rule deleted', 'ok');
          loadAccessAndGeo();
        } catch (err) {
          toast(err.message, 'error');
        }
      }
    });
    $('rule-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const errEl = $('rule-form-error');
      errEl.hidden = true;
      try {
        await api(`/api/admin/access-rules/${state.editingRuleId}`, {
          method: 'PATCH',
          body: {
            value: $('r-edit-value').value.trim(),
            label: $('r-edit-label').value.trim(),
            is_enabled: $('r-edit-enabled').checked,
          },
        });
        closeTopLayer($('rule-dialog'));
        toast('Access rule updated', 'ok');
        loadAccessAndGeo();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      }
    });
    $('geo-test-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const ip = $('geo-test-ip').value.trim();
      const box = $('geo-test-result');
      box.hidden = false;
      box.className = 'verdict-box';
      box.textContent = 'Checking…';
      try {
        const res = await api(`/api/admin/geo/lookup?ip=${encodeURIComponent(ip)}`);
        const l = res.lookup || {};
        box.classList.add(res.allowed ? 'is-allowed' : 'is-blocked');
        box.innerHTML = `
          <div><strong>${res.allowed ? 'ALLOWED' : 'BLOCKED'}</strong> <span class="mono">${esc(l.ip)}</span></div>
          <div>Country: ${esc(l.country_code || 'Unknown')} ${esc(l.country_name || '')}</div>
          <div>ASN: ${l.asn ? `AS${l.asn} ${esc(l.asn_org || '')}` : 'Unknown'}</div>
          <div>Matched rule: ${res.matched_rule ? `${esc(res.matched_rule.value)} (${esc(res.matched_rule.label || res.matched_rule.rule_type)})` : 'None'}</div>
        `;
      } catch (err) {
        box.classList.add('is-blocked');
        box.textContent = err.message;
      }
    });
    $('geo-sync-btn').addEventListener('click', async () => {
      const btn = $('geo-sync-btn');
      btn.disabled = true;
      btn.textContent = 'Syncing…';
      try {
        const res = await api('/api/admin/geo/sync', { method: 'POST' });
        state.geo = res.status;
        renderGeoStatus();
        toast('GeoIP MMDB synced', 'ok');
      } catch (err) {
        toast(err.message, 'error');
      } finally {
        btn.disabled = false;
        btn.textContent = 'Sync Now';
      }
    });
    $('geo-settings-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      try {
        const res = await api('/api/admin/geo/settings', {
          method: 'PUT',
          body: {
            auto_sync_enabled: $('geo-auto-enabled').checked,
            sync_interval_hours: Number($('geo-interval').value) || 168,
            country_url: $('geo-country-url').value.trim(),
            asn_url: $('geo-asn-url').value.trim(),
          },
        });
        state.geo = res;
        renderGeoStatus();
        toast('GeoIP settings saved', 'ok');
      } catch (err) {
        toast(err.message, 'error');
      }
    });

    // Plugins
    $('plugins-search').addEventListener('input', debounce((e) => {
      state.pluginSearch = e.target.value;
      renderPlugins();
    }, 150));
    $('plugins-cat-filter').addEventListener('change', (e) => {
      state.pluginCat = e.target.value;
      renderPlugins();
    });
    $('plugins-refresh-btn').addEventListener('click', loadPlugins);
    $('plugins-new-btn').addEventListener('click', () => openPluginDialog(null));
    document.querySelectorAll('[data-plugin-tpl]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const key = btn.dataset.pluginTpl;
        $('p-yaml').value = PLUGIN_TEMPLATES[key] || '';
        $('p-category').value = key === 'livetv' ? 'LIVETV' : 'MOVIE';
      });
    });
    $('p-file-import').addEventListener('change', async (e) => {
      const f = e.target.files?.[0];
      if (!f) return;
      $('p-yaml').value = await f.text();
      e.target.value = '';
    });
    $('p-link-db-select').addEventListener('change', (e) => {
      const fn = e.target.value;
      if (!fn) return;
      const db = state.databases.find((d) => d.filename === fn);
      if (!db) return;
      const baseName = fn.replace(/\.(gz|zst)$/, '');
      const snippet = `\ndatabase:\n  enabled: true\n  format: sqlite-gz\n  filename: ${baseName}\n  url: ${db.download_url}\n  checksum_url: ${db.checksum_url}\n`;
      const ta = $('p-yaml');
      ta.value = ta.value.trimEnd() + '\n' + snippet;
      e.target.value = '';
      toast(`Linked ${fn}`, 'ok');
    });
    $('plugins-tbody').addEventListener('click', async (e) => {
      const eBtn = e.target.closest('[data-p-edit]');
      if (eBtn) {
        const p = state.plugins.find((x) => x.id === eBtn.dataset.pEdit);
        if (p) openPluginDialog(p);
        return;
      }
      const tBtn = e.target.closest('[data-p-toggle]');
      if (tBtn) {
        const p = state.plugins.find((x) => x.id === tBtn.dataset.pToggle);
        if (!p) return;
        try {
          await api(`/api/admin/plugins/${encodeURIComponent(p.id)}`, { method: 'PUT', body: { is_enabled: !p.is_enabled } });
          toast(p.is_enabled ? 'Plugin disabled' : 'Plugin enabled', 'ok');
          loadPlugins();
        } catch (err) {
          toast(err.message, 'error');
        }
        return;
      }
      const dBtn = e.target.closest('[data-p-delete]');
      if (dBtn) {
        const id = dBtn.dataset.pDelete;
        const ok = await confirmAction('Delete Plugin', `Delete plugin "${id}"?`, 'Delete');
        if (!ok) return;
        try {
          await api(`/api/admin/plugins/${encodeURIComponent(id)}`, { method: 'DELETE' });
          toast('Plugin deleted', 'ok');
          loadPlugins();
        } catch (err) {
          toast(err.message, 'error');
        }
      }
    });
    $('plugin-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const errEl = $('plugin-form-error');
      errEl.hidden = true;
      const body = {
        category: $('p-category').value,
        sort_order: Number($('p-order').value) || 0,
        is_enabled: $('p-enabled').checked,
        yaml_content: $('p-yaml').value,
      };
      try {
        if (state.editingPluginId) {
          await api(`/api/admin/plugins/${encodeURIComponent(state.editingPluginId)}`, { method: 'PUT', body });
          toast('Plugin updated & pushed', 'ok');
        } else {
          await api('/api/admin/plugins', { method: 'POST', body });
          toast('Plugin created & pushed', 'ok');
        }
        closeTopLayer($('plugin-dialog'));
        loadPlugins();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      }
    });

    // Hosted Databases
    $('db-file-input').addEventListener('change', (e) => {
      const f = e.target.files?.[0];
      $('db-file-label').textContent = f ? `${f.name} (${formatBytes(f.size)})` : 'Choose .db / .db.gz / .db.zst';
    });
    $('db-upload-form').addEventListener('submit', (e) => {
      e.preventDefault();
      const f = $('db-file-input').files?.[0];
      if (!f) return toast('Select a database file first', 'error');
      const fd = new FormData();
      fd.append('file', f);
      fd.append('display_name', $('db-display-name').value.trim());

      const prog = $('db-upload-progress');
      const btn = $('db-upload-btn');
      prog.hidden = false;
      prog.value = 0;
      btn.disabled = true;

      const xhr = new XMLHttpRequest();
      xhr.open('POST', '/api/admin/databases');
      xhr.upload.onprogress = (ev) => {
        if (ev.lengthComputable) prog.value = Math.round((ev.loaded / ev.total) * 100);
      };
      xhr.onload = () => {
        prog.hidden = true;
        btn.disabled = false;
        if (xhr.status >= 200 && xhr.status < 300) {
          $('db-file-input').value = '';
          $('db-display-name').value = '';
          $('db-file-label').textContent = 'Choose .db / .db.gz / .db.zst';
          toast('Database uploaded', 'ok');
          loadDatabases();
        } else {
          try {
            toast(JSON.parse(xhr.responseText).error || 'Upload failed', 'error');
          } catch (_) {
            toast('Upload failed', 'error');
          }
        }
      };
      xhr.onerror = () => {
        prog.hidden = true;
        btn.disabled = false;
        toast('Upload network error', 'error');
      };
      xhr.send(fd);
    });
    $('db-tbody').addEventListener('click', async (e) => {
      const cBtn = e.target.closest('[data-db-copy]');
      if (cBtn) {
        await navigator.clipboard.writeText(cBtn.dataset.dbCopy).catch(() => {});
        toast('Download URL copied', 'ok');
        return;
      }
      const eBtn = e.target.closest('[data-db-edit]');
      if (eBtn) {
        const db = state.databases.find((x) => x.filename === eBtn.dataset.dbEdit);
        if (db) openDbDialog(db);
        return;
      }
      const dBtn = e.target.closest('[data-db-delete]');
      if (dBtn) {
        const fn = dBtn.dataset.dbDelete;
        const ok = await confirmAction('Delete Database', `Delete "${fn}" and its checksum sidecar?`, 'Delete');
        if (!ok) return;
        try {
          await api(`/api/admin/databases/${encodeURIComponent(fn)}`, { method: 'DELETE' });
          toast('Database deleted', 'ok');
          loadDatabases();
        } catch (err) {
          toast(err.message, 'error');
        }
      }
    });
    $('db-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const errEl = $('db-form-error');
      errEl.hidden = true;
      const oldFn = state.editingDbFilename;
      const newFn = $('db-edit-filename').value.trim();
      const displayName = $('db-edit-display').value.trim();
      const updateRefs = $('db-edit-update-refs').checked;
      try {
        if (newFn && newFn !== oldFn) {
          const res = await api(`/api/admin/databases/${encodeURIComponent(oldFn)}/rename`, {
            method: 'POST',
            body: { new_filename: newFn, display_name: displayName, update_references: updateRefs },
          });
          const count = (res.updated_plugins || []).length;
          toast(`Renamed database${count ? `, updated ${count} plugin(s)` : ''}`, 'ok');
          state.loaded.plugins = false;
        } else {
          await api(`/api/admin/databases/${encodeURIComponent(oldFn)}`, {
            method: 'PATCH',
            body: { display_name: displayName },
          });
          toast('Database metadata saved', 'ok');
        }
        closeTopLayer($('db-dialog'));
        loadDatabases();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.hidden = false;
      }
    });

    // Crawler
    $('crawler-refresh-btn').addEventListener('click', loadCrawler);
    $('crawler-run-btn').addEventListener('click', async () => {
      try {
        const res = await api('/api/admin/crawler/run', { method: 'POST' });
        state.crawler = res.status;
        renderCrawler();
        updateCrawlerPolling();
        toast('Crawler started', 'ok');
      } catch (err) {
        toast(err.message, 'error');
      }
    });
    $('cr-copy-logs-btn').addEventListener('click', async () => {
      await navigator.clipboard.writeText($('cr-logs').textContent || '').catch(() => {});
      toast('Logs copied', 'ok');
    });
    $('crawler-settings-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      try {
        const res = await api('/api/admin/crawler/settings', {
          method: 'PUT',
          body: {
            enabled: $('cr-enabled').checked,
            enable_imdb_enrichment: $('cr-imdb-enabled').checked,
            base_url: $('cr-base-url').value.trim(),
            output_filename: $('cr-output').value.trim(),
            interval_hours: Number($('cr-interval').value) || 6,
            proxy_override: $('cr-proxy-override').value.trim(),
            max_pages_per_category: Number($('cr-max-pages').value) || 0,
          },
        });
        state.crawler = res;
        renderCrawler();
        toast('Crawler settings saved', 'ok');
      } catch (err) {
        toast(err.message, 'error');
      }
    });

    // Concord Core
    $('concord-editor').addEventListener('input', updateConcordEditorStats);
    $('concord-broadcast-btn').addEventListener('click', triggerBroadcast);
    $('concord-save-btn').addEventListener('click', async () => {
      const btn = $('concord-save-btn');
      btn.disabled = true;
      try {
        const rec = await api('/api/admin/mihomo', {
          method: 'PUT',
          body: { content: $('concord-editor').value },
        });
        state.concord = rec;
        $('concord-meta').textContent = `Version ${rec.version || 0}, SHA-256 ${shortHash(rec.sha256)}`;
        $('concord-updated').textContent = rec.updated_at ? `Updated ${formatRelative(rec.updated_at)}` : 'Updated just now';
        toast('Concord profile saved & pushed', 'ok');
      } catch (err) {
        toast(err.message, 'error');
      } finally {
        btn.disabled = false;
      }
    });

    // Audit Log
    document.querySelectorAll('[data-audit-filter]').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.auditFilter = btn.dataset.auditFilter;
        document.querySelectorAll('[data-audit-filter]').forEach((b) => b.classList.toggle('is-active', b === btn));
        loadAudit();
      });
    });
    $('audit-search').addEventListener('input', debounce((e) => {
      state.auditSearch = e.target.value;
      loadAudit();
    }, 200));
    $('audit-refresh-btn').addEventListener('click', loadAudit);
  }

  document.addEventListener('DOMContentLoaded', bootstrap);
})();
