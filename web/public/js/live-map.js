// Live Map page: renders field-rep positions on Leaflet, live tracking stream,
// and full route replay with scrubber, play/pause and speed controls.

const DEFAULT_CENTER = [6.9271, 79.8612]; // Colombo, Sri Lanka
const FALLBACK_REFRESH_MS = 60000;

const TILE_PROVIDERS = {
  esri: {
    url: 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/{z}/{y}/{x}',
    attribution: 'Tiles &copy; Esri — Esri, HERE, Garmin, USGS, NGA',
    maxZoom: 19
  },
  osm: {
    url: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    attribution: '&copy; OpenStreetMap contributors',
    maxZoom: 19
  }
};
const TILES = TILE_PROVIDERS.esri;

let map;
const markers = {};
const reps = {};

// --- Route Replay State ------------------------------------------------------
let replayActive = false;
let replayData = null; // { repId, date, distanceKm, points, visits }
let replayIndex = 0;
let replayPlaying = false;
let replaySpeed = 1;
let replayTimer = null;
let replayLayers = {
  line: null,
  glow: null,
  startMarker: null,
  endMarker: null,
  animatedMarker: null,
  visitMarkers: []
};

function initMap() {
  map = L.map('live-map').setView(DEFAULT_CENTER, 12);
  L.tileLayer(TILES.url, { maxZoom: TILES.maxZoom, attribution: TILES.attribution }).addTo(map);
}

function statusColor(status) {
  return status === 'active' ? '#2563EB' : '#94A3B8';
}

function timeAgo(iso) {
  return ageLabel(minutesSince(iso));
}

function upsertMarker(loc) {
  reps[loc.repId] = loc;

  if (typeof loc.lat !== 'number' || typeof loc.lng !== 'number') {
    if (markers[loc.repId]) {
      map.removeLayer(markers[loc.repId]);
      delete markers[loc.repId];
    }
    return;
  }

  const icon = L.divIcon({
    html: `<span style="background:${statusColor(loc.status)}" class="block w-3.5 h-3.5 rounded-full ring-2 ring-white shadow"></span>`,
    className: '',
    iconSize: [14, 14]
  });

  if (markers[loc.repId]) {
    markers[loc.repId].setLatLng([loc.lat, loc.lng]).setIcon(icon);
  } else {
    markers[loc.repId] = L.marker([loc.lat, loc.lng], { icon });
    if (!replayActive) markers[loc.repId].addTo(map);
  }

  const where = loc.onVisit && loc.clientName ? ` at ${loc.clientName}` : '';
  const state = loc.onVisit ? 'On visit' : loc.status === 'active' ? 'Active' : 'Idle';
  markers[loc.repId].bindPopup(`
    <div class="text-sm">
      <p class="font-semibold">${loc.repName}</p>
      <p class="text-slate-500">${state}${where} &middot; updated ${timeAgo(loc.timestamp)}</p>
    </div>
  `);
}

function removeMarker(repId) {
  if (markers[repId]) {
    map.removeLayer(markers[repId]);
    delete markers[repId];
  }
  delete reps[repId];
  renderRepList();
}

function focusRep(repId) {
  if (replayActive) switchMode('live');

  const marker = markers[repId];
  if (!marker) return;

  let opened = false;
  const open = () => {
    if (opened) return;
    opened = true;
    marker.openPopup();
  };

  map.once('moveend', open);
  map.flyTo(marker.getLatLng(), Math.max(map.getZoom(), 15), { duration: 0.6 });
  setTimeout(open, 900);

  renderRepList(repId);
}

function minutesSince(iso) {
  if (!iso) return null;
  return Math.floor((Date.now() - new Date(iso).getTime()) / 60000);
}

function ageLabel(mins) {
  if (mins === null) return 'no fix yet';
  if (mins < 1) return 'just now';
  if (mins < 60) return `${mins} min ago`;
  const h = Math.floor(mins / 60);
  return h < 24 ? `${h} h ago` : `${Math.floor(h / 24)} d ago`;
}

