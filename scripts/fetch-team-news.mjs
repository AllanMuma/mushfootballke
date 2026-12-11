import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';

const [seedPath = 'data/team-news.json', fixturesPath = 'data/fixtures.json', outputPath = 'site/data/team-news.json'] =
  process.argv.slice(2);
const sources = [
  'https://www.skysports.com/rss/11661',
  'https://www.skysports.com/rss/12040'
];
const newsKeywords = /\b(injur(?:y|ies|ed)|fitness|sidelined|ruled out|doubt(?:s|ful)?|return(?:s|ing)?|available|absence|hamstring|knee|ankle|surgery|recover(?:y|ing)?|miss(?:es|ing)?|suspend(?:ed|sion)?|team news|line[- ]?up)\b/i;
const teamAliases = {
  'Brighton & Hove Albion': ['Brighton', 'Brighton and Hove Albion'],
  'Manchester City': ['Man City'],
  'Manchester United': ['Man Utd', 'Man United'],
  'Newcastle United': ['Newcastle'],
  'Nottingham Forest': ['Nottm Forest'],
  'Tottenham Hotspur': ['Tottenham', 'Spurs'],
  'West Ham United': ['West Ham'],
  'Wolverhampton Wanderers': ['Wolves'],
  'Athletic Bilbao': ['Athletic Club'],
  'Atletico Madrid': ['Atletico'],
  'Real Betis': ['Betis'],
  'Real Sociedad': ['Sociedad'],
  'Internazionale Milano': ['Internazionale', 'Inter Milan'],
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

function parseFeed(xml, fixtures, now) {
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
    if (url.protocol !== 'https:' || !['skysports.com', 'www.skysports.com'].includes(url.hostname)) {
      continue;
    }

    for (const team of findTeams(title, fixtures)) {
      reports.push({
        Team: team,
        Title: title,
        PublishedAtUtc: publishedAt.toISOString(),
        SourceUrl: url.toString(),
        SourceType: 'Sky Sports',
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
  if (!response.ok) throw new Error(`Sky Sports RSS request failed (${response.status}): ${url}`);
  return response.text();
}

const seed = JSON.parse((await readFile(resolve(seedPath), 'utf8')).replace(/^\uFEFF/, ''));
const fixtureData = JSON.parse((await readFile(resolve(fixturesPath), 'utf8')).replace(/^\uFEFF/, ''));
if (!Array.isArray(seed.Reports) || !Array.isArray(fixtureData.Fixtures)) {
  throw new Error('Team-news seed or fixture snapshot has an unexpected format.');
}

const now = Date.now();
const skyReports = [];
const failedSources = [];
for (const sourceUrl of sources) {
  try {
    skyReports.push(...parseFeed(await fetchFeed(sourceUrl), fixtureData.Fixtures, now));
  } catch (error) {
    failedSources.push(sourceUrl);
    console.warn(`::warning::Could not refresh Sky Sports feed ${sourceUrl}: ${error.message}`);
  }
}
if (failedSources.length === sources.length) {
  throw new Error('All configured Sky Sports RSS feeds failed to refresh.');
}

const uniqueReports = new Map();
for (const report of [...seed.Reports, ...skyReports]) {
  const numericPathParts = new URL(report.SourceUrl).pathname.split('/').filter(part => /^\d{6,}$/.test(part));
  const storyKey = numericPathParts.length > 0 ? numericPathParts[numericPathParts.length - 1] : report.SourceUrl;
  const key = `${normalize(report.Team)}|${storyKey}`;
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
  SupplementalStatus: failedSources.length > 0 ? 'partial' : 'configured',
  FetchedAtUtc: new Date(now).toISOString(),
  Reports: reports
};
const destination = resolve(outputPath);
await mkdir(dirname(destination), { recursive: true });
await writeFile(destination, `${JSON.stringify(feed, null, 2)}\n`, 'utf8');
console.log(`Collected ${skyReports.length} Sky Sports team-news item(s); wrote ${reports.length} report(s) to ${destination}.`);
