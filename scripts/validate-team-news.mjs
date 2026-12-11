import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';

const filePath = resolve(process.argv[2] || 'data/team-news.json');
const content = (await readFile(filePath, 'utf8')).replace(/^\uFEFF/, '');
const feed = JSON.parse(content);
const validFeedStatuses = new Set(['configured', 'not_configured']);
const validSupplementalStatuses = new Set(['configured', 'not_configured', 'partial']);
const validReportStatuses = new Set(['confirmed out', 'doubtful', 'available', 'team news']);
const validSourceTypes = new Set(['official club', 'Sky Sports', 'BBC Sport', 'OneFootball', 'ESPN']);
const validNewsSourceStatuses = new Set(['configured', 'partial', 'unavailable', 'not_configured']);
const validNewsSources = new Set(['Sky Sports', 'BBC Sport', 'OneFootball', 'ESPN']);

if (!feed || typeof feed !== 'object' || Array.isArray(feed)) {
  throw new Error('Team-news feed must be a JSON object.');
}
if (!validFeedStatuses.has(feed.Status)) {
  throw new Error('Team-news feed Status must be configured or not_configured.');
}
if ((feed.OfficialStatus && !validFeedStatuses.has(feed.OfficialStatus)) ||
    (feed.SupplementalStatus && !validSupplementalStatuses.has(feed.SupplementalStatus))) {
  throw new Error('Team-news source status is invalid.');
}
if (!Array.isArray(feed.Reports)) {
  throw new Error('Team-news feed Reports must be an array.');
}
if (feed.NewsSources !== undefined) {
  if (!feed.NewsSources || typeof feed.NewsSources !== 'object' || Array.isArray(feed.NewsSources)) {
    throw new Error('Team-news NewsSources must be an object.');
  }
  for (const [source, status] of Object.entries(feed.NewsSources)) {
    if (!validNewsSources.has(source) || !validNewsSourceStatuses.has(status)) {
      throw new Error(`Team-news source status is invalid for ${source}.`);
    }
  }
}
if (feed.Status === 'not_configured' && feed.Reports.length > 0) {
  throw new Error('A not_configured feed cannot contain reports.');
}

for (const [index, report] of feed.Reports.entries()) {
  if (!report || typeof report.Team !== 'string' || !report.Team.trim() ||
      typeof report.Title !== 'string' || !report.Title.trim() ||
      typeof report.PublishedAtUtc !== 'string' || typeof report.SourceUrl !== 'string') {
    throw new Error(`Report ${index + 1} is missing a required field.`);
  }
  const publishedAt = Date.parse(report.PublishedAtUtc);
  let sourceUrl;
  try {
    sourceUrl = new URL(report.SourceUrl);
  } catch {
    throw new Error(`Report ${index + 1} has an invalid source URL.`);
  }
  if (!Number.isFinite(publishedAt) || publishedAt > Date.now() ||
      sourceUrl.protocol !== 'https:' ||
      (report.Status && !validReportStatuses.has(String(report.Status).toLowerCase())) ||
      (report.SourceType && !validSourceTypes.has(report.SourceType)) ||
      (report.Player && typeof report.Player !== 'string') ||
      (report.Summary && typeof report.Summary !== 'string')) {
    throw new Error(`Report ${index + 1} has invalid date, status, or source details.`);
  }
}

console.log(`Validated ${feed.Reports.length} team-news report(s) in ${filePath}.`);
