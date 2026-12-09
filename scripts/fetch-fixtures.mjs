import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';

const leagues = [
  {
    name: 'Premier League',
    url: 'https://1xbet.com/en/line/football/88637-england-premier-league'
  },
  {
    name: 'La Liga',
    url: 'https://1xbet.com/en/line/football/127733-spain-la-liga'
  },
  {
    name: 'Serie A',
    url: 'https://1xbet.com/en/line/football/110163-italy-serie-a'
  }
];

function collectSportsEvents(value, events) {
  if (Array.isArray(value)) {
    for (const item of value) collectSportsEvents(item, events);
    return;
  }
  if (!value || typeof value !== 'object') return;

  const types = Array.isArray(value['@type']) ? value['@type'] : [value['@type']];
  if (types.includes('SportsEvent')) events.push(value);
  for (const child of Object.values(value)) collectSportsEvents(child, events);
}

async function fetchLeagueFixtures(league) {
  const response = await fetch(league.url, {
    headers: {
      accept: 'text/html,application/xhtml+xml',
      'user-agent': 'MatchdayFixtureRefresh/1.0'
    },
    signal: AbortSignal.timeout(30000)
  });
  if (!response.ok) throw new Error(`Could not fetch ${league.name} public page (HTTP ${response.status}).`);

  const html = await response.text();
  const blocks = [...html.matchAll(/<script\b(?=[^>]*type=["']application\/ld\+json["'])[^>]*>([\s\S]*?)<\/script>/gi)];
  if (blocks.length === 0) throw new Error(`No public structured fixture data was found for ${league.name}.`);

  const events = [];
  for (const block of blocks) {
    let data;
    try {
      data = JSON.parse(block[1]);
    } catch (error) {
      throw new Error(`Could not parse ${league.name} public event metadata: ${error.message}`);
    }
    collectSportsEvents(data, events);
  }

  const fixtures = new Map();
  for (const event of events) {
    const homeTeam = event.homeTeam?.name;
    const awayTeam = event.awayTeam?.name;
    const kickoff = Date.parse(event.startDate);
    if (!homeTeam || !awayTeam || !Number.isFinite(kickoff)) {
      throw new Error(`${league.name} public metadata contains an event with missing team names or kickoff time.`);
    }
    if (kickoff <= Date.now()) continue;

    const sourceUrl = event.url || league.url;
    if (new URL(sourceUrl).hostname !== '1xbet.com') {
      throw new Error(`${league.name} public metadata returned an unexpected event link.`);
    }
    fixtures.set(sourceUrl, {
      League: league.name,
      HomeTeam: homeTeam,
      AwayTeam: awayTeam,
      KickoffUtc: new Date(kickoff).toISOString(),
      SourceUrl: sourceUrl
    });
  }
  return [...fixtures.values()];
}

const allFixtures = [];
for (const league of leagues) allFixtures.push(...await fetchLeagueFixtures(league));
allFixtures.sort((a, b) => a.KickoffUtc.localeCompare(b.KickoffUtc) || a.League.localeCompare(b.League));

const destination = resolve(process.argv[2] || 'site/data/fixtures.json');
await mkdir(dirname(destination), { recursive: true });
await writeFile(destination, `${JSON.stringify({
  Source: '1xBet public league pages',
  FetchedAtUtc: new Date().toISOString(),
  Fixtures: allFixtures
}, null, 2)}\n`, 'utf8');
console.log(`Wrote ${allFixtures.length} upcoming fixtures to ${destination}.`);
