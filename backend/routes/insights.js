'use strict';

// backend/routes/insights.js
// GET /api/insights?home=&away=&kickoff=<ISO>&league=
//
// Environment variables (set them on Render, never in the app):
//   API_FOOTBALL_KEY            lineups, injuries, recent matches (api-football.com / api-sports.io)
//   ANTHROPIC_API_KEY           optional, switches on manager briefings (web search summary)
//   SCOUT_MODEL                 optional, default claude-sonnet-5-5 (scout report + briefings)
//   INSIGHTS_MAX_CALLS_PER_DAY  optional, provider call budget, default 80

const express = require('express');
const router = express.Router();

const AF_BASE = 'https://v3.football.api-sports.io';
const AF_KEY = process.env.API_FOOTBALL_KEY || '';
const ANTHROPIC_KEY = process.env.ANTHROPIC_API_KEY || '';
const BRIEFING_MODEL = process.env.BRIEFING_MODEL || 'claude-haiku-5-5';
const MAX_CALLS = parseInt(process.env.INSIGHTS_MAX_CALLS_PER_DAY || '80', 10);

const MIN = 60 * 1000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;

// ------------------------------------------------------------ cache + budget
const cache = new Map();

function cacheGet(key) {
  const hit = cache.get(key);
  if (!hit) return undefined;
  if (hit.exp < Date.now()) {
    cache.delete(key);
    return undefined;
  }
  return hit.val;
}

function cacheSet(key, val, ttl) {
  if (cache.size > 3000) cache.delete(cache.keys().next().value);
  cache.set(key, { val, exp: Date.now() + ttl });
  return val;
}

let budgetDay = '';
let budgetUsed = 0;

function takeBudget() {
  const day = new Date().toISOString().slice(0, 10);
  if (day !== budgetDay) {
    budgetDay = day;
    budgetUsed = 0;
  }
  if (budgetUsed >= MAX_CALLS) return false;
  budgetUsed += 1;
  return true;
}

// Small per-IP limiter so the paid APIs behind this route cannot be hammered.
const hits = new Map();

function limiter(req, res, next) {
  const ip = req.ip || 'unknown';
  const now = Date.now();
  const recent = (hits.get(ip) || []).filter((t) => now - t < 10 * MIN);
  if (recent.length >= 40) {
    return res
      .status(429)
      .json({ status: 'error', message: 'Too many requests. Try again in a few minutes.' });
  }
  recent.push(now);
  hits.set(ip, recent);
  if (hits.size > 5000) hits.clear();
  return next();
}

async function httpJson(url, options, timeoutMs) {
  const res = await fetch(url, { ...(options || {}), signal: AbortSignal.timeout(timeoutMs || 15000) });
  if (!res.ok) throw new Error('HTTP ' + res.status + ' from ' + new URL(url).host);
  return res.json();
}

async function af(path, params, ttl) {
  if (!AF_KEY) throw new Error('API_FOOTBALL_KEY is not set');
  const url = new URL(AF_BASE + path);
  Object.entries(params).forEach(([k, v]) => url.searchParams.set(k, String(v)));
  const key = 'af:' + url.pathname + url.search;
  const cached = cacheGet(key);
  if (cached !== undefined) return cached;
  if (!takeBudget()) throw new Error('Daily provider call budget used up');
  const body = await httpJson(url.toString(), { headers: { 'x-apisports-key': AF_KEY } }, 15000);
  return cacheSet(key, body.response || [], ttl);
}

// ------------------------------------------------------------- name matching
const STOP = new Set(['fc', 'cf', 'afc', 'sc', 'ac', 'cd', 'ca', 'club', 'de', 'the', 'fk', 'sk']);

