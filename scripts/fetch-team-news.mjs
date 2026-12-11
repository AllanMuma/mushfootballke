import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';

const [seedPath = 'data/team-news.json', fixturesPath = 'data/fixtures.json', outputPath = 'site/data/team-news.json'] =
  process.argv.slice(2);
const sources = [
  {
    name: 'Sky Sports',
    type: 'Sky Sports',
    url: 'https://www.skysports.com/rss/11661',
    hosts: ['www.skysports.com']
  },
  {
    name: 'Sky Sports',
    type: 'Sky Sports',
    url: 'https://www.skysports.com/rss/12040',
    hosts: ['www.skysports.com']
  },
  {
    name: 'BBC Sport',
    type: 'BBC Sport',
    url: 'https://feeds.bbci.co.uk/sport/football/rss.xml',
    hosts: ['www.bbc.co.uk', 'www.bbc.com']
  },
  {
    name: 'BBC Sport',
    type: 'BBC Sport',
    url: 'https://feeds.bbci.co.uk/sport/football/premier-league/rss.xml',
    hosts: ['www.bbc.co.uk', 'www.bbc.com']
  },
  {
    name: 'ESPN',
    type: 'ESPN',
    url: 'https://africa.espn.com/espn/rss/soccer/news',
    hosts: ['africa.espn.com', 'www.espn.com', 'espn.com']
  },
  {
    name: 'ESPN',
    type: 'ESPN',
    url: 'https://www.espn.com/espn/rss/soccer/news',
    hosts: ['africa.espn.com', 'www.espn.com', 'espn.com']
  }
];
const sourceNames = ['Sky Sports', 'BBC Sport', 'OneFootball', 'ESPN'];
const unconnectedSources = new Set(['OneFootball']);
const newsKeywords = /\b(injur(?:y|ies|ed)|fitness|sidelined|ruled out|doubt(?:s|ful)?|return(?:s|ing)?|available|absence|hamstring|knee|ankle|surgery|recover(?:y|ing)?|suspend(?:ed|sion)?|team news|line[- ]?up)\b|\b(?:set to|will|could|may|expected to)\s+miss\s+(?:the\s+)?(?:match|game|fixture|season|training|trip|weekend|clash|derby|round)\b/i;
const teamAliases = {
  'Brighton & Hove Albion': ['Brighton', 'Brighton and Hove Albion'],
  'Bournemouth': ['AFC Bournemouth'],
  'Brentford': ['Brentford FC'],
  'Chelsea': ['Chelsea FC'],
  'Leeds United': ['Leeds'],
  'Manchester City': ['Man City'],
  'Manchester United': ['Man Utd', 'Man United'],
  'Newcastle United': ['Newcastle'],
  'Nottingham Forest': ['Nottm Forest'],
  'Ipswich Town': ['Ipswich'],
  'Tottenham Hotspur': ['Tottenham', 'Spurs'],
  'West Ham United': ['West Ham'],
  'Wolverhampton Wanderers': ['Wolves'],
  'Deportivo Alaves': ['Alaves', 'Deportivo Alavés'],
  'Levante UD': ['Levante'],
  'Athletic Bilbao': ['Athletic Club'],
  'Atletico Madrid': ['Atletico'],
  'Real Betis': ['Betis'],
  'Real Sociedad': ['Sociedad'],
  'Racing de Santander': ['Racing Santander', 'Racing Club de Santander'],
  'Deportivo de la Coruna': ['Deportivo La Coruna', 'Deportivo La Coruña'],
  'Malaga': ['Málaga', 'Malaga CF'],
  'Unione Venezia': ['Venezia', 'Venezia FC'],
  'Internazionale Milano': ['Internazionale', 'Inter Milan'],
  'Frosinone Calcio': ['Frosinone'],
  'Bologna 1909': ['Bologna'],
  'Cagliari Calcio': ['Cagliari'],
  'Sassuolo Calcio': ['Sassuolo'],
  'Udinese Calcio': ['Udinese']
};
const maxAgeMs = 30 * 24 * 60 * 60 * 1000;