function renderRepList(selectedId) {
  const list = document.getElementById('rep-list');
  if (!list) return;

  const rows = Object.values(reps).sort((a, b) => a.repName.localeCompare(b.repName));
  if (!rows.length) {
    list.innerHTML = '<li class="px-4 py-6 text-center text-sm text-slate-400">No representatives on shift.</li>';
    return;
  }

  list.innerHTML = rows.map((r) => {
    const mins = minutesSince(r.timestamp);
    const silent = mins !== null && mins >= 5;
    const dot = r.status === 'active' ? '#2563EB' : '#94A3B8';
    const selected = String(r.repId) === String(selectedId) ? ' bg-slate-50' : '';
    const where = r.onVisit && r.clientName ? `at ${r.clientName}` : r.status === 'active' ? 'Active' : 'Idle';
    return `
      <li>
        <button type="button" data-rep-id="${r.repId}"
          class="w-full text-left px-4 py-3 hover:bg-slate-50 transition-colors${selected}">
          <div class="flex items-center gap-2">
            <span style="background:${dot}" class="w-2.5 h-2.5 rounded-full flex-shrink-0"></span>
            <span class="text-sm font-medium text-ink truncate">${r.repName}</span>
          </div>
          <p class="text-xs text-slate-500 mt-0.5 truncate pl-4.5">${where}</p>
          <p class="text-xs ${silent ? 'text-pending font-medium' : 'text-slate-400'} mt-0.5 pl-4.5">
            ${silent ? '&#9888; ' : ''}${ageLabel(mins)}
          </p>
        </button>
      </li>`;
  }).join('');

  list.querySelectorAll('button[data-rep-id]').forEach((btn) => {
    btn.addEventListener('click', () => focusRep(Number(btn.dataset.repId)));
  });
}

async function loadLiveLocations() {
  try {
    const res = await fetch('/api/locations/live');
    const json = await res.json();
    if (!json.success) return;

    const present = new Set(json.data.map((d) => String(d.repId)));
    Object.keys(markers).forEach((id) => {
      if (!present.has(String(id))) removeMarker(Number(id));
    });

    json.data.forEach(upsertMarker);
    renderRepList();
  } catch (err) {
    console.error('Failed to load live locations', err);
  }
}

function verifiedBadge(log) {
  if (log.inProgress) {
    return '<span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-slate-100 text-slate-600">In progress</span>';
  }
  return log.verified
    ? '<span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-teal-50 text-verified">Verified</span>'
    : '<span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-amber-50 text-pending">Pending</span>';
}