function normalize(s) {
  return String(s || '')
    .toLowerCase()
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .replace(/[^a-z0-9 ]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

function tokens(name) {
  return normalize(name)
    .split(' ')
    .filter((t) => t && !STOP.has(t));
}

function similarity(a, b) {
  const ta = tokens(a);
  const tb = tokens(b);
  if (!ta.length || !tb.length) return 0;
  let score = 0;
  ta.forEach((t) => {
    if (tb.includes(t)) {
      score += 1;
    } else if (tb.some((u) => u.startsWith(t) || t.startsWith(u))) {
      score += 0.7;
    }
  });
  return score / Math.max(ta.length, tb.length);
}

async function findFixture(home, away, kickoffIso) {
  const date = new Date(kickoffIso).toISOString().slice(0, 10);
  const list = await af('/fixtures', { date }, HOUR);
  let best = null;
  let bestScore = 0;
  list.forEach((f) => {
    const s = (similarity(home, f.teams.home.name) + similarity(away, f.teams.away.name)) / 2;
    if (s > bestScore) {
      best = f;
      bestScore = s;
    }
  });
  return bestScore >= 0.5 ? best : null;
}

// ------------------------------------------------------------ recent matches
async function recentFixtures(teamId) {
  const list = await af('/fixtures', { team: teamId, last: 5 }, 6 * HOUR);
  return list.slice().sort((a, b) => b.fixture.timestamp - a.fixture.timestamp);
}

async function lastLineup(teamId, recent) {
  if (!recent.length) return null;
  const lineups = await af('/fixtures/lineups', { fixture: recent[0].fixture.id }, 12 * HOUR);
  return lineups.find((l) => l.team && l.team.id === teamId) || null;
}

function mapPlayer(p) {
  const pl = p.player || {};
  return { name: pl.name || '', number: pl.number == null ? null : pl.number, pos: pl.pos || '' };
}

function mapLineup(l) {
  if (!l) return null;
  return {
    formation: l.formation || '',
    coach: (l.coach && l.coach.name) || '',
    startXI: (l.startXI || []).map(mapPlayer),
    bench: (l.substitutes || []).map(mapPlayer),
  };
}

// -------------------------------------------------------------------- lineups
async function buildLineups(fx, kickoffIso, lastHome, lastAway) {
  const updatedAt = new Date().toISOString();
  const lineups = await af('/fixtures/lineups', { fixture: fx.fixture.id }, 3 * MIN);
  const h = lineups.find((l) => l.team && l.team.id === fx.teams.home.id);
  const a = lineups.find((l) => l.team && l.team.id === fx.teams.away.id);
  const home = mapLineup(h);
  const away = mapLineup(a);
  const confirmed = !!(home && home.startXI.length && away && away.startXI.length);

  if (!confirmed) {
    const future = new Date(kickoffIso).getTime() > Date.now();
    return { status: future ? 'pending' : 'unavailable', updatedAt, home: null, away: null, alerts: [] };
  }

  const alerts = [];
  function compare(team, now, last) {
    if (!last || !last.startXI) return;
    const prev = new Set(last.startXI.map((p) => normalize(p.player.name)));
    const cur = new Set(now.startXI.map((p) => normalize(p.name)));
    const ins = now.startXI.filter((p) => !prev.has(normalize(p.name))).map((p) => p.name);
    const outs = last.startXI.filter((p) => !cur.has(normalize(p.player.name))).map((p) => p.player.name);
    if (ins.length >= 3) {
      alerts.push(
        team + ': ' + ins.length + ' changes from the last match (in: ' + ins.slice(0, 4).join(', ') +
          '; out: ' + outs.slice(0, 4).join(', ') + ').'
      );
    }
    if (last.formation && now.formation && last.formation !== now.formation) {
      alerts.push(team + ': formation changed from ' + last.formation + ' to ' + now.formation + '.');
    }
  }
  compare(fx.teams.home.name, home, lastHome);
  compare(fx.teams.away.name, away, lastAway);

  return { status: 'confirmed', updatedAt, home, away, alerts };
}

// ------------------------------------------------------------------- injuries
async function buildInjuries(fx, lastHome, lastAway) {
  const updatedAt = new Date().toISOString();
  const rows = await af('/injuries', { fixture: fx.fixture.id }, 30 * MIN);

  function roster(last) {
    const map = new Map();
    if (last && last.startXI) last.startXI.forEach((p) => map.set(normalize(p.player.name), p.player.pos || ''));
    return map;
  }
  const homeRoster = roster(lastHome);
  const awayRoster = roster(lastAway);

  function map(row, rosterMap) {
    const reason = (row.player && row.player.reason) || '';
    const type = (row.player && row.player.type) || '';
    const lower = (reason + ' ' + type).toLowerCase();
    let status = 'out';
    if (lower.includes('suspend') || lower.includes('red card') || lower.includes('yellow card')) status = 'suspended';
    else if (lower.includes('questionable') || lower.includes('doubt')) status = 'doubt';
    const key = normalize(row.player && row.player.name);
    let role = 'unknown';
    let pos = '';
    if (rosterMap.size) {
      role = rosterMap.has(key) ? 'starter' : 'rotation';
      pos = rosterMap.get(key) || '';
    }
    return { name: (row.player && row.player.name) || '', status, reason, role, pos };
  }

  return {
    status: 'ok',
    updatedAt,
    home: rows.filter((r) => r.team.id === fx.teams.home.id).map((r) => map(r, homeRoster)),
    away: rows.filter((r) => r.team.id === fx.teams.away.id).map((r) => map(r, awayRoster)),
  };
}

// ------------------------------------------------------- logistics + weather
async function geocode(city) {
  if (!city) return null;
  const key = 'geo:' + city.toLowerCase();
  const cached = cacheGet(key);
  if (cached !== undefined) return cached;
  try {
    const data = await httpJson(
      'https://geocoding-api.open-meteo.com/v1/search?count=1&language=en&name=' + encodeURIComponent(city),
      {},
      8000
    );
    const r = data.results && data.results[0];
    return cacheSet(key, r ? { lat: r.latitude, lon: r.longitude } : null, 30 * DAY);
  } catch (e) {
    return null;
  }
}

function haversineKm(a, b) {
  const rad = (d) => (d * Math.PI) / 180;
  const dLat = rad(b.lat - a.lat);
  const dLon = rad(b.lon - a.lon);
  const x =
    Math.sin(dLat / 2) ** 2 + Math.cos(rad(a.lat)) * Math.cos(rad(b.lat)) * Math.sin(dLon / 2) ** 2;
  return 6371 * 2 * Math.atan2(Math.sqrt(x), Math.sqrt(1 - x));
}

async function weatherAt(pos, kickoffIso) {
  if (!pos) return null;
  const k = new Date(kickoffIso);
  const day = k.toISOString().slice(0, 10);
  try {
    const url =
      'https://api.open-meteo.com/v1/forecast?latitude=' + pos.lat + '&longitude=' + pos.lon +
      '&hourly=temperature_2m,precipitation,wind_speed_10m&start_date=' + day + '&end_date=' + day +
      '&timezone=UTC';
    const data = await httpJson(url, {}, 8000);
    const i = k.getUTCHours();
    const tempC = data.hourly.temperature_2m[i];
    const rainMm = data.hourly.precipitation[i];
    const windKph = data.hourly.wind_speed_10m[i];
    const bits = [];
    if (tempC != null) bits.push(Math.round(tempC) + 'C');
    if (windKph != null) bits.push('wind ' + Math.round(windKph) + ' km/h');
    if (rainMm != null && rainMm > 0) bits.push(rainMm.toFixed(1) + ' mm rain');
    return { tempC, windKph, rainMm, summary: bits.join(', ') };
  } catch (e) {
    return null;
  }
}

function daysBetween(laterMs, earlierMs) {
  return Math.floor((laterMs - earlierMs) / DAY);
}

async function buildLogistics(fx, kickoffIso, recentHome, recentAway) {
  const kickMs = new Date(kickoffIso).getTime();

  function team(recent) {
    const before = recent.filter((r) => r.fixture.timestamp * 1000 < kickMs);
    const last = before[0];
    return {
      restDays: last ? daysBetween(kickMs, last.fixture.timestamp * 1000) : null,
      matchesLast14: before.filter((r) => kickMs - r.fixture.timestamp * 1000 <= 14 * DAY).length,
      lastOpponent: last
        ? (last.teams.home.id === fx.teams.home.id || last.teams.home.id === fx.teams.away.id
            ? last.teams.away.name
            : last.teams.home.name)
        : '',
    };
  }
  const home = team(recentHome);
  const away = team(recentAway);

  // Away team's base and country, to estimate the trip.
  let awayInfo = null;
  let homeInfo = null;
  try {
    const a = await af('/teams', { id: fx.teams.away.id }, 7 * DAY);
    const h = await af('/teams', { id: fx.teams.home.id }, 7 * DAY);
    awayInfo = a[0] || null;
    homeInfo = h[0] || null;
  } catch (e) {
    /* travel stays unknown */
  }

  const venue = fx.fixture.venue || {};
  const venueCity = venue.city || (homeInfo && homeInfo.venue && homeInfo.venue.city) || '';
  const fromCity = (awayInfo && awayInfo.venue && awayInfo.venue.city) || '';
  const venuePos = await geocode(venueCity);
  const fromPos = await geocode(fromCity);
  let travelKm = null;
  if (venuePos && fromPos) travelKm = Math.round(haversineKm(fromPos, venuePos));
  away.travelKm = travelKm;
  away.fromCity = fromCity;
  away.crossBorder = !!(
    awayInfo && homeInfo && awayInfo.team && homeInfo.team && awayInfo.team.country &&
    homeInfo.team.country && awayInfo.team.country !== homeInfo.team.country
  );

  const weather = await weatherAt(venuePos, kickoffIso);

  const notes = [];
  if (away.restDays != null && away.restDays <= 3) {
    notes.push(fx.teams.away.name + ' are on short rest (' + away.restDays + ' days).');
  }
  if (home.restDays != null && home.restDays <= 3) {
    notes.push(fx.teams.home.name + ' are on short rest (' + home.restDays + ' days).');
  }
  if (away.matchesLast14 >= 4) notes.push(fx.teams.away.name + ' have played ' + away.matchesLast14 + ' matches in 14 days.');
  if (home.matchesLast14 >= 4) notes.push(fx.teams.home.name + ' have played ' + home.matchesLast14 + ' matches in 14 days.');
  if (travelKm != null && travelKm >= 600) notes.push('Long away trip (about ' + travelKm + ' km, city centre to city centre).');
  if (away.crossBorder) notes.push('The away side crosses a border for this match.');
  if (weather && weather.windKph >= 35) notes.push('Strong wind expected at kickoff.');
  if (weather && weather.rainMm >= 3) notes.push('Heavy rain expected at kickoff.');

  let capacity = null;
  let surface = '';
  try {
    if (venue.id) {
      const v = await af('/venues', { id: venue.id }, 30 * DAY);
      if (v[0]) {
        capacity = v[0].capacity || null;
        surface = v[0].surface || '';
      }
    }
  } catch (e) {
    /* venue details are optional */
  }

  return {
    status: 'ok',
    updatedAt: new Date().toISOString(),
    home,
    away,
    venue: { name: venue.name || '', city: venueCity, capacity, surface },
    weather,
    notes,
  };
}

// ------------------------------------------- scout report + manager briefings
// One web-research call produces both, so a match costs a single AI request.
const reportState = new Map(); // key -> { status, data, at }
const SCOUT_MODEL = process.env.SCOUT_MODEL || process.env.BRIEFING_MODEL || 'claude-sonnet-5-5';

function trimText(x, max) {
  return String(x == null ? '' : x).trim().slice(0, max);
}

function cleanList(list, n) {
  return (Array.isArray(list) ? list : []).map((x) => trimText(x, 300)).filter(Boolean).slice(0, n);
}

function cleanTable(rows) {
  return (Array.isArray(rows) ? rows : [])
    .map((r) => ({ label: trimText(r && r.label, 40), home: trimText(r && r.home, 80), away: trimText(r && r.away, 80) }))
    .filter((r) => r.label && (r.home || r.away))
    .slice(0, 6);
}

function cleanSections(sections) {
  return (Array.isArray(sections) ? sections : [])
    .map((s) => ({
      title: trimText(s && s.title, 60),
      bullets: (Array.isArray(s && s.bullets) ? s.bullets : [])
        .map((b) => ({ label: trimText(b && b.label, 60), text: trimText(b && b.text, 420) }))
        .filter((b) => b.text)
        .slice(0, 5),
    }))
    .filter((s) => s.title && s.bullets.length)
    .slice(0, 4);
}

async function generateReport(home, away, league, kickoffIso) {
  const today = new Date().toISOString().slice(0, 10);
  const prompt = [
    'You are a football scout. Research this match with web search and write a scouting report.',
    'Match: ' + home + ' vs ' + away + (league ? ' (' + league + ')' : '') + ', kickoff ' + kickoffIso + '. Today is ' + today + '.',
    'Rules:',
    '- Use only facts found in search results from reliable sources (club and league sites, major sports media, stats sites). Never invent numbers, names or results. If you cannot find a fact, leave it out.',
    '- Prefer concrete numbers (results, streaks, goals, percentages, dates). Put the key facts in **bold**.',
    '- No betting advice and no guarantees.',
    '- Each bullet is at most 45 words.',
    'Return JSON only, in exactly this shape:',
    '{"managers":{"home":["..."],"away":["..."]},',
    ' "table":[{"label":"Form (last 5)","home":"","away":""},{"label":"Goal difference","home":"","away":""},{"label":"Top scorer","home":"","away":""},{"label":"Key creator","home":"","away":""}],',
    ' "sections":[{"title":"Tactical Matchup & Goal Trends","bullets":[{"label":"...","text":"..."}]},',
    '  {"title":"Team News & Predicted Lineups","bullets":[]},{"title":"Recent Head-to-Head History","bullets":[]}]}',
    'managers: 3 to 4 bullets per team on what the manager said before the game (team news, tactics, rotation, expectations), only if a source says it, otherwise an empty list.',
    'sections: 3 to 4 bullets each. Team News includes injuries, suspensions and the expected starting XI with formation where reported.',
  ].join('\n');

  const data = await httpJson(
    'https://api.anthropic.com/v1/messages',
    {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        'x-api-key': ANTHROPIC_KEY,
        'anthropic-version': '2023-06-01',
      },
      body: JSON.stringify({
        model: SCOUT_MODEL,
        max_tokens: 3500,
        // Check the current web search tool version in Anthropic's docs.
        tools: [{ type: 'web_search_20250305', name: 'web_search', max_uses: 6 }],
        messages: [{ role: 'user', content: prompt }],
      }),
    },
    120000
  );

  const blocks = data.content || [];
  const text = blocks.filter((b) => b.type === 'text').map((b) => b.text).join('\n');
  const match = text.match(/\{[\s\S]*\}/);
  let parsed = {};
  if (match) {
    try {
      parsed = JSON.parse(match[0]);
    } catch (e) {
      /* keep empty */
    }
  }

  const sources = [];
  blocks
    .filter((b) => b.type === 'web_search_tool_result' && Array.isArray(b.content))
    .forEach((b) =>
      b.content.forEach((r) => {
        if (r.url && !sources.some((s) => s.url === r.url)) sources.push({ title: r.title || '', url: r.url });
      })
    );

  const managers = parsed.managers || {};
  return {
    managers: { home: cleanList(managers.home, 4), away: cleanList(managers.away, 4) },
    table: cleanTable(parsed.table),
    sections: cleanSections(parsed.sections),
    sources: sources.slice(0, 8),
  };
}

function reportFor(key, home, away, league, kickoffIso) {
  if (!ANTHROPIC_KEY) return { status: 'not_configured' };
  const hoursToKickoff = (new Date(kickoffIso).getTime() - Date.now()) / HOUR;
  const st = reportState.get(key);

  if (st && st.status === 'ok') {
    const ttl = hoursToKickoff <= 6 ? 90 * MIN : 6 * HOUR;
    if (Date.now() - st.at < ttl || hoursToKickoff < 0) {
      return { status: 'ok', updatedAt: new Date(st.at).toISOString(), data: st.data };
    }
  }
  if (st && st.status === 'pending') return { status: 'pending' };
  if (st && st.status === 'failed' && Date.now() - st.at < 30 * MIN) return { status: 'unavailable' };

  // Reports are prepared within 3 days of kickoff, and not long after the match.
  if (hoursToKickoff > 72 || hoursToKickoff < -3) return { status: 'unavailable' };

  reportState.set(key, { status: 'pending', at: Date.now() });
  generateReport(home, away, league, kickoffIso)
    .then((data) => reportState.set(key, { status: 'ok', data, at: Date.now() }))
    .catch((e) => {
      console.error('Scout report failed:', e.message);
      reportState.set(key, { status: 'failed', at: Date.now() });
    });
  return { status: 'pending' };
}

/** Turns a report into the two payload sections the app reads. */
function splitReport(rep) {
  if (rep.status !== 'ok') return { briefings: { status: rep.status }, scout: { status: rep.status } };
  const d = rep.data;
  return {
    briefings: {
      status: 'ok',
      updatedAt: rep.updatedAt,
      home: d.managers.home,
      away: d.managers.away,
      sources: d.sources,
    },
    scout: { status: 'ok', updatedAt: rep.updatedAt, table: d.table, sections: d.sections, sources: d.sources },
  };
}

// --------------------------------------------------------------------- route
router.get('/', limiter, async (req, res) => {
  const home = String(req.query.home || '').trim();
  const away = String(req.query.away || '').trim();
  const league = String(req.query.league || '').trim();
  const kickoff = String(req.query.kickoff || '').trim();

  if (!home || !away || Number.isNaN(Date.parse(kickoff))) {
    return res.status(400).json({ status: 'error', message: 'home, away and kickoff are required.' });
  }

  const key = normalize(home) + '|' + normalize(away) + '|' + kickoff.slice(0, 10);
  const generatedAt = new Date().toISOString();

  try {
    const fx = await findFixture(home, away, kickoff);
    if (!fx) {
      const rep = splitReport(reportFor(key, home, away, league, kickoff));
      return res.json({
        status: 'unmatched',
        generatedAt,
        message: 'This match was not found at the data provider.',
        briefings: rep.briefings,
        scout: rep.scout,
      });
    }

    let recentHome = [];
    let recentAway = [];
    let lastHome = null;
    let lastAway = null;
    try {
      recentHome = await recentFixtures(fx.teams.home.id);
      recentAway = await recentFixtures(fx.teams.away.id);
      lastHome = await lastLineup(fx.teams.home.id, recentHome);
      lastAway = await lastLineup(fx.teams.away.id, recentAway);
    } catch (e) {
      console.error('Recent form lookup failed:', e.message);
    }

    const out = { status: 'ok', generatedAt };
    const parts = [
      ['lineups', () => buildLineups(fx, kickoff, lastHome, lastAway)],
      ['injuries', () => buildInjuries(fx, lastHome, lastAway)],
      ['logistics', () => buildLogistics(fx, kickoff, recentHome, recentAway)],
    ];
    for (const [name, run] of parts) {
      try {
        out[name] = await run();
      } catch (e) {
        console.error(name + ' failed:', e.message);
        out[name] = { status: 'unavailable' };
      }
    }
    const rep = splitReport(reportFor(key, home, away, league, kickoff));
    out.briefings = rep.briefings;
    out.scout = rep.scout;
    return res.json(out);
  } catch (e) {
    console.error('Insights failed:', e.message);
    return res.status(200).json({ status: 'error', generatedAt, message: e.message });
  }
});

module.exports = router;
