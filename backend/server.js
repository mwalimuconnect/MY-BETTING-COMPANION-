const express = require('express');
const axios = require('axios');
const mongoose = require('mongoose');
const app = express();
const footballRoutes = require('./routes/football');

app.set('trust proxy', 1);
app.use('/api/football', footballRoutes);
const PORT = process.env.PORT || 10000;

// ---------- Environment Variables & Core Configuration ----------
// .trim() protects against stray spaces / line breaks pasted into Render
const FOOTBALL_DATA_TOKEN = (process.env.FOOTBALL_DATA_TOKEN || '').trim();
const API_FOOTBALL_KEY = (process.env.API_FOOTBALL_KEY || '').trim();
const ODDS_API_KEY = (process.env.ODDS_API_KEY || '').trim();
const MONGO_URI = (process.env.MONGO_URI || process.env.MONGODB_URI || '').trim();

if (!MONGO_URI) {
  console.error('MongoDB connection error: MONGO_URI / MONGODB_URI is not set');
} else {
  mongoose
    .connect(MONGO_URI)
    .then(() => console.log('Connected to MongoDB Atlas'))
    .catch((err) => console.error('MongoDB connection error:', err.message));
}

const TIMEZONE = 'Africa/Nairobi';
const CACHE_TTL_MS = 60 * 1000;
const TABLE_TTL_MS = 10 * 60 * 1000; // football-data.org standings/scorers cache
const EXTRA_FIXTURES_TTL_MS = 2 * 60 * 60 * 1000; // 2 hours for API-Football fixtures
const EXTRA_RETRY_AFTER_FAIL_MS = 5 * 60 * 1000; // wait 5 mins after a failed API-Football call
const EXTRA_TABLE_TTL_MS = 6 * 60 * 60 * 1000; // 6 hours for API-Football tables (protects 100/day limit)
const EXTRA_DAYS_BACK = 1; // Free plan only allows yesterday, today and tomorrow
const EXTRA_DAYS_AHEAD = 1; // = 3 API-Football calls per refresh
const DAYS_BACK = 7;
const DAYS_AHEAD = 8;
const MAX_UPCOMING = 50;
const MAX_FINISHED = 50;
const ODDS_CACHE_TTL_MS = 45 * 60 * 1000; // 45 minutes
const responseCache = new Map();

async function getCached(cacheKey, ttlMs, fetcher) {
  const now = Date.now();
  const existing = responseCache.get(cacheKey);

  if (existing && existing.expiresAt > now) {
    return existing.data;
  }

  const freshData = await fetcher();
  responseCache.set(cacheKey, {
    data: freshData,
    expiresAt: now + ttlMs,
  });
  return freshData;
}

// ---------- 12 Core Competitions (football-data.org free tier) ----------
const CORE_COMPETITIONS = ['PL', 'ELC', 'BL1', 'SA', 'PD', 'FL1', 'DED', 'PPL', 'BSA', 'CL', 'WC', 'EC'];

// ---------- Extra Global Leagues (API-Football v3) ----------
const EXTRA_LEAGUES = {
  KPL: { id: 276, name: 'Kenyan Premier League', season: 2026 },
  MLS: { id: 253, name: 'Major League Soccer', season: 2026 },
  ALE: { id: 188, name: 'A-League Men', season: 2026 },
  SPL: { id: 307, name: 'Saudi Pro League', season: 2026 },
  J1:  { id: 98,  name: 'J1 League', season: 2026 },
  KL1: { id: 292, name: 'K League 1', season: 2026 },
  ACN: { id: 6,   name: 'Africa Cup of Nations', season: 2025 },
  CAF: { id: 12,  name: 'CAF Champions League', season: 2026 },
  ARG: { id: 128, name: 'Liga Profesional Argentina', season: 2026 },
};

const ALL_COMPETITIONS = [...CORE_COMPETITIONS, ...Object.keys(EXTRA_LEAGUES)];

// ---------- Model settings ----------
const RATINGS_TTL_MS = 6 * 60 * 60 * 1000;
const RATINGS_GAP_MS = 8000;
const MIN_LEAGUE_MATCHES = 20;
const MIN_GAMES = 5;
const SHRINK_GAMES = 4;
const MIN_TIP_PROB = 45;
const MAX_GOALS = 8;

const PROLIFIC_TEAMS = [
  'Angola', 'South Sudan', 'Uganda', 'Botswana', 'Algeria', 'Togo',
  'Manchester City', 'Arsenal', 'Liverpool', 'Chelsea', 'Real Madrid',
  'Barcelona', 'Atletico', 'Bayern', 'Leverkusen', 'Inter', 'Juventus',
  'PSG', 'France', 'Brazil', 'Argentina', 'Spain', 'Germany', 'England',
  'Portugal', 'Belgium', 'Netherlands', 'Turkiye', 'Al Hilal', 'Al Nassr',
  'Inter Miami', 'LAFC', 'Al Ahly', 'Mamelodi Sundowns', 'River Plate', 'Boca Juniors'
];

// ---------- CORS ----------
app.use((req, res, next) => {
  res.header('Access-Control-Allow-Origin', '*');
  res.header('Access-Control-Allow-Headers', 'Origin, X-Requested-With, Content-Type, Accept');
  res.header('Access-Control-Allow-Methods', 'GET, OPTIONS');
  if (req.method === 'OPTIONS') return res.sendStatus(204);
  next();
});

app.use(express.json());

// ---------- Health ----------
app.get('/', (req, res) => {
  res.send('My Betting Companion API (' + ALL_COMPETITIONS.length + ' Global Leagues) is live!');
});