function formatTime(iso) {
  if (!iso) return '—';
  return new Date(iso).toLocaleString('en-US', { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' });
}

function formatTimeOnly(iso) {
  if (!iso) return '--:--:--';
  return new Date(iso).toLocaleTimeString('en-US', { hour: '2-digit', minute: '2-digit', second: '2-digit' });
}

function formatDuration(mins) {
  return mins === null || mins === undefined ? '—' : `${mins} min`;
}

async function loadLatestLogs() {
  const tbody = document.getElementById('latest-logs-body');
  try {
    const res = await fetch('/api/logs?limit=8');
    const json = await res.json();
    if (!json.success) {
      tbody.innerHTML = `<tr><td colspan="6" class="px-6 py-6 text-center text-red-500">${json.error || 'Failed to load logs.'}</td></tr>`;
      return;
    }
    if (!json.data.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="px-6 py-6 text-center text-slate-400">No visit logs yet.</td></tr>';
      return;
    }
    tbody.innerHTML = json.data.map((log) => `
      <tr class="hover:bg-slate-50">
        <td class="px-6 py-3 font-medium text-ink">
          <button type="button" data-locate-rep="${log.repId}" class="hover:text-accent hover:underline text-left">${log.repName}</button>
        </td>
        <td class="px-6 py-3 text-slate-600">${log.clientName}</td>
        <td class="px-6 py-3 text-slate-500">${log.address || '—'}</td>
        <td class="px-6 py-3 font-mono text-slate-500">${formatTime(log.checkInTime)}</td>
        <td class="px-6 py-3 font-mono text-slate-500">${formatDuration(log.durationMinutes)}</td>
        <td class="px-6 py-3">${verifiedBadge(log)}</td>
      </tr>
    `).join('');
    tbody.querySelectorAll('button[data-locate-rep]').forEach((btn) => {
      const id = Number(btn.dataset.locateRep);
      if (markers[id]) {
        btn.addEventListener('click', () => focusRep(id));
      } else {
        btn.className = 'text-left cursor-default';
        btn.title = 'Not on shift right now';
      }
    });
  } catch (err) {
    tbody.innerHTML = '<tr><td colspan="6" class="px-6 py-6 text-center text-red-500">Failed to load logs.</td></tr>';
  }
}

function touchLastSynced() {
  const el = document.getElementById('last-synced');
  if (el) el.textContent = new Date().toLocaleTimeString();
}

async function refreshAll() {
  await Promise.all([loadLiveLocations(), loadLatestLogs()]);
  touchLastSynced();
}

function connectStream() {
  const source = new EventSource('/api/stream');

  source.addEventListener('position', (e) => {
    upsertMarker(JSON.parse(e.data));
    renderRepList();
    touchLastSynced();
  });

  source.addEventListener('rep-offline', (e) => {
    removeMarker(JSON.parse(e.data).repId);
    touchLastSynced();
  });

  source.addEventListener('visit', () => {
    loadLatestLogs();
    touchLastSynced();
  });

  source.addEventListener('fatal', (e) => {
    console.error('Live stream unavailable:', JSON.parse(e.data).error);
    source.close();
  });

  source.onerror = () => console.warn('Live stream interrupted; reconnecting…');
  return source;
}

// --- Route Replay Implementation ---------------------------------------------

function clearReplayLayers() {
  if (replayLayers.glow) { map.removeLayer(replayLayers.glow); replayLayers.glow = null; }
  if (replayLayers.line) { map.removeLayer(replayLayers.line); replayLayers.line = null; }
  if (replayLayers.startMarker) { map.removeLayer(replayLayers.startMarker); replayLayers.startMarker = null; }
  if (replayLayers.endMarker) { map.removeLayer(replayLayers.endMarker); replayLayers.endMarker = null; }
  if (replayLayers.animatedMarker) { map.removeLayer(replayLayers.animatedMarker); replayLayers.animatedMarker = null; }
  replayLayers.visitMarkers.forEach(m => map.removeLayer(m));
  replayLayers.visitMarkers = [];
}

async function loadRepsForReplay() {
  const select = document.getElementById('replay-rep-select');
  if (!select || select.children.length > 1) return;
  try {
    const res = await fetch('/api/reps');
    const json = await res.json();
    if (json.success && json.data) {
      json.data.forEach(rep => {
        const opt = document.createElement('option');
        opt.value = rep.id;
        opt.textContent = `${rep.name} (${rep.username})`;
        select.appendChild(opt);
      });
    }
  } catch (e) {
    console.error('Failed to load reps for replay', e);
  }
}

function switchMode(mode) {
  const liveBtn = document.getElementById('mode-live-btn');
  const replayBtn = document.getElementById('mode-replay-btn');
  const replayPanel = document.getElementById('replay-controls-panel');
  const replayHeader = document.getElementById('replay-header-info');

  if (mode === 'replay') {
    replayActive = true;
    liveBtn.className = 'px-3.5 py-1.5 text-xs font-semibold rounded-md bg-slate-100 text-slate-700 hover:bg-slate-200 transition-all';
    replayBtn.className = 'px-3.5 py-1.5 text-xs font-semibold rounded-md bg-accent text-white transition-all shadow-sm';
    replayPanel.classList.remove('hidden');
    replayHeader.classList.remove('hidden');
    replayHeader.classList.add('flex');

    // Hide live tracking markers from map
    Object.values(markers).forEach(m => map.removeLayer(m));

    loadRepsForReplay();
    const dateInput = document.getElementById('replay-date-picker');
    if (!dateInput.value) {
      dateInput.value = new Date().toISOString().slice(0, 10);
    }
  } else {
    replayActive = false;
    pauseReplay();
    clearReplayLayers();
    replayData = null;

    liveBtn.className = 'px-3.5 py-1.5 text-xs font-semibold rounded-md bg-accent text-white transition-all shadow-sm';
    replayBtn.className = 'px-3.5 py-1.5 text-xs font-semibold rounded-md bg-slate-100 text-slate-700 hover:bg-slate-200 transition-all';
    replayPanel.classList.add('hidden');
    replayHeader.classList.add('hidden');
    replayHeader.classList.remove('flex');

    // Restore live tracking markers
    Object.values(markers).forEach(m => m.addTo(map));
  }
}

async function loadReplayRoute() {
  const repSelect = document.getElementById('replay-rep-select');
  const dateInput = document.getElementById('replay-date-picker');
  const repId = repSelect.value;
  const date = dateInput.value;

  if (!repId) {
    alert('Please select a representative first.');
    return;
  }

  pauseReplay();
  clearReplayLayers();

  const statusEl = document.getElementById('replay-status-indicator');
  statusEl.textContent = 'Fetching route data…';

  try {
    const res = await fetch(`/api/reps/${repId}/route?date=${date}`);
    const json = await res.json();
    if (!json.success || !json.data || !json.data.points || !json.data.points.length) {
      statusEl.textContent = 'No route or GPS fixes found for this agent on this date.';
      document.getElementById('replay-meta-dist').textContent = '0.0 km';
      document.getElementById('replay-meta-points').textContent = '0 GPS fixes';
      document.getElementById('replay-meta-visits').textContent = '0 visits';
      document.getElementById('replay-current-time').textContent = '--:--:--';
      document.getElementById('replay-end-time').textContent = '--:--:--';
      return;
    }

    replayData = json.data;
    const points = replayData.points;
    const visits = replayData.visits || [];

    document.getElementById('replay-meta-dist').textContent = `${replayData.distanceKm} km`;
    document.getElementById('replay-meta-points').textContent = `${points.length} GPS fixes`;
    document.getElementById('replay-meta-visits').textContent = `${visits.length} visits`;

    document.getElementById('replay-current-time').textContent = formatTimeOnly(points[0].recordedAt);
    document.getElementById('replay-end-time').textContent = formatTimeOnly(points[points.length - 1].recordedAt);

    const slider = document.getElementById('replay-slider');
    slider.max = points.length - 1;
    slider.value = 0;

    const latlngs = points.map(p => [p.lat, p.lng]);
    replayLayers.glow = L.polyline(latlngs, { color: '#818CF8', weight: 8, opacity: 0.35 }).addTo(map);
    replayLayers.line = L.polyline(latlngs, { color: '#4F46E5', weight: 4, opacity: 0.95 }).addTo(map);

    const startIcon = L.divIcon({
      html: '<span class="flex items-center justify-center w-6 h-6 rounded-full bg-emerald-600 text-white text-[10px] font-bold shadow-md ring-2 ring-white">A</span>',
      className: '',
      iconSize: [24, 24]
    });
    const endIcon = L.divIcon({
      html: '<span class="flex items-center justify-center w-6 h-6 rounded-full bg-rose-600 text-white text-[10px] font-bold shadow-md ring-2 ring-white">B</span>',
      className: '',
      iconSize: [24, 24]
    });
    replayLayers.startMarker = L.marker(latlngs[0], { icon: startIcon }).addTo(map)
      .bindPopup(`<b>Start Location</b><br>${formatTimeOnly(points[0].recordedAt)}`);
    replayLayers.endMarker = L.marker(latlngs[latlngs.length - 1], { icon: endIcon }).addTo(map)
      .bindPopup(`<b>Latest Location</b><br>${formatTimeOnly(points[points.length - 1].recordedAt)}`);

    visits.forEach(v => {
      if (typeof v.startLat === 'number' && typeof v.startLng === 'number') {
        const vIcon = L.divIcon({
          html: `<span class="flex items-center justify-center w-6 h-6 rounded-full ${v.status === 'VERIFIED' ? 'bg-teal-500' : 'bg-amber-500'} text-white text-xs shadow-md ring-2 ring-white">🏬</span>`,
          className: '',
          iconSize: [24, 24]
        });
        const vMarker = L.marker([v.startLat, v.startLng], { icon: vIcon }).addTo(map);
        vMarker.bindPopup(`
          <div class="text-xs">
            <p class="font-bold text-ink">${v.clientName}</p>
            <p class="text-slate-500">${v.status === 'VERIFIED' ? '✅ Verified Visit' : '⚠️ Unverified'}</p>
            <p class="font-mono text-slate-400 mt-0.5">Check-in: ${formatTimeOnly(v.startedAt)}</p>
            ${v.durationMin ? `<p class="text-slate-500">Duration: ${v.durationMin} min</p>` : ''}
            ${v.notes ? `<p class="text-slate-600 italic mt-1">"${v.notes}"</p>` : ''}
          </div>
        `);
        replayLayers.visitMarkers.push(vMarker);
      }
    });

    const animIcon = L.divIcon({
      html: `
        <div class="relative flex items-center justify-center">
          <span class="animate-ping absolute inline-flex h-8 w-8 rounded-full bg-amber-400 opacity-75"></span>
          <span class="relative inline-flex items-center justify-center rounded-full h-8 w-8 bg-amber-500 text-white shadow-lg ring-2 ring-white font-bold text-xs">
            🚗
          </span>
        </div>`,
      className: '',
      iconSize: [32, 32]
    });
    replayLayers.animatedMarker = L.marker(latlngs[0], { icon: animIcon, zIndexOffset: 1000 }).addTo(map);

    map.fitBounds(replayLayers.line.getBounds(), { padding: [50, 50] });

    setReplayIndex(0);
    statusEl.textContent = 'Route loaded. Click ▶ Play or drag the slider.';
  } catch (err) {
    statusEl.textContent = 'Failed to load route.';
  }
}

function setReplayIndex(idx) {
  if (!replayData || !replayData.points || !replayData.points.length) return;
  const points = replayData.points;
  const visits = replayData.visits || [];
  replayIndex = Math.max(0, Math.min(idx, points.length - 1));

  const pt = points[replayIndex];
  if (replayLayers.animatedMarker) {
    replayLayers.animatedMarker.setLatLng([pt.lat, pt.lng]);
  }

  document.getElementById('replay-slider').value = replayIndex;
  document.getElementById('replay-current-time').textContent = formatTimeOnly(pt.recordedAt);

  const curTime = new Date(pt.recordedAt).getTime();
  const activeVisit = visits.find(v => {
    const s = new Date(v.startedAt).getTime();
    const e = v.endedAt ? new Date(v.endedAt).getTime() : s + (v.durationMin || 5) * 60000;
    return curTime >= s && curTime <= e;
  });

  const statusEl = document.getElementById('replay-status-indicator');
  if (activeVisit) {
    statusEl.innerHTML = `<span class="text-emerald-400 font-bold">📍 At ${activeVisit.clientName} (${activeVisit.status})</span>`;
  } else {
    const speed = pt.speedMps ? `${(pt.speedMps * 3.6).toFixed(0)} km/h` : 'In transit';
    statusEl.innerHTML = `<span class="text-sky-300">🚗 En Route · Fix ${replayIndex + 1}/${points.length} · ${speed}</span>`;
  }
}

function playReplay() {
  if (!replayData || !replayData.points || !replayData.points.length) return;
  if (replayPlaying) return;
  if (replayIndex >= replayData.points.length - 1) {
    setReplayIndex(0);
  }
  replayPlaying = true;
  document.getElementById('replay-play-icon').textContent = '⏸';
  runReplayStep();
}

function pauseReplay() {
  replayPlaying = false;
  if (replayTimer) {
    clearTimeout(replayTimer);
    replayTimer = null;
  }
  document.getElementById('replay-play-icon').textContent = '▶';
}

function runReplayStep() {
  if (!replayPlaying) return;
  if (replayIndex >= replayData.points.length - 1) {
    pauseReplay();
    return;
  }

  setReplayIndex(replayIndex + 1);

  const delay = Math.max(60, Math.round(700 / replaySpeed));
  replayTimer = setTimeout(runReplayStep, delay);
}

document.addEventListener('DOMContentLoaded', () => {
  initMap();
  refreshAll();
  connectStream();
  document.getElementById('refresh-btn')?.addEventListener('click', refreshAll);
  setInterval(refreshAll, FALLBACK_REFRESH_MS);
  setInterval(() => renderRepList(), 30000);

  // Mode Switchers
  document.getElementById('mode-live-btn')?.addEventListener('click', () => switchMode('live'));
  document.getElementById('mode-replay-btn')?.addEventListener('click', () => switchMode('replay'));
  document.getElementById('replay-exit-btn')?.addEventListener('click', () => switchMode('live'));

  // Route Replay Actions
  document.getElementById('replay-load-btn')?.addEventListener('click', loadReplayRoute);

  const playBtn = document.getElementById('replay-play-btn');
  playBtn?.addEventListener('click', () => {
    if (replayPlaying) pauseReplay();
    else playReplay();
  });

  document.getElementById('replay-step-back-btn')?.addEventListener('click', () => {
    pauseReplay();
    setReplayIndex(replayIndex - 1);
  });

  document.getElementById('replay-step-fwd-btn')?.addEventListener('click', () => {
    pauseReplay();
    setReplayIndex(replayIndex + 1);
  });

  const slider = document.getElementById('replay-slider');
  slider?.addEventListener('input', () => {
    pauseReplay();
    setReplayIndex(Number(slider.value));
  });

  // Speed Buttons
  document.querySelectorAll('.replay-speed-btn').forEach(btn => {
    btn.addEventListener('click', () => {
      document.querySelectorAll('.replay-speed-btn').forEach(b => {
        b.className = 'replay-speed-btn px-2 py-0.5 text-xs font-bold rounded text-slate-300 hover:bg-slate-700';
      });
      btn.className = 'replay-speed-btn px-2 py-0.5 text-xs font-bold rounded bg-accent text-white';
      replaySpeed = Number(btn.dataset.speed) || 1;
    });
  });
});
