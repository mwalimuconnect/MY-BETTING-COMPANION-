const express = require('express');
const axios = require('axios');
const mongoose = require('mongoose');
const app = express();
const footballRoutes = require('./routes/football');

app.set('trust proxy', 1);
app.use('/api/football', footballRoutes);
app.use('/api/insights', require('./routes/insights'));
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
const MIN_GAMES = 3;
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
  const htftCounts = {};
  let htftTotal = 0;
  let htFirstGoals = 0; // goals scored in the first half
  let htFullGoals = 0;  // full-time goals, for the same matches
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
  const names = {};
  const h2h = {};
  let homeGoals = 0;
  let awayGoals = 0;

  const team = (id) => {
    if (!teams[id]) teams[id] = { gf: 0, ga: 0, n: 0, form: [], recent: [] };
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
    names[m.homeTeam.id] = m.homeTeam.shortName || m.homeTeam.name;
    names[m.awayTeam.id] = m.awayTeam.shortName || m.awayTeam.name;
    const htScore = m.score.halfTime;
    if (htScore && htScore.home != null && htScore.away != null) {
      const code2 = (x, y) => (x > y ? 'H' : x === y ? 'D' : 'A');
      const key = code2(htScore.home, htScore.away) + code2(gh, ga);
      htftCounts[key] = (htftCounts[key] || 0) + 1;
      htftTotal++;
      htFirstGoals += htScore.home + htScore.away;
      htFullGoals += gh + ga;
    }
    h.recent.push({ utcDate: m.utcDate, venue: 'H', opponent: names[m.awayTeam.id], gf: gh, ga: ga, result: gh > ga ? 'W' : gh === ga ? 'D' : 'L' });
    a.recent.push({ utcDate: m.utcDate, venue: 'A', opponent: names[m.homeTeam.id], gf: ga, ga: gh, result: ga > gh ? 'W' : ga === gh ? 'D' : 'L' });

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

  for (const t of Object.values(teams)) t.recent = t.recent.slice(-5);

  const n = finished.length;
  const avgHome = homeGoals / n;
  const avgAway = awayGoals / n;
  const avgTeam = (avgHome + avgAway) / 2;
  if (avgTeam <= 0) return null;

  return { teams, names, avgHome, avgAway, avgTeam, h2h, htftCounts, htftTotal, htFirstGoals, htFullGoals };
}

// Half-time / full-time probabilities for one league, measured from its
// finished matches and shrunk toward the all-league pattern. Returns each of
// the nine outcomes (HH, HD, HA, DH, ...) as a percentage, with the sample size.
const HTFT_KEYS = ['HH', 'HD', 'HA', 'DH', 'DD', 'DA', 'AH', 'AD', 'AA'];
const HTFT_SHRINK = 30;

function htftFor(r) {
  let gTotal = 0;
  const gCounts = {};
  for (const other of Object.values(ratings)) {
    gTotal += other.htftTotal || 0;
    for (const k of HTFT_KEYS) gCounts[k] = (gCounts[k] || 0) + (other.htftCounts?.[k] || 0);
  }
  const lCounts = r.htftCounts || {};
  const lTotal = r.htftTotal || 0;

  const raw = {};
  for (const k of HTFT_KEYS) {
    const globalP = gTotal > 0 ? (gCounts[k] || 0) / gTotal : 1 / HTFT_KEYS.length;
    raw[k] = ((lCounts[k] || 0) + HTFT_SHRINK * globalP) / (lTotal + HTFT_SHRINK);
  }
  const sum = HTFT_KEYS.reduce((a, k) => a + raw[k], 0);
  const probs = {};
  for (const k of HTFT_KEYS) probs[k] = +((raw[k] / sum) * 100).toFixed(1);
  return { probs, sample: lTotal, allLeaguesSample: gTotal };
}

// The share of goals scored in the first half, measured from this league's
// finished matches with a half-time score. Leagues with few goals are pulled
// toward the all-league share, so small samples don't give extreme figures.
const FIRST_HALF_SHRINK_GOALS = 300;