app.get('/health', (req, res) => {
  res.json({
    ok: true,
    totalLeagues: ALL_COMPETITIONS.length,
    hasApiKey: Boolean(FOOTBALL_DATA_TOKEN),
    hasApiFootballKey: Boolean(API_FOOTBALL_KEY),
    hasOddsApiKey: Boolean(ODDS_API_KEY),
    ratingsLoading,
    ratingsCompetitions: Object.keys(ratings),
  });
});

// ---------- Helpers ----------
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function dateInNairobi(date) {
  return new Intl.DateTimeFormat('en-CA', {
    timeZone: TIMEZONE,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).format(date);
}

function todayInNairobi() {
  return dateInNairobi(new Date());
}

function utcDateOffset(days) {
  return new Date(Date.now() + days * 86400000).toISOString().slice(0, 10);
}

function formatEatTime(isoDate) {
  return (
    new Date(isoDate).toLocaleTimeString('en-GB', {
      hour: '2-digit',
      minute: '2-digit',
      timeZone: TIMEZONE,
    }) + ' EAT'
  );
}

function formatEatDateTime(isoDate) {
  const day = new Date(isoDate).toLocaleDateString('en-GB', {
    weekday: 'short',
    day: 'numeric',
    month: 'short',
    timeZone: TIMEZONE,
  });
  return `${day}, ${formatEatTime(isoDate)}`;
}

function formatEatDate(isoDate) {
  return new Date(isoDate).toLocaleDateString('en-GB', {
    weekday: 'short',
    day: 'numeric',
    month: 'short',
    timeZone: TIMEZONE,
  });
}

function isProlificTeam(teamName) {
  const name = teamName.toLowerCase();
  return PROLIFIC_TEAMS.some((t) => name.includes(t.toLowerCase()));
}

// ---------- Prediction model (for 12 core competitions) ----------
let ratings = {};
let ratingsBuiltAt = 0;
let ratingsLoading = false;

function poisson(k, lambda) {
  let p = Math.exp(-lambda);
  for (let i = 1; i <= k; i++) p *= lambda / i;
  return p;
}

function pairKey(a, b) {
  return a < b ? `${a}-${b}` : `${b}-${a}`;
}

function buildRatings(matches) {
  const finished = matches
    .filter(
      (m) =>
        m.score &&
        m.score.fullTime &&
        m.score.fullTime.home !== null &&
        m.score.fullTime.home !== undefined &&
        m.score.fullTime.away !== null &&
        m.score.fullTime.away !== undefined &&
        m.homeTeam && m.homeTeam.id &&
        m.awayTeam && m.awayTeam.id
    )
    .sort((a, b) => new Date(a.utcDate) - new Date(b.utcDate));

  if (finished.length < MIN_LEAGUE_MATCHES) return null;

  const teams = {};
  const h2h = {};
  let homeGoals = 0;
  let awayGoals = 0;

  const team = (id) => {
    if (!teams[id]) teams[id] = { gf: 0, ga: 0, n: 0, form: [] };
    return teams[id];
  };

  for (const m of finished) {
    const gh = m.score.fullTime.home;
    const ga = m.score.fullTime.away;
    homeGoals += gh;
    awayGoals += ga;

    const h = team(m.homeTeam.id);
    const a = team(m.awayTeam.id);
    h.gf += gh; h.ga += ga; h.n += 1;
    a.gf += ga; a.ga += gh; a.n += 1;
    h.form.push(gh > ga ? 'W' : gh === ga ? 'D' : 'L');
    a.form.push(ga > gh ? 'W' : ga === gh ? 'D' : 'L');

    const pk = pairKey(m.homeTeam.id, m.awayTeam.id);
    if (!h2h[pk]) h2h[pk] = [];
    h2h[pk].push({
      utcDate: m.utcDate,
      home: m.homeTeam.shortName || m.homeTeam.name,
      away: m.awayTeam.shortName || m.awayTeam.name,
      hg: gh,
      ag: ga,
    });
  }

  const n = finished.length;
  const avgHome = homeGoals / n;
  const avgAway = awayGoals / n;
  const avgTeam = (avgHome + avgAway) / 2;
  if (avgTeam <= 0) return null;

  return { teams, avgHome, avgAway, avgTeam, h2h };
}

function predictMatch(code, homeId, awayId, homeName, awayName) {
  const r = ratings[code];
  if (!r || !homeId || !awayId) return null;
  const h = r.teams[homeId];
  const a = r.teams[awayId];
  if (!h || !a || h.n < MIN_GAMES || a.n < MIN_GAMES) return null;

  const K = SHRINK_GAMES;
  const atk = (t) => (t.gf + K * r.avgTeam) / (t.n + K) / r.avgTeam;
  const def = (t) => (t.ga + K * r.avgTeam) / (t.n + K) / r.avgTeam;

  const lambdaHome = r.avgHome * atk(h) * def(a);
  const lambdaAway = r.avgAway * atk(a) * def(h);

  let pH = 0, pD = 0, pA = 0, pOver15 = 0, pOver = 0, pUnder35 = 0, pBtts = 0, total = 0;
for (let i = 0; i <= MAX_GOALS; i++) {
  for (let j = 0; j <= MAX_GOALS; j++) {
    const p = poisson(i, lambdaHome) * poisson(j, lambdaAway);
    total += p;
    if (i > j) pH += p;
    else if (i === j) pD += p;
    else pA += p;
    if (i + j >= 2) pOver15 += p;
    if (i + j >= 3) pOver += p;
    if (i + j <= 4) pUnder45 += p;
    if (i > 0 && j > 0) pBtts += p;
  }
}

  const homeWinProb = Math.round((pH / total) * 100);
  const awayWinProb = Math.round((pA / total) * 100);
  const drawProb = 100 - homeWinProb - awayWinProb;

  let topTip = '';
  let tipProb = null;
  const homeFav = homeWinProb >= awayWinProb;
  const favProb = homeFav ? homeWinProb : awayWinProb;
  if (favProb >= MIN_TIP_PROB) {
    topTip = `${homeFav ? homeName : awayName} Win`;
    tipProb = favProb;
  }

  const meetings = (r.h2h && r.h2h[pairKey(homeId, awayId)]) || [];
  const h2h = meetings
    .slice(-5)
    .reverse()
    .map((x) => ({
      date: formatEatDate(x.utcDate),
      home: x.home,
      away: x.away,
      score: `${x.hg}-${x.ag}`,
    }));

  return {
    homeWinProb,
    drawProb,
    awayWinProb,
    over15Goals: `${Math.round((pOver15 / total) * 100)}%`,
    over25Goals: `${Math.round((pOver / total) * 100)}%`,
    under45Goals: `${Math.round((pUnder45 / total) * 100)}%`,
    btts: `${Math.round((pBtts / total) * 100)}%`,
    topTip,
    tipProb,
    homeForm: h.form.slice(-5),
    awayForm: a.form.slice(-5),
    h2h,
  };
  }
async function fetchCompetitionMatches(code) {
  const res = await axios.get(
    `https://api.football-data.org/v4/competitions/${code}/matches`,
    {
      headers: { 'X-Auth-Token': FOOTBALL_DATA_TOKEN },
      params: { status: 'FINISHED' },
      timeout: 20000,
    }
  );
  return res.data.matches || [];
}

async function refreshRatings() {
  if (ratingsLoading || !FOOTBALL_DATA_TOKEN) return;
  ratingsLoading = true;
  console.log('Rebuilding team ratings...');

  for (const code of CORE_COMPETITIONS) {
    for (let attempt = 1; attempt <= 2; attempt++) {
      try {
        const matches = await fetchCompetitionMatches(code);
        const built = buildRatings(matches);
        if (built) {
          ratings[code] = built;
          console.log(`Ratings ${code}: ${Object.keys(built.teams).length} teams from ${matches.length} matches`);
        } else {
          delete ratings[code];
        }
        break;
      } catch (err) {
        const status = err.response && err.response.status;
        console.error(`Ratings ${code} failed:`, status || '', err.message);
        if (status === 429 && attempt === 1) {
          await sleep(65000);
          continue;
        }
        break;
      }
    }
    await sleep(RATINGS_GAP_MS);
  }

  ratingsBuiltAt = Date.now();
  ratingsLoading = false;
  console.log(`Ratings ready for: ${Object.keys(ratings).join(', ') || 'none'}`);
}

function ensureRatings() {
  if (!ratingsLoading && Date.now() - ratingsBuiltAt > RATINGS_TTL_MS) {
    refreshRatings().catch((e) => {
      ratingsLoading = false;
      console.error('refreshRatings crashed:', e.message);
    });
  }
}

// ---------- Live data mapping ----------
const LIVE_STATUSES = ['IN_PLAY', 'PAUSED', 'LIVE'];
const FINISHED_STATUSES = ['FINISHED', 'AWARDED'];
const UPCOMING_STATUSES = ['SCHEDULED', 'TIMED'];

function formatFixture(item, showDate = false) {
  const status = item.status;
  const isLive = LIVE_STATUSES.includes(status);
  const isFinished = FINISHED_STATUSES.includes(status);

  const homeTeam = (item.homeTeam && (item.homeTeam.name || item.homeTeam.shortName)) || 'Home Team';
  const awayTeam = (item.awayTeam && (item.awayTeam.name || item.awayTeam.shortName)) || 'Away Team';
  const prolific = isProlificTeam(homeTeam) || isProlificTeam(awayTeam);

  const fullTime = (item.score && item.score.fullTime) || {};
  const homeGoals = fullTime.home ?? 0;
  const awayGoals = fullTime.away ?? 0;

  const code = item.competition && item.competition.code;
  let pred = null;
try {
  pred = predictMatch(
    code,
    item.homeTeam && item.homeTeam.id,
    item.awayTeam && item.awayTeam.id,
    homeTeam,
    awayTeam
  );
} catch (e) {
  pred = null;
}

  let time;
  if (isLive) {
    time = `${homeGoals} - ${awayGoals}`;
  } else if (isFinished) {
    time = showDate ? formatEatDate(item.utcDate) : `${homeGoals} - ${awayGoals}`;
  } else {
    time = showDate ? formatEatDateTime(item.utcDate) : formatEatTime(item.utcDate);
  }

    return {
    key: String(item.id),
    utcDate: item.utcDate,
    competitionCode: code || '',
    dateLabel: formatEatDate(item.utcDate),
    kickoffTime: formatEatTime(item.utcDate),
    league: (item.competition && item.competition.name) || 'League',
    time,
    homeTeam,
    awayTeam,
    homeForm: pred ? pred.homeForm : [],
    awayForm: pred ? pred.awayForm : [],
    h2h: pred ? pred.h2h : [],
    homeWinProb: pred ? pred.homeWinProb : 0,
    drawProb: pred ? pred.drawProb : 0,
    awayWinProb: pred ? pred.awayWinProb : 0,
    over15Goals: pred && pred.over15Goals != null ? pred.over15Goals : 'N/A',
    over25Goals: pred && pred.over25Goals != null ? pred.over25Goals : 'N/A',
    under45Goals: pred && pred.under45Goals != null ? pred.under45Goals : 'N/A',
    btts: pred && pred.btts != null ? pred.btts : 'N/A',
    cardRisk: pred && pred.cardRisk != null ? pred.cardRisk : 'N/A',
    firstHalfGoalsProb: pred ? pred.firstHalfGoalsProb ?? null : null,
    secondHalfGoalsProb: pred ? pred.secondHalfGoalsProb ?? null : null,
    homeCardsProb: pred ? pred.homeCardsProb ?? null : null,
    drawCardsProb: pred ? pred.drawCardsProb ?? null : null,
    awayCardsProb: pred ? pred.awayCardsProb ?? null : null,
    firstHalfCardsProb: pred ? pred.firstHalfCardsProb ?? null : null,
    secondHalfCardsProb: pred ? pred.secondHalfCardsProb ?? null : null,
    anytimeScorers: pred && Array.isArray(pred.anytimeScorers) ? pred.anytimeScorers : [],
    topTip: pred ? pred.topTip : '',
    tipProb: pred ? pred.tipProb : null,
    odds: null,
    isLive,
    isFinished,
    actualScore: isFinished ? `${homeGoals}-${awayGoals}` : 'Pending',
      predictionCorrect: null,
      isProlific: prolific,
    isSample: false,
    isEstimate: false,
  };
}
app.get('/api/fixtures', async (req, res) => {
  try {
    await ensureRatings();
    const allMatches = await fetchMatchWindow();
    const fixtures = pickFixtures(allMatches);
    return res.json(fixtures);
  } catch (err) {
    console.error('Error serving /api/fixtures:', err.message);
    return res.status(500).json({ error: 'Failed to load fixtures' });
  }
});

// ---------- Extra Global Leagues via API-Football ----------
let extraFixturesCache = { data: [], fetchedAt: 0 };
let extraLastFailAt = 0;

function mapApiFootballStatus(short) {
  if (['1H', 'HT', '2H', 'ET', 'BT', 'P', 'LIVE'].includes(short)) return 'IN_PLAY';
  if (['FT', 'AET', 'PEN', 'AWD', 'WO'].includes(short)) return 'FINISHED';
  if (['PST', 'CANC', 'ABD', 'SUSP', 'INT'].includes(short)) return 'POSTPONED';
  return 'SCHEDULED';
}

function hasApiErrors(body) {
  const errs = body && body.errors;
  return Boolean(errs && Object.keys(errs).length > 0);
}

async function fetchExtraLeagueFixtures() {
  if (!API_FOOTBALL_KEY) return [];
  const now = Date.now();

  if (extraFixturesCache.fetchedAt && now - extraFixturesCache.fetchedAt < EXTRA_FIXTURES_TTL_MS) {
    return extraFixturesCache.data;
  }
  if (extraLastFailAt && now - extraLastFailAt < EXTRA_RETRY_AFTER_FAIL_MS) {
    return extraFixturesCache.data;
  }

  const targetLeagueIds = new Set(Object.values(EXTRA_LEAGUES).map((l) => l.id));
  const idToCode = Object.fromEntries(
    Object.entries(EXTRA_LEAGUES).map(([code, info]) => [info.id, code])
  );

  const dates = [];
  for (let i = -EXTRA_DAYS_BACK; i <= EXTRA_DAYS_AHEAD; i++) dates.push(utcDateOffset(i));

  const results = [];
  let okDates = 0;

  for (const dateStr of dates) {
    try {
      const res = await axios.get('https://v3.football.api-sports.io/fixtures', {
        headers: { 'x-apisports-key': API_FOOTBALL_KEY },
        params: { date: dateStr },
        timeout: 15000,
      });

      if (hasApiErrors(res.data)) {
        console.error('API-Football API error:', JSON.stringify(res.data.errors));
        continue;
      }

      okDates += 1;
      const list = res.data.response || [];
      let matched = 0;

      for (const item of list) {
        const leagueId = item.league && item.league.id;
        if (!targetLeagueIds.has(leagueId)) continue;

        const code = idToCode[leagueId];
        const status = mapApiFootballStatus(item.fixture && item.fixture.status && item.fixture.status.short);
        matched += 1;
        results.push({
          id: `af-${item.fixture.id}`,
          utcDate: item.fixture.date,
          status,
          competition: {
            code,
            name: EXTRA_LEAGUES[code].name,
          },
          homeTeam: {
            id: item.teams && item.teams.home && item.teams.home.id,
            name: item.teams && item.teams.home && item.teams.home.name,
            shortName: item.teams && item.teams.home && item.teams.home.name,
          },
          awayTeam: {
            id: item.teams && item.teams.away && item.teams.away.id,
            name: item.teams && item.teams.away && item.teams.away.name,
            shortName: item.teams && item.teams.away && item.teams.away.name,
          },
          score: {
            fullTime: {
              home: item.goals ? item.goals.home : null,
              away: item.goals ? item.goals.away : null,
            },
          },
        });
      }

      console.log(`API-Football ${dateStr}: ${list.length} total fixtures, ${matched} in your leagues`);
    } catch (err) {
      const status = err.response && err.response.status;
      console.error(`API-Football fixtures ${dateStr} failed:`, status || '', err.message);
    }
  }

  if (okDates === 0) {
    extraLastFailAt = now;
    return extraFixturesCache.data;
  }

  extraLastFailAt = 0;
  extraFixturesCache = { data: results, fetchedAt: now };
  console.log(`API-Football: ${results.length} fixtures fetched across ${Object.keys(EXTRA_LEAGUES).length} global leagues`);
  return results;
}

// ---------- Fetching + cache (football-data.org + API-Football) ----------
let cache = { data: null, fetchedAt: 0 };

function requestMatches(dateFrom, dateTo) {
  return axios.get('https://api.football-data.org/v4/matches', {
    headers: { 'X-Auth-Token': FOOTBALL_DATA_TOKEN },
    params: { dateFrom, dateTo },
    timeout: 15000,
  });
}

async function fetchMatchWindow() {
  const now = Date.now();
  if (cache.data && now - cache.fetchedAt < CACHE_TTL_MS) {
    return cache.data;
  }
     
  const [pastR, futureR, extraR] = await Promise.allSettled([
  FOOTBALL_DATA_TOKEN ? requestMatches(utcDateOffset(-DAYS_BACK), utcDateOffset(0)) : Promise.reject(new Error('no football-data token')),
  FOOTBALL_DATA_TOKEN ? requestMatches(utcDateOffset(0), utcDateOffset(DAYS_AHEAD + 1)) : Promise.reject(new Error('no football-data token')),
  fetchExtraLeagueFixtures(),
]);
  if (pastR.status === 'rejected') console.error('football-data (past) failed:', pastR.reason && pastR.reason.message);
  if (futureR.status === 'rejected') console.error('football-data (future) failed:', futureR.reason && futureR.reason.message);
  if (extraR.status === 'rejected') console.error('API-Football failed:', extraR.reason && extraR.reason.message);

  const past = pastR.status === 'fulfilled' ? pastR.value.data.matches || [] : [];
  const future = futureR.status === 'fulfilled' ? futureR.value.data.matches || [] : [];
  const extra = extraR.status === 'fulfilled' ? extraR.value || [] : [];

  const byId = new Map();
  [...past, ...future, ...extra].forEach((m) => {
    byId.set(m.id, m);
  });
  const matches = Array.from(byId.values());

  const anyOk =
  pastR.status === 'fulfilled' ||
  futureR.status === 'fulfilled' ||
  extraR.status === 'fulfilled';

if ((!anyOk || matches.length === 0) && cache.data && cache.data.length > 0) {
  return cache.data;
}

if (anyOk) {
  cache = { data: matches, fetchedAt: now };
}
return matches;
}
function pickFixtures(allMatches) {
  const today = todayInNairobi();
  const now = new Date();
  const sevenDaysAgo = new Date(Date.now() - DAYS_BACK * 86400000);

  const isToday = (m) => dateInNairobi(new Date(m.utcDate)) === today;

  const todays = allMatches
    .filter((m) => isToday(m) || LIVE_STATUSES.includes(m.status))
    .filter((m) => m.status !== 'POSTPONED')
    .sort((a, b) => new Date(a.utcDate) - new Date(b.utcDate));

  const upcoming = allMatches
    .filter(
      (m) =>
        !isToday(m) &&
        UPCOMING_STATUSES.includes(m.status) &&
        new Date(m.utcDate) > now
    )
    .sort((a, b) => new Date(a.utcDate) - new Date(b.utcDate))
    .slice(0, MAX_UPCOMING);

  const finished = allMatches
    .filter(
      (m) =>
        !isToday(m) &&
        !LIVE_STATUSES.includes(m.status) &&
        FINISHED_STATUSES.includes(m.status) &&
        new Date(m.utcDate) >= sevenDaysAgo
    )
    .sort((a, b) => new Date(b.utcDate) - new Date(a.utcDate))
    .slice(0, MAX_FINISHED);

  return [
    ...todays.map((m) => formatFixture(m, false)),
    ...upcoming.map((m) => formatFixture(m, true)),
    ...finished.map((m) => formatFixture(m, true)),
  ];
}

// ---------- Standings and top scorers (Hybrid Router) ----------
const tableCache = {};

function isEmptyPayload(data) {
  if (!data) return true;
  if (data.groups) return data.groups.every((g) => !g.table || g.table.length === 0);
  if (data.scorers) return data.scorers.length === 0;
  return true;
}

async function cachedFootballData(cacheKey, url, params, mapper, ttl = TABLE_TTL_MS) {
  const now = Date.now();
  const cached = tableCache[cacheKey];
  if (cached && now - cached.at < ttl) return cached.data;

  try {
    const res = await axios.get(url, {
      headers: { 'X-Auth-Token': FOOTBALL_DATA_TOKEN },
      params,
      timeout: 20000,
    });
    const data = mapper(res.data);
    tableCache[cacheKey] = { data, at: now };
    return data;
  } catch (err) {
    if (cached) return cached.data;
    throw err;
  }
}

async function cachedApiFootballTable(cacheKey, endpoint, params, mapper) {
  const now = Date.now();
  const cached = tableCache[cacheKey];
  if (cached && now - cached.at < EXTRA_TABLE_TTL_MS) return cached.data;

  const blockedAt = tableCache[cacheKey + ':blocked'];
  if (blockedAt && now - blockedAt < EXTRA_TABLE_TTL_MS) {
    const be = new Error('API-Football plan does not include this season (cached)');
    be.planBlocked = true;
    throw be;
  }

  try {
    const res = await axios.get(`https://v3.football.api-sports.io/${endpoint}`, {
      headers: { 'x-apisports-key': API_FOOTBALL_KEY },
      params,
      timeout: 20000,
    });

    if (hasApiErrors(res.data)) {
      const e = new Error('API-Football: ' + JSON.stringify(res.data.errors));
      e.planBlocked = Boolean(res.data.errors.plan);
      if (e.planBlocked) tableCache[cacheKey + ':blocked'] = now;
      throw e;
    }

    const data = mapper(res.data);
    if (!isEmptyPayload(data)) tableCache[cacheKey] = { data, at: now };
    return data;
  } catch (err) {
    if (cached) return cached.data;
    throw err;
  }
}

function sendTableError(res, label, err) {
  if (err.planBlocked) {
    console.error(`${label}: blocked by API-Football free plan`);
    return res.status(403).json({ error: 'Tables and scorers for this league need a paid API-Football plan' });
  }
  const status = err.response && err.response.status;
  const detail = err.response && err.response.data && err.response.data.message;
  console.error(`${label} failed:`, status || '', detail || err.message);
  if (status === 429) return res.status(503).json({ error: 'Rate limited, try again in a minute' });
  if (status === 403) return res.status(403).json({ error: 'Not available on current API plan' });
  return res.status(502).json({ error: 'Could not load data' });
}

app.get('/api/standings/:code', async (req, res) => {
  const code = String(req.params.code || '').toUpperCase();
  if (!ALL_COMPETITIONS.includes(code)) return res.status(400).json({ error: 'Unknown competition' });

  if (EXTRA_LEAGUES[code]) {
    if (!API_FOOTBALL_KEY) return res.status(503).json({ error: 'API-Football key not set' });
    const meta = EXTRA_LEAGUES[code];
    try {
      const data = await cachedApiFootballTable(
        `standings:${code}`,
        'standings',
        { league: meta.id, season: meta.season },
        (d) => {
          const standingsArrays =
            (d.response && d.response[0] && d.response[0].league && d.response[0].league.standings) || [];
          return {
            competition: meta.name,
            groups: standingsArrays.map((groupRows) => ({
              name: (groupRows[0] && groupRows[0].group) || '',
              table: groupRows.map((r) => ({
                position: r.rank,
                team: (r.team && r.team.name) || '',
                played: (r.all && r.all.played) || 0,
                won: (r.all && r.all.win) || 0,
                draw: (r.all && r.all.draw) || 0,
                lost: (r.all && r.all.lose) || 0,
                goalsFor: (r.all && r.all.goals && r.all.goals.for) || 0,
                goalsAgainst: (r.all && r.all.goals && r.all.goals.against) || 0,
                goalDifference: r.goalsDiff || 0,
                points: r.points || 0,
                form: r.form ? r.form.split('').join(',') : '',
              })),
            })),
          };
        }
      );
      return res.json(data);
    } catch (err) {
      return sendTableError(res, `API-Football Standings ${code}`, err);
    }
  }

  if (!FOOTBALL_DATA_TOKEN) return res.status(503).json({ error: 'Server token not set' });
  try {
    const data = await cachedFootballData(
      `standings:${code}`,
      `https://api.football-data.org/v4/competitions/${code}/standings`,
      {},
      (d) => ({
        competition: (d.competition && d.competition.name) || code,
        groups: (d.standings || []).map((st) => ({
          name: st.group ? st.group.replace(/_/g, ' ') : '',
          table: (st.table || []).map((row) => ({
            position: row.position,
            team: (row.team && (row.team.shortName || row.team.name)) || '',
            played: row.playedGames,
            won: row.won,
            draw: row.draw,
            lost: row.lost,
            goalsFor: row.goalsFor,
            goalsAgainst: row.goalsAgainst,
            goalDifference: row.goalDifference,
            points: row.points,
            form: row.form ? row.form.split('').join(',') : '',
          })),
        })),
      })
    );
    return res.json(data);
  } catch (err) {
    return sendTableError(res, `Standings ${code}`, err);
  }
});

app.get('/api/scorers/:code', async (req, res) => {
  const code = String(req.params.code || '').toUpperCase();
  if (!ALL_COMPETITIONS.includes(code)) return res.status(400).json({ error: 'Unknown competition' });

  if (EXTRA_LEAGUES[code]) {
    if (!API_FOOTBALL_KEY) return res.status(503).json({ error: 'API-Football key not set' });
    const meta = EXTRA_LEAGUES[code];
    try {
      const data = await cachedApiFootballTable(
        `scorers:${code}`,
        'players/topscorers',
        { league: meta.id, season: meta.season },
        (d) => ({
          competition: meta.name,
          scorers: (d.response || []).slice(0, 20).map((item) => {
            const st = (item.statistics && item.statistics[0]) || {};
            return {
              player: (item.player && item.player.name) || '',
              name: (item.player && item.player.name) || '',
              team: (st.team && st.team.name) || '',
              goals: (st.goals && st.goals.total) || 0,
              assists: (st.goals && st.goals.assists) || 0,
              penalties: (st.penalty && st.penalty.scored) || 0,
              played: (st.games && st.games.appearences) || 0,
            };
          }),
        })
      );
      return res.json(data);
    } catch (err) {
      return sendTableError(res, `API-Football Scorers ${code}`, err);
    }
  }

  if (!FOOTBALL_DATA_TOKEN) return res.status(503).json({ error: 'Server token not set' });
  try {
    const data = await cachedFootballData(
      `scorers:${code}`,
      `https://api.football-data.org/v4/competitions/${code}/scorers`,
      { limit: 20 },
      (d) => ({
        competition: (d.competition && d.competition.name) || code,
        scorers: (d.scorers || []).map((s) => ({
          player: (s.player && s.player.name) || '',
          name: (s.player && s.player.name) || '',
          team: (s.team && (s.team.shortName || s.team.name)) || '',
          goals: s.goals || 0,
          assists: s.assists ?? 0,
          penalties: s.penalties || 0,
          played: s.playedMatches || 0,
        })),
      })
    );
    return res.json(data);
  } catch (err) {
    return sendTableError(res, `Scorers ${code}`, err);
  }
});

app.get('/api/odds/:sport', async (req, res) => {
  const sport = req.params.sport || 'soccer_epl';
  if (!ODDS_API_KEY) {
    return res.status(503).json({ error: 'Odds API key not configured on server' });
  }

  const cacheKey = `odds:${sport}`;

  try {
    const data = await getCached(cacheKey, ODDS_CACHE_TTL_MS, async () => {
      const response = await axios.get(`https://api.the-odds-api.com/v4/sports/${sport}/odds/`, {
        params: {
          apiKey: ODDS_API_KEY,
          regions: 'eu,uk',
          markets: 'h2h',
          oddsFormat: 'decimal',
        },
        timeout: 15000,
      });
      return response.data;
    });

    return res.json(data);
  } catch (err) {
    console.error('Failed to fetch odds:', err.message);
    return res.status(502).json({ error: 'Could not fetch odds from provider' });
  }
});

// ---------- Team Insights Route ----------
const teamInsightsCache = new Map();
const CACHE_DURATION_MS = 6 * 60 * 60 * 1000;

app.get('/api/team-insights', async (req, res) => {
  const teamName = req.query.team;
  if (!teamName) {
    return res.status(400).json({ error: 'Team name is required' });
  }
  if (!API_FOOTBALL_KEY) {
    return res.status(503).json({ error: 'API-Football key not set' });
  }

  const cacheKey = String(teamName).toLowerCase().trim();
  const cached = teamInsightsCache.get(cacheKey);
  if (cached && Date.now() - cached.timestamp < CACHE_DURATION_MS) {
    return res.json(cached.data);
  }

  try {
    const teamRes = await axios.get('https://v3.football.api-sports.io/teams', {
      headers: { 'x-apisports-key': API_FOOTBALL_KEY },
      params: { search: teamName },
      timeout: 15000,
    });
    const teamId =
      teamRes.data.response && teamRes.data.response[0] && teamRes.data.response[0].team
        ? teamRes.data.response[0].team.id
        : null;

    if (!teamId) {
      return res.json({ response: [] });
    }

    const injuriesRes = await axios.get('https://v3.football.api-sports.io/injuries', {
      headers: { 'x-apisports-key': API_FOOTBALL_KEY },
      params: { team: teamId, season: 2026 },
      timeout: 15000,
    });
    const injuriesData = injuriesRes.data;

    if (!hasApiErrors(injuriesData)) {
      teamInsightsCache.set(cacheKey, {
        timestamp: Date.now(),
        data: injuriesData,
      });
    }

    res.json(injuriesData);
  } catch (error) {
    console.error('Error fetching team insights:', error.message);
    res.status(500).json({ error: 'Failed to fetch team insights' });
  }
});

// ---------- User Access & Subscription Schema & Routes ----------
const userAccessSchema = new mongoose.Schema({
  phone: { type: String, required: true, unique: true, trim: true },
  name: { type: String, default: '' },
  pin: { type: String, default: '' },
  role: { type: String, enum: ['user', 'admin'], default: 'user' },
  waiverExpiry: { type: Date, required: true },
  subscriptionExpiry: { type: Date, default: null },
  lastMpesaReceipt: { type: String, default: '' },
}, { timestamps: true });

const UserAccess = mongoose.model('UserAccess', userAccessSchema);

const ADMIN_PHONES = ['254712489816'];

function normalizePhone(phone) {
  let cleaned = String(phone).replace(/\s+/g, '').replace(/^\+/, '');
  if (cleaned.startsWith('0')) cleaned = '254' + cleaned.slice(1);
  return cleaned;
}

// POST /api/access/check - Registers or logs in user, saves/syncs PIN, returns access status
app.post('/api/access/check', async (req, res) => {
  try {
    const rawPhone = req.body.phone;
    const name = req.body.name || '';
    const pin = req.body.pin ? String(req.body.pin).trim() : '';
    if (!rawPhone) return res.status(400).json({ error: 'Phone number required' });

    const phone = normalizePhone(rawPhone);
    const isAdminPhone = ADMIN_PHONES.includes(phone);

    let user = await UserAccess.findOne({ phone });

    if (!user) {
      const waiverExpiry = new Date(Date.now() + 7 * 24 * 60 * 60 * 1000); // 7-day free waiver
      user = await UserAccess.create({
        phone,
        name,
        pin,
        role: isAdminPhone ? 'admin' : 'user',
        waiverExpiry,
      });
    } else {
      let modified = false;
      if (isAdminPhone && user.role !== 'admin') {
        user.role = 'admin';
        modified = true;
      }
      if (name && !user.name) {
        user.name = name;
        modified = true;
      }
      if (pin && !user.pin) {
        user.pin = pin;
        modified = true;
      }
      if (modified) await user.save();
    }

    const now = new Date();
    const isAdmin = user.role === 'admin';
    const inWaiver = now < user.waiverExpiry;
    const inSubscription = user.subscriptionExpiry && now < user.subscriptionExpiry;
    const hasAccess = isAdmin || inWaiver || inSubscription;

    const remainingWaiverDays = inWaiver
      ? Math.ceil((user.waiverExpiry - now) / (24 * 60 * 60 * 1000))
      : 0;

    res.json({
      hasAccess,
      isAdmin,
      inWaiver,
      remainingWaiverDays,
      waiverExpiry: user.waiverExpiry,
      subscriptionExpiry: user.subscriptionExpiry,
      pin: user.pin || '',
      name: user.name || '',
    });
  } catch (err) {
    console.error('Access check error:', err.message);
    res.status(500).json({ error: 'Server error checking access' });
  }
});

// POST /api/access/reset-pin - Verifies registered phone and updates PIN
app.post('/api/access/reset-pin', async (req, res) => {
  try {
    const { phone: rawPhone, newPin } = req.body;
    if (!rawPhone || !newPin || !/^\d{4}$/.test(String(newPin))) {
      return res.status(400).json({ error: 'Valid phone number and 4-digit PIN required' });
    }

    const phone = normalizePhone(rawPhone);
    const user = await UserAccess.findOne({ phone });

    if (!user) {
      return res.status(404).json({ error: 'No Bankroll Account found for this phone number' });
    }

    user.pin = String(newPin);
    await user.save();

    res.json({
      success: true,
      message: 'PIN updated successfully',
    });
  } catch (err) {
    console.error('Reset PIN error:', err.message);
    res.status(500).json({ error: 'Server error resetting PIN' });
  }
});

// POST /api/access/grant - Activates a subscription plan
app.post('/api/access/grant', async (req, res) => {
  try {
    const { phone: rawPhone, planType, mpesaReceipt } = req.body;
    if (!rawPhone) return res.status(400).json({ error: 'Phone number required' });

    const phone = normalizePhone(rawPhone);
    const daysMap = { daily: 1, weekly: 7, monthly: 30 };
    const daysToAdd = daysMap[planType] || 1;

    let user = await UserAccess.findOne({ phone });
    if (!user) {
      user = await UserAccess.create({
        phone,
        waiverExpiry: new Date(Date.now() - 1000),
      });
    }

    const baseTime = (user.subscriptionExpiry && user.subscriptionExpiry > new Date())
      ? user.subscriptionExpiry.getTime()
      : Date.now();

    user.subscriptionExpiry = new Date(baseTime + daysToAdd * 24 * 60 * 60 * 1000);
    if (mpesaReceipt) user.lastMpesaReceipt = mpesaReceipt;
    await user.save();

    res.json({
      success: true,
      hasAccess: true,
      subscriptionExpiry: user.subscriptionExpiry,
    });
  } catch (err) {
    console.error('Grant access error:', err.message);
    res.status(500).json({ error: 'Failed to update subscription' });
  }
});

// POST /api/access/make-admin - Upgrades user to admin via secret key 775067
app.post('/api/access/make-admin', async (req, res) => {
  try {
    const { phone: rawPhone, secretKey } = req.body;
    if (secretKey !== '775067') {
      return res.status(403).json({ error: 'Invalid secret key' });
    }
    if (!rawPhone) {
      return res.status(400).json({ error: 'Phone number required' });
    }

    const phone = normalizePhone(rawPhone);
    let user = await UserAccess.findOne({ phone });

    if (!user) {
      user = await UserAccess.create({
        phone,
        role: 'admin',
        waiverExpiry: new Date(Date.now() + 7 * 24 * 60 * 60 * 1000),
      });
    } else {
      user.role = 'admin';
      await user.save();
    }

    res.json({
      success: true,
      message: 'User successfully upgraded to admin',
      isAdmin: true,
      hasAccess: true,
    });
  } catch (err) {
    console.error('Make admin error:', err.message);
    res.status(500).json({ error: 'Server error upgrading user' });
  }
});

app.listen(PORT, '0.0.0.0', () => {
  console.log(`Server active on port ${PORT}`);
});
app.use('/api/insights', require('./routes/insights'));
'use strict';

// backend/routes/insights.js
// GET /api/insights?home=&away=&kickoff=<ISO>&league=
//
// Environment variables (set them on Render, never in the app):
//   API_FOOTBALL_KEY            lineups, injuries, recent matches (api-football.com / api-sports.io)
//   ANTHROPIC_API_KEY           optional, switches on manager briefings (web search summary)
//   BRIEFING_MODEL              optional, default claude-haiku-5-5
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

// ---------------------------------------------------------- manager briefings
const briefingState = new Map(); // key -> { status, data, at }

async function generateBriefing(home, away, league, kickoffIso) {
  const prompt =
    'Find what the managers said before this football match, using web search.\n' +
    'Match: ' + home + ' vs ' + away + (league ? ' (' + league + ')' : '') + ', kickoff ' + kickoffIso + '.\n' +
    'Use only reports from the last 3 days. For each team write 3 to 4 short bullets covering team news, ' +
    'tactical approach, rotation plans and expectations, but only where a source says it. ' +
    'If you find nothing for a team, return an empty list for it. Do not guess.\n' +
    'Reply with JSON only, in this shape: {"home":["..."],"away":["..."]}';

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
        model: BRIEFING_MODEL,
        max_tokens: 1500,
        // Check the current web search tool version in Anthropic's docs.
        tools: [{ type: 'web_search_20250305', name: 'web_search', max_uses: 4 }],
        messages: [{ role: 'user', content: prompt }],
      }),
    },
    90000
  );

  const blocks = data.content || [];
  const text = blocks.filter((b) => b.type === 'text').map((b) => b.text).join('\n');
  const match = text.match(/\{[\s\S]*\}/);
  let parsed = { home: [], away: [] };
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

  const clean = (list) =>
    (Array.isArray(list) ? list : []).map((x) => String(x)).filter(Boolean).slice(0, 4);
  return { home: clean(parsed.home), away: clean(parsed.away), sources: sources.slice(0, 5) };
}

function briefingFor(key, home, away, league, kickoffIso) {
  if (!ANTHROPIC_KEY) return { status: 'not_configured' };
  const hoursToKickoff = (new Date(kickoffIso).getTime() - Date.now()) / HOUR;
  if (hoursToKickoff > 48) return { status: 'unavailable' };

  const st = briefingState.get(key);
  if (st && st.status === 'ok' && Date.now() - st.at < 4 * HOUR) {
    return { status: 'ok', updatedAt: new Date(st.at).toISOString(), ...st.data };
  }
  if (st && st.status === 'pending') return { status: 'pending' };
  if (st && st.status === 'failed' && Date.now() - st.at < 30 * MIN) return { status: 'unavailable' };

  briefingState.set(key, { status: 'pending', at: Date.now() });
  generateBriefing(home, away, league, kickoffIso)
    .then((data) => briefingState.set(key, { status: 'ok', data, at: Date.now() }))
    .catch((e) => {
      console.error('Briefing failed:', e.message);
      briefingState.set(key, { status: 'failed', at: Date.now() });
    });
  return { status: 'pending' };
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