function decodeXml(value) {
  return value
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
    .replace(/&#(\d+);/g, (_, code) => String.fromCodePoint(Number(code)))
    .replace(/&#x([0-9a-f]+);/gi, (_, code) => String.fromCodePoint(parseInt(code, 16)))
    .replace(/&amp;/g, '&')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .trim();
}

function readTag(xml, name) {
  const match = xml.match(new RegExp(`<${name}(?:\\s[^>]*)?>([\\s\\S]*?)<\\/${name}>`, 'i'));
  return match ? decodeXml(match[1]) : '';
}

function normalize(value) {
  return value.normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .replace(/&/g, ' and ')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim();
}

function findTeams(title, fixtures) {
  const titleText = ` ${normalize(title)} `;
  const knownTeams = new Set(fixtures.flatMap(fixture => [fixture.HomeTeam, fixture.AwayTeam]));
  const matches = [];

  for (const team of knownTeams) {
    const aliases = [team, ...(teamAliases[team] || [])];
    if (aliases.some(alias => titleText.includes(` ${normalize(alias)} `))) {
      matches.push(team);
    }
  }
  return matches;
}

function parseFeed(xml, fixtures, source, now) {
  const reports = [];
  for (const item of xml.matchAll(/<item(?:\s[^>]*)?>([\s\S]*?)<\/item>/gi)) {
    const title = readTag(item[1], 'title');
    const sourceUrl = readTag(item[1], 'link');
    const publishedAt = new Date(readTag(item[1], 'pubDate'));
    if (!title || !newsKeywords.test(title) || !Number.isFinite(publishedAt.getTime()) ||
        publishedAt.getTime() > now || now - publishedAt.getTime() > maxAgeMs) {
      continue;
    }

    let url;
    try {
      url = new URL(sourceUrl);
    } catch {
      continue;
    }
    if (url.protocol !== 'https:' || !source.hosts.includes(url.hostname)) {
      continue;
    }

    for (const team of findTeams(title, fixtures)) {
      reports.push({
        Team: team,
        Title: title,
        PublishedAtUtc: publishedAt.toISOString(),
        SourceUrl: url.toString(),
        SourceType: source.type,
        Status: 'team news'
      });
    }
  }
  return reports;
}

async function fetchFeed(url) {
  const response = await fetch(url, {
    headers: { 'User-Agent': 'MatchdayTeamNews/1.0 (+https://allanmuma.github.io/mushfootballke/)' },
    signal: AbortSignal.timeout(15000)
  });
  if (!response.ok) throw new Error(`RSS request failed (${response.status}): ${url}`);
  const xml = await response.text();
  if (!/<rss(?:\s|>)/i.test(xml)) {
    throw new Error(`The response is not an RSS feed: ${url}`);
  }
  return xml;
}

const seed = JSON.parse((await readFile(resolve(seedPath), 'utf8')).replace(/^\uFEFF/, ''));
const fixtureData = JSON.parse((await readFile(resolve(fixturesPath), 'utf8')).replace(/^\uFEFF/, ''));
if (!Array.isArray(seed.Reports) || !Array.isArray(fixtureData.Fixtures)) {
  throw new Error('Team-news seed or fixture snapshot has an unexpected format.');
}

const now = Date.now();
const collectedReports = [];
const failedSources = [];
const successfulSourceCounts = new Map(sourceNames.map(name => [name, 0]));
for (const sourceUrl of sources) {
  try {
    const xml = await fetchFeed(sourceUrl.url);
    collectedReports.push(...parseFeed(xml, fixtureData.Fixtures, sourceUrl, now));
    successfulSourceCounts.set(sourceUrl.name, successfulSourceCounts.get(sourceUrl.name) + 1);
  } catch (error) {
    failedSources.push(sourceUrl.url);
    console.warn(`::warning::Could not refresh ${sourceUrl.name} feed ${sourceUrl.url}: ${error.message}`);
  }
}
if (failedSources.length === sources.length) {
  throw new Error('All configured football-news RSS feeds failed to refresh.');
}

const newsSources = {};
for (const name of sourceNames) {
  const configuredFeeds = sources.filter(source => source.name === name).length;
  const successfulFeeds = successfulSourceCounts.get(name);
  newsSources[name] = unconnectedSources.has(name)
    ? 'not_configured'
    : successfulFeeds === configuredFeeds
      ? 'configured'
      : successfulFeeds > 0
        ? 'partial'
        : 'unavailable';
}

const uniqueReports = new Map();
for (const report of [...seed.Reports, ...collectedReports]) {
  const sourceUrl = new URL(report.SourceUrl);
  const numericPathParts = sourceUrl.pathname.split('/').filter(part => /^\d{6,}$/.test(part));
  sourceUrl.search = '';
  sourceUrl.hash = '';
  const storyKey = numericPathParts.length > 0 ? numericPathParts[numericPathParts.length - 1] : sourceUrl.toString();
  const key = `${normalize(report.Team)}|${report.SourceType}|${storyKey}`;
  if (!uniqueReports.has(key)) uniqueReports.set(key, report);
}
const reports = [...uniqueReports.values()]
  .filter(report => Number.isFinite(Date.parse(report.PublishedAtUtc)) &&
    now - Date.parse(report.PublishedAtUtc) <= maxAgeMs)
  .sort((a, b) => Date.parse(b.PublishedAtUtc) - Date.parse(a.PublishedAtUtc));

const feed = {
  ...seed,
  Status: 'configured',
  OfficialStatus: seed.Status === 'configured' ? 'configured' : 'not_configured',
  SupplementalStatus: Object.values(newsSources).every(status => status === 'configured')
    ? 'configured'
    : 'partial',
  NewsSources: newsSources,
  FetchedAtUtc: new Date(now).toISOString(),
  Reports: reports
};
const destination = resolve(outputPath);
await mkdir(dirname(destination), { recursive: true });
await writeFile(destination, `${JSON.stringify(feed, null, 2)}\n`, 'utf8');
console.log(`Collected ${collectedReports.length} media team-news item(s); source status: ${JSON.stringify(newsSources)}; wrote ${reports.length} report(s) to ${destination}.`);