function firstHalfShare(r) {
  let gFirst = 0;
  let gFull = 0;
  for (const other of Object.values(ratings)) {
    gFirst += other.htFirstGoals || 0;
    gFull += other.htFullGoals || 0;
  }
  const allShare = gFull > 0 ? gFirst / gFull : 0.45; // fallback until data exists
  const lFirst = r.htFirstGoals || 0;
  const lFull = r.htFullGoals || 0;
  const share = (lFirst + FIRST_HALF_SHRINK_GOALS * allShare) / (lFull + FIRST_HALF_SHRINK_GOALS);
  return { share, sample: r.htftTotal || 0, allLeaguesSample: gFull > 0 ? Object.values(ratings).reduce((a, o) => a + (o.htftTotal || 0), 0) : 0 };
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

  let pH = 0, pD = 0, pA = 0, pOver15 = 0, pOver = 0, pUnder45 = 0, pBtts = 0, total = 0;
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
// Half with most goals: first and second half goals are treated as
  // independent Poisson counts, split by the measured first-half share.
  const split = firstHalfShare(r);
  const lambdaT = lambdaHome + lambdaAway;
  const HALF_MAX = 14;
  const h1 = [];
  const h2 = [];
  for (let k = 0; k <= HALF_MAX; k++) {
    h1.push(poisson(k, split.share * lambdaT));
    h2.push(poisson(k, (1 - split.share) * lambdaT));
  }
  let firstMore = 0;
  let secondMore = 0;
  let halfAll = 0;
  for (let i = 0; i <= HALF_MAX; i++) {
    for (let j = 0; j <= HALF_MAX; j++) {
      const p = h1[i] * h2[j];
      halfAll += p;
      if (i > j) firstMore += p;
      else if (j > i) secondMore += p;
    }
  }
  const firstHalfGoalsProb = Math.round((firstMore / halfAll) * 100);
  const secondHalfGoalsProb = Math.round((secondMore / halfAll) * 100);

  // First-half markets, using the measured first-half share of goals.
  const fhHome = split.share * lambdaHome;
  const fhAway = split.share * lambdaAway;
  const fhTotal = fhHome + fhAway;
  const firstHalfOver05Prob = Math.round((1 - Math.exp(-fhTotal)) * 100);
  const firstHalfOver15Prob = Math.round((1 - Math.exp(-fhTotal) * (1 + fhTotal)) * 100);
  const firstHalfBttsProb = Math.round((1 - Math.exp(-fhHome)) * (1 - Math.exp(-fhAway)) * 100);

  const htft = htftFor(r);

  // Most likely scorelines. Half-time uses the measured first-half share; the
  // full-time scoreline uses the same team strengths as the other markets.
  const htLamH = split.share * lambdaHome;
  const htLamA = split.share * lambdaAway;
  const htScores = [];
  const ftScores = [];
  for (let i = 0; i <= 6; i++) {
    for (let j = 0; j <= 6; j++) {
      htScores.push({ score: `${i}-${j}`, p: poisson(i, htLamH) * poisson(j, htLamA) });
      ftScores.push({ score: `${i}-${j}`, p: poisson(i, lambdaHome) * poisson(j, lambdaAway) });
    }
  }
  const topThree = (arr) =>
    arr.sort((a, b) => b.p - a.p).slice(0, 3).map((x) => ({ score: x.score, prob: +(x.p * 100).toFixed(1) }));
  const halfTimeCorrectScores = topThree(htScores);
  const fullTimeCorrectScores = topThree(ftScores);

  // Half-time 1X2, summed from the measured half-time / full-time outcomes.
  const sumHt = (keys) => keys.reduce((a, k) => a + (htft.probs[k] || 0), 0);
  const halfTime1x2 = {
    home: +sumHt(['HH', 'HD', 'HA']).toFixed(1),
    draw: +sumHt(['DH', 'DD', 'DA']).toFixed(1),
    away: +sumHt(['AH', 'AD', 'AA']).toFixed(1),
  };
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
    firstHalfGoalsProb,
    secondHalfGoalsProb,
    firstHalfOver05Prob,
    firstHalfOver15Prob,
    firstHalfBttsProb,
    htft: htft.probs,
    halfTime1x2,
    halfTimeCorrectScores,
    fullTimeCorrectScores,
    firstHalfShare: Math.round(split.share * 1000) / 10,
    firstHalfShareSample: split.sample,
    firstHalfShareAllLeaguesSample: split.allLeaguesSample,
    htftSample: htft.sample,
    htftAllLeaguesSample: htft.allLeaguesSample,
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
  const halfTime = (item.score && item.score.halfTime) || {};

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
  console.error('predictMatch failed:', code, e.message);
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
    firstHalfOver05Prob: pred ? pred.firstHalfOver05Prob ?? null : null,
    firstHalfOver15Prob: pred ? pred.firstHalfOver15Prob ?? null : null,
    firstHalfBttsProb: pred ? pred.firstHalfBttsProb ?? null : null,
    htft: pred ? pred.htft ?? null : null,
    halfTime1x2: pred ? pred.halfTime1x2 ?? null : null,
    halfTimeCorrectScores: pred ? pred.halfTimeCorrectScores ?? [] : [],
    fullTimeCorrectScores: pred ? pred.fullTimeCorrectScores ?? [] : [],
    firstHalfShare: pred ? pred.firstHalfShare ?? null : null,
    firstHalfShareSample: pred ? pred.firstHalfShareSample ?? 0 : 0,
    htftSample: pred ? pred.htftSample ?? 0 : 0,
    htftAllLeaguesSample: pred ? pred.htftAllLeaguesSample ?? 0 : 0,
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
    // Half-time score, e.g. "1-0". Empty when not finished or not reported.
    halfTimeScore:
      isFinished && halfTime.home != null && halfTime.away != null
        ? `${halfTime.home}-${halfTime.away}`
        : '',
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

const PAST_CACHE_MS = 10 * 60 * 1000;
let pastCache = { data: null, fetchedAt: 0 };

// Last 7 days of finished matches. Retried once, and if both attempts fail the
// last good copy is used, so finished matches don't vanish for a minute.
async function fetchPastMatches() {
  if (pastCache.data && Date.now() - pastCache.fetchedAt < PAST_CACHE_MS) {
    return pastCache.data;
  }
  if (!FOOTBALL_DATA_TOKEN) throw new Error('no football-data token');

  let lastErr = null;
  for (let attempt = 1; attempt <= 2; attempt++) {
    try {
      const r = await requestMatches(utcDateOffset(-DAYS_BACK), utcDateOffset(0));
      const data = r.data.matches || [];
      pastCache = { data, fetchedAt: Date.now() };
      return data;
    } catch (e) {
      lastErr = e;
      console.error(`football-data (past) attempt ${attempt} failed:`, e.message);
    }
  }
  if (pastCache.data) {
    console.warn('Using the last good copy of past matches');
    return pastCache.data;
  }
  throw lastErr;
}

async function fetchMatchWindow() {
  const now = Date.now();
  if (cache.data && now - cache.fetchedAt < CACHE_TTL_MS) {
    return cache.data;
  }
     
  const [pastR, futureR, extraR] = await Promise.allSettled([
  fetchPastMatches(),
  FOOTBALL_DATA_TOKEN ? requestMatches(utcDateOffset(0), utcDateOffset(DAYS_AHEAD + 1)) : Promise.reject(new Error('no football-data token')),
  fetchExtraLeagueFixtures(),
]);
  if (pastR.status === 'rejected') console.error('football-data (past) failed:', pastR.reason && pastR.reason.message);
  if (futureR.status === 'rejected') console.error('football-data (future) failed:', futureR.reason && futureR.reason.message);
  if (extraR.status === 'rejected') console.error('API-Football failed:', extraR.reason && extraR.reason.message);

  const past = pastR.status === 'fulfilled' ? pastR.value : [];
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

// Shapes one team's rating and its last five matches, or null if the team
// is not in the ratings for that competition.
function teamRecentPayload(code, teamId) {
  const r = ratings[code];
  const t = r && r.teams[teamId];
  if (!t || t.n === 0) return null;

  const K = SHRINK_GAMES;
  const attack = (t.gf + K * r.avgTeam) / (t.n + K) / r.avgTeam;
  const defence = (t.ga + K * r.avgTeam) / (t.n + K) / r.avgTeam;

  return {
    teamId,
    team: (r.names || {})[teamId] || '',
    competition: code,
    matchesPlayed: t.n,
    avgGoalsFor: +(t.gf / t.n).toFixed(2),
    avgGoalsAgainst: +(t.ga / t.n).toFixed(2),
    attackRating: +attack.toFixed(2),   // above 1 scores more than the league average
    defenceRating: +defence.toFixed(2), // below 1 concedes less than the league average
    last5: [...t.recent].reverse().map((m) => ({
      date: formatEatDate(m.utcDate),
      venue: m.venue,                   // H = home, A = away
      opponent: m.opponent,
      score: `${m.gf}-${m.ga}`,
      result: m.result,                 // W, D or L for this team
      goalsFor: m.gf,
      goalsAgainst: m.ga,
      cards: null,                      // N/A until a stats source is restored
      corners: null,
    })),
  };
}

// Club words that don't identify a team ("Crystal Palace FC" -> "crystal palace").
const CLUB_WORDS = new Set(['fc', 'afc', 'cf', 'sc', 'ac', 'cd', 'ca', 'club', 'the']);

function teamKey(name) {
  return String(name || '')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, ' ')
    .trim()
    .split(' ')
    .filter((w) => w && !CLUB_WORDS.has(w))
    .join(' ');
}

// Finds a team id by the name the fixture displays. Matches on the cleaned
// name, so "Crystal Palace FC" finds "Crystal Palace".
function findTeamId(code, name) {
  const r = ratings[code];
  const wanted = teamKey(name);
  if (!r || !wanted) return null;
  for (const [id, shown] of Object.entries(r.names || {})) {
    const have = teamKey(shown);
    if (have && (have === wanted || have.includes(wanted) || wanted.includes(have))) {
      return id;
    }
  }
  return null;
}

// GET /api/team/recent?name=Arsenal&code=PL
app.get('/api/team/recent', (req, res) => {
  const code = String(req.query.code || '').toUpperCase();
  const name = String(req.query.name || '');
  const codes = code ? [code] : Object.keys(ratings);

  for (const c of codes) {
    const id = findTeamId(c, name);
    if (!id) continue;
    const payload = teamRecentPayload(c, id);
    if (payload) return res.json(payload);
  }
  res.status(404).json({ error: 'Team not found in the current ratings' });
});

// External links shown in the match hub. Edit here to change them without an
// app release. Check each URL works before relying on it.
const LINK_SOURCES = {
  PL: { name: 'Premier League', table: 'https://www.premierleague.com/tables' },
  ELC: { name: 'Championship', table: 'https://www.bbc.co.uk/sport/football/championship/table' },
};
const TEAM_NEWS_SEARCH = 'https://www.bbc.co.uk/search?q=';

// Third-party hubs shown as links in the Sources card. Fill in each url.
// Links only: the app opens these sites and does not copy their data.
const SECTION_LINKS = {
  scout: { name: 'The Prism (scout report)', url: '' },
  lineups: { name: 'Sportsgambler lineups', url: '' },
  injuries: { name: 'Sportsgambler injuries', url: '' },
  briefings: { name: 'Manager briefings', url: '' },
};

// GET /api/links?code=PL -> league table link and the team-news search base.
app.get('/api/links', (req, res) => {
  const code = String(req.query.code || '').toUpperCase();
  res.json({
    league: LINK_SOURCES[code] || null,
    teamSearch: TEAM_NEWS_SEARCH,
    sections: SECTION_LINKS,
  });
});

// Official club websites, read from football-data's team list for each
// competition. Cached for a day so the API limit is not used up.
const CLUB_SITE_CACHE_MS = 24 * 60 * 60 * 1000;
const clubSiteCache = {}; // competition code -> { at, teams }

async function clubSitesFor(code) {
  const hit = clubSiteCache[code];
  if (hit && Date.now() - hit.at < CLUB_SITE_CACHE_MS) return hit.teams;
  if (!FOOTBALL_DATA_TOKEN) return [];

  const res = await axios.get(
    `https://api.football-data.org/v4/competitions/${code}/teams`,
    { headers: { 'X-Auth-Token': FOOTBALL_DATA_TOKEN }, timeout: 20000 }
  );
  const teams = (res.data.teams || []).map((t) => ({
    name: t.name,
    website: t.website || null,
    keys: [t.name, t.shortName, t.tla].filter(Boolean).map(teamKey),
  }));
  clubSiteCache[code] = { at: Date.now(), teams };
  return teams;
}

// GET /api/club-site?name=Arsenal&code=PL -> the club's official website.
app.get('/api/club-site', async (req, res) => {
  try {
    const code = String(req.query.code || '').toUpperCase();
    const wanted = teamKey(String(req.query.name || ''));
    if (!code || !wanted) {
      return res.status(400).json({ error: 'name and code are required' });
    }
    const teams = await clubSitesFor(code);
    const found = teams.find((t) =>
      t.keys.some((k) => k && (k === wanted || k.includes(wanted) || wanted.includes(k)))
    );
    if (!found || !found.website) {
      return res.status(404).json({ error: 'No official site found for that club' });
    }
    res.json({ name: found.name, website: found.website });
  } catch (err) {
    console.error('Club site error:', err.message);
    res.status(502).json({ error: 'Could not load club sites' });
  }
});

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
const crypto = require('crypto');
const DAY_MS = 24 * 60 * 60 * 1000;
const PIN_ITERATIONS = 100000;

const userAccessSchema = new mongoose.Schema(
  {
    phone: { type: String, required: true, unique: true, trim: true },
    name: { type: String, default: '' },
    pin: { type: String, default: '' }, // legacy plain-text PIN, cleared after migration
    pinHash: { type: String, default: '' },
    pinSalt: { type: String, default: '' },
    role: { type: String, enum: ['user', 'admin'], default: 'user' },
    waiverExpiry: { type: Date, required: true },
    subscriptionExpiry: { type: Date, default: null },
    lastMpesaReceipt: { type: String, default: '' },
  },
  { timestamps: true }
);

const UserAccess = mongoose.model('UserAccess', userAccessSchema);

const ADMIN_PHONES = ['254712489816'];

function normalizePhone(phone) {
  let cleaned = String(phone).replace(/\s+/g, '').replace(/^\+/, '');
  if (cleaned.startsWith('0')) cleaned = '254' + cleaned.slice(1);
  return cleaned;
}

// ---------- PIN helpers (the PIN is stored only as a salted hash) ----------
function makePinHash(pin) {
  const pinSalt = crypto.randomBytes(16).toString('hex');
  const pinHash = crypto
    .pbkdf2Sync(String(pin), pinSalt, PIN_ITERATIONS, 32, 'sha256')
    .toString('hex');
  return { pinSalt, pinHash };
}

function pinMatches(user, pin) {
  if (!user.pinHash || !user.pinSalt) return false;
  const candidate = crypto.pbkdf2Sync(String(pin), user.pinSalt, PIN_ITERATIONS, 32, 'sha256');
  const stored = Buffer.from(user.pinHash, 'hex');
  return stored.length === candidate.length && crypto.timingSafeEqual(stored, candidate);
}

// One rule for everyone: admins, waiver users and paid subscribers get in.
// The PIN is never included in this payload.
function accessPayload(user) {
  const now = new Date();
  const isAdmin = user.role === 'admin';
  const inWaiver = now < user.waiverExpiry;
  const inSubscription = !!(user.subscriptionExpiry && now < user.subscriptionExpiry);
  return {
    hasAccess: isAdmin || inWaiver || inSubscription,
    isAdmin,
    inWaiver,
    remainingWaiverDays: inWaiver ? Math.ceil((user.waiverExpiry - now) / DAY_MS) : 0,
    waiverExpiry: user.waiverExpiry,
    subscriptionExpiry: user.subscriptionExpiry,
    name: user.name || '',
  };
}

// ---------------------------------------------------------------------------
// POST /api/access/check  { phone, name? }
// Access status only (used by SlipAccessManager). Creates the account with
// the 7-day trial if it does not exist. Does not accept or return a PIN.
// ---------------------------------------------------------------------------
app.post('/api/access/check', async (req, res) => {
  try {
    const rawPhone = req.body.phone;
    if (!rawPhone) return res.status(400).json({ error: 'Phone number required' });

    const phone = normalizePhone(rawPhone);
    let user = await UserAccess.findOne({ phone });
    if (!user) {
      user = await UserAccess.create({
        phone,
        name: req.body.name || '',
        role: ADMIN_PHONES.includes(phone) ? 'admin' : 'user',
        waiverExpiry: new Date(Date.now() + 7 * DAY_MS),
      });
    }
    return res.json(accessPayload(user));
  } catch (err) {
    console.error('Access check error:', err.message);
    return res.status(500).json({ error: 'Server error checking access' });
  }
});

// ---------------------------------------------------------------------------
// POST /api/access/login  { phone, pin }
// New number: creates the account with the 7-day trial and sets the PIN.
// Known number: the PIN is checked here, on the server. Wrong PIN -> 401.
// ---------------------------------------------------------------------------
app.post('/api/access/login', async (req, res) => {
  try {
    const phone = normalizePhone(req.body.phone || '');
    const pin = String(req.body.pin || '').trim();
    if (!phone || !/^\d{4}$/.test(pin)) {
      return res.status(400).json({ error: 'Phone number and a 4-digit PIN are required' });
    }

    const isAdminPhone = ADMIN_PHONES.includes(phone);
    let user = await UserAccess.findOne({ phone });

    if (!user) {
      user = await UserAccess.create({
        phone,
        role: isAdminPhone ? 'admin' : 'user',
        waiverExpiry: new Date(Date.now() + 7 * DAY_MS),
        ...makePinHash(pin),
      });
    } else if (user.pinHash && user.pinSalt) {
      if (!pinMatches(user, pin)) return res.status(401).json({ error: 'Wrong PIN' });
    } else if (user.pin) {
      // Older account with a plain-text PIN: check it once, then store a hash.
      if (user.pin !== pin) return res.status(401).json({ error: 'Wrong PIN' });
      Object.assign(user, makePinHash(pin));
      user.pin = '';
      await user.save();
    } else {
      // Older account with no PIN yet: this sign-in sets it.
      Object.assign(user, makePinHash(pin));
      await user.save();
    }

    if (isAdminPhone && user.role !== 'admin') {
      user.role = 'admin';
      await user.save();
    }
    return res.json(accessPayload(user));
  } catch (err) {
    console.error('Login error:', err.message);
    return res.status(500).json({ error: 'Server error signing in' });
  }
});

// ---------------------------------------------------------------------------
// POST /api/access/status  { phone }
// Used after the fingerprint unlock on a phone that already signed in.
// Returns 404 for a number that has never signed in.
// ---------------------------------------------------------------------------
app.post('/api/access/status', async (req, res) => {
  try {
    const phone = normalizePhone(req.body.phone || '');
    const user = phone ? await UserAccess.findOne({ phone }) : null;
    if (!user) return res.status(404).json({ error: 'Not registered' });
    return res.json(accessPayload(user));
  } catch (err) {
    console.error('Status error:', err.message);
    return res.status(500).json({ error: 'Server error checking status' });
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

    Object.assign(user, makePinHash(String(newPin)));
    user.pin = '';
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

    user.subscriptionExpiry = new Date(baseTime + daysToAdd * DAY_MS);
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
        waiverExpiry: new Date(Date.now() + 7 * DAY_MS),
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
// ============================================================================
// server_app_update.js  (replace the earlier version in server.js, before app.listen)
//
// GET /api/app-version  -> latest release info. apkUrl points at this server.
// GET /api/app-download -> streams the latest APK from the GitHub release.
//
// The APK is never stored on Render, so nothing is lost when the server
// redeploys. Requires axios, which server.js already uses.
// ============================================================================

const RELEASE_REPO = 'mwalimuconnect/MY-BETTING-COMPANION-';
const RELEASE_CACHE_MS = 10 * 60 * 1000;
const APP_PUBLIC_BASE = process.env.APP_PUBLIC_BASE || 'https://my-betting-companion.onrender.com';
let releaseCache = { at: 0, data: null };

async function latestRelease() {
  if (releaseCache.data && Date.now() - releaseCache.at < RELEASE_CACHE_MS) {
    return releaseCache.data;
  }
  // github.com redirects /releases/latest to the newest tag. This avoids the
  // GitHub API, whose unauthenticated limit is shared by Render's IP addresses.
  const res = await axios.get(`https://github.com/${RELEASE_REPO}/releases/latest`, {
    maxRedirects: 0,
    validateStatus: (code) => code === 301 || code === 302,
    timeout: 15000,
  });
  const location = res.headers.location || '';   // ...releases/tag/v1.0.42
  const tagMatch = location.match(/\/releases\/tag\/([^/?#]+)$/);
  if (!tagMatch) throw new Error(`could not read the latest tag from "${location}"`);
  const tag = decodeURIComponent(tagMatch[1]);
  const buildMatch = tag.match(/(\d+)$/);

  const data = {
    latestBuildNumber: buildMatch ? Number(buildMatch[1]) : 0,
    latestVersionName: tag.replace(/^v/, ''),
    githubApkUrl: `https://github.com/${RELEASE_REPO}/releases/download/${tag}/app-release.apk`,
    releaseNotes: '',
  };
  releaseCache = { at: Date.now(), data };
  return data;
}

app.get('/api/app-version', async (req, res) => {
  try {
    const latest = await latestRelease();
    res.json({
      latestBuildNumber: latest.latestBuildNumber,
      latestVersionName: latest.latestVersionName,
      releaseNotes: latest.releaseNotes,
      apkUrl: latest.githubApkUrl ? `${APP_PUBLIC_BASE}/api/app-download` : null,
      minBuildNumber: Number(process.env.APP_MIN_BUILD || 0),
    });
  } catch (err) {
    console.error('App version error:', err.message);
    res.status(502).json({ error: 'Could not check for updates' });
  }
});

app.get('/api/app-download', async (req, res) => {
  try {
    const latest = await latestRelease();
    if (!latest.githubApkUrl) {
      return res.status(404).json({ error: 'No APK published yet' });
    }
    // Send the phone straight to the GitHub release file. Streaming through
    // Render could cut the download short and leave an invalid APK.
    res.redirect(302, latest.githubApkUrl);
  } catch (err) {
    console.error('App download error:', err.message);
    res.status(502).json({ error: 'Could not fetch the update' });
  }
});


// ---------- Walk-forward backtest ----------
// Each finished match is predicted using only the matches played before it,
// then compared with the real result. Nothing from the future is used.
const BACKTEST_MIN_TRAIN = 60;
const backtestState = { status: 'idle', startedAt: null, finishedAt: null, results: null, error: null };

const roundTo3 = (x) => Math.round(x * 1000) / 1000;
const outcome3 = (a, b) => (a > b ? 'H' : a === b ? 'D' : 'A');
const hasHalf = (m) => m.score && m.score.halfTime && m.score.halfTime.home != null && m.score.halfTime.away != null;
const finalOf = (m) => [m.score.fullTime.home, m.score.fullTime.away];
const halfOf = (m) => [m.score.halfTime.home, m.score.halfTime.away];

function newBinary() {
  return { n: 0, ll: 0, llBase: 0, brier: 0, brierBase: 0, buckets: Array.from({ length: 5 }, () => ({ n: 0, hits: 0, predSum: 0 })) };
}
function newMulti() { return { n: 0, ll: 0, llBase: 0 }; }
function newScore() { return { n: 0, top1: 0, top3: 0, baseTop1: 0, baseTop3: 0 }; }

function addBinary(m, p, base, hit) {
  const y = hit ? 1 : 0;
  const pc = Math.min(Math.max(p, 1e-6), 1 - 1e-6);
  const bc = Math.min(Math.max(base, 1e-6), 1 - 1e-6);
  m.n++;
  m.ll += -Math.log(y ? pc : 1 - pc);
  m.llBase += -Math.log(y ? bc : 1 - bc);
  m.brier += (pc - y) ** 2;
  m.brierBase += (bc - y) ** 2;
  const b = m.buckets[Math.min(4, Math.floor(p * 5))];
  b.n++;
  b.hits += y;
  b.predSum += p;
}
function addMulti(m, pActual, baseActual) {
  m.n++;
  m.ll += -Math.log(Math.max(pActual, 1e-6));
  m.llBase += -Math.log(Math.max(baseActual, 1e-6));
}
function addScore(st, predicted, actual, baseList) {
  st.n++;
  if (predicted[0] === actual) st.top1++;
  if (predicted.slice(0, 3).includes(actual)) st.top3++;
  if (baseList[0] === actual) st.baseTop1++;
  if (baseList.slice(0, 3).includes(actual)) st.baseTop3++;
}

function summarizeBinary(m) {
  if (m.n === 0) return { n: 0 };
  return {
    n: m.n,
    observedRate: roundTo3(m.buckets.reduce((a, b) => a + b.hits, 0) / m.n * 100),
    logLoss: roundTo3(m.ll / m.n),
    baselineLogLoss: roundTo3(m.llBase / m.n),
    brier: roundTo3(m.brier / m.n),
    baselineBrier: roundTo3(m.brierBase / m.n),
    calibration: m.buckets.map((b, i) => ({
      band: `${i * 20}-${i * 20 + 19}%`,
      n: b.n,
      predictedAvg: b.n ? roundTo3(b.predSum / b.n * 100) : null,
      observed: b.n ? roundTo3(b.hits / b.n * 100) : null,
    })),
  };
}
function summarizeMulti(m) {
  if (m.n === 0) return { n: 0 };
  return { n: m.n, logLoss: roundTo3(m.ll / m.n), baselineLogLoss: roundTo3(m.llBase / m.n) };
}
function summarizeScore(st) {
  if (st.n === 0) return { n: 0 };
  const pct = (x) => roundTo3(x / st.n * 100);
  return { n: st.n, top1Hit: pct(st.top1), top3Hit: pct(st.top3), baselineTop1Hit: pct(st.baseTop1), baselineTop3Hit: pct(st.baseTop3) };
}

// The three most common scorelines in a list of scorelines.
function topScores(list) {
  const counts = {};
  for (const s of list) counts[s] = (counts[s] || 0) + 1;
  return Object.keys(counts).sort((a, b) => counts[b] - counts[a]);
}

function backtestCompetition(code, rawMatches) {
  const done = rawMatches
    .filter((m) => m.score && m.score.fullTime && m.score.fullTime.home != null && hasHalf(m))
    .sort((a, b) => new Date(a.utcDate) - new Date(b.utcDate));

  const bin = { '1H Over 0.5': newBinary(), '1H Over 1.5': newBinary(), '1H BTTS': newBinary() };
  const multi = { 'HT result': newMulti(), 'HT/FT': newMulti() };
  const score = { 'HT score': newScore(), 'FT score': newScore() };
  let tested = 0;
  let skipped = 0;
  const liveRatings = ratings;

  for (let i = BACKTEST_MIN_TRAIN; i < done.length; i++) {
    const test = done[i];
    const train = done.slice(0, i);
    const trainHalf = train.filter(hasHalf);
    const nHalf = trainHalf.length;

    // Predict from the training matches only. The live ratings are restored
    // in the same synchronous step, so nothing else sees the swap.
    const built = buildRatings(train);
    if (!built) { skipped++; continue; }
    ratings = { [code]: built };
    let pred = null;
    try {
      pred = predictMatch(code, test.homeTeam.id, test.awayTeam.id, test.homeTeam.name, test.awayTeam.name);
    } finally {
      ratings = liveRatings;
    }
    if (!pred || !pred.htft || !pred.halfTime1x2 || !pred.firstHalfOver05Prob) { skipped++; continue; }
    tested++;

    // Baselines use only the training matches, with light smoothing.
    const shareOf = (fn) => (trainHalf.filter(fn).length + 1) / (nHalf + 2);
    const tot = (m) => halfOf(m)[0] + halfOf(m)[1];
    const base05 = shareOf((m) => tot(m) >= 1);
    const base15 = shareOf((m) => tot(m) >= 2);
    const baseBtts = shareOf((m) => halfOf(m)[0] >= 1 && halfOf(m)[1] >= 1);
    const htCount = { H: 0, D: 0, A: 0 };
    const htftCount = {};
    for (const m of trainHalf) {
      const [hh, ha] = halfOf(m);
      const [fh, fa] = finalOf(m);
      const ho = outcome3(hh, ha);
      htCount[ho]++;
      htftCount[ho + outcome3(fh, fa)] = (htftCount[ho + outcome3(fh, fa)] || 0) + 1;
    }

    // Actual results for the test match.
    const [hh, ha] = halfOf(test);
    const [fh, fa] = finalOf(test);
    const htAct = outcome3(hh, ha);
    const ftAct = outcome3(fh, fa);

    addBinary(bin['1H Over 0.5'], pred.firstHalfOver05Prob / 100, base05, hh + ha >= 1);
    addBinary(bin['1H Over 1.5'], pred.firstHalfOver15Prob / 100, base15, hh + ha >= 2);
    addBinary(bin['1H BTTS'], pred.firstHalfBttsProb / 100, baseBtts, hh >= 1 && ha >= 1);

    const htPct = { H: pred.halfTime1x2.home, D: pred.halfTime1x2.draw, A: pred.halfTime1x2.away };
    addMulti(multi['HT result'], (htPct[htAct] || 0) / 100, (htCount[htAct] + 1) / (nHalf + 3));

    const htftKey = htAct + ftAct;
    addMulti(multi['HT/FT'], (pred.htft[htftKey] || 0) / 100, ((htftCount[htftKey] || 0) + 1) / (nHalf + 9));

    const htScores = pred.halfTimeCorrectScores.map((x) => x.score);
    const ftScores = pred.fullTimeCorrectScores.map((x) => x.score);
    addScore(score['HT score'], htScores, `${hh}-${ha}`, topScores(trainHalf.map((m) => halfOf(m).join('-'))));
    addScore(score['FT score'], ftScores, `${fh}-${fa}`, topScores(train.map((m) => finalOf(m).join('-'))));
  }

  return {
    competition: code,
    matchesWithHalfTime: done.length,
    tested,
    skipped,
    markets: {
      '1H Over 0.5': summarizeBinary(bin['1H Over 0.5']),
      '1H Over 1.5': summarizeBinary(bin['1H Over 1.5']),
      '1H BTTS': summarizeBinary(bin['1H BTTS']),
      'HT result': summarizeMulti(multi['HT result']),
      'HT/FT': summarizeMulti(multi['HT/FT']),
      'HT score': summarizeScore(score['HT score']),
      'FT score': summarizeScore(score['FT score']),
    },
  };
}

async function fetchForBacktest(code) {
  try {
    return await fetchCompetitionMatches(code);
  } catch (err) {
    if (err.response && err.response.status === 429) {
      await sleep(65000);
      return fetchCompetitionMatches(code);
    }
    throw err;
  }
}

async function runBacktest() {
  backtestState.status = 'running';
  backtestState.startedAt = new Date().toISOString();
  backtestState.finishedAt = null;
  backtestState.error = null;
  try {
    const out = {};
    for (const code of CORE_COMPETITIONS) {
      const matches = await fetchForBacktest(code);
      out[code] = backtestCompetition(code, matches);
      backtestState.results = { ...out }; // shows each competition as it finishes
      await sleep(7000); // stay under football-data's per-minute limit
    }
    backtestState.status = 'done';
  } catch (err) {
    backtestState.status = 'error';
    backtestState.error = err.message;
  }
  backtestState.finishedAt = new Date().toISOString();
}

// GET /api/backtest shows the latest results. GET /api/backtest?run=1 starts a run.
app.get('/api/backtest', (req, res) => {
  if (req.query.run === '1' && backtestState.status !== 'running') {
    runBacktest();
  }
  res.json(backtestState);
});

app.listen(PORT, '0.0.0.0', () => {
  console.log(`Server active on port ${PORT}`);
});
  
