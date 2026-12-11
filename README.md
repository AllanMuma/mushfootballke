# Matchday football predictor

A browser-based football outcome predictor for the Premier League, La Liga, and Serie A. It estimates:

- Home win, draw, and away win (1X2)
- Both teams to score
- Over/under a configurable goal line

It uses smoothed home/away scoring and conceding rates with independent Poisson goal distributions. Estimates are probabilities, not guarantees; the model does not account for lineups, injuries, or live odds.

## Run locally

Requirements: Windows PowerShell 5.1 or PowerShell 7.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\serve-local.ps1
```

Open [http://localhost:8765](http://localhost:8765), load upcoming fixtures, then choose a fixture. The browser loads six seasons of results from [OpenFootball](https://github.com/openfootball/football.json) and calculates the prediction locally. You can optionally upload your own results CSV with `Date`, `HomeTeam`, `AwayTeam`, `FTHG`, and `FTAG` columns, or the supported lowercase aliases.

The local server reads public 1xBet league pages for fixture metadata only. It does not sign in, use internal endpoints, or retrieve odds. The server is localhost-only and is not a public deployment.

## Multi-bet suggestions

After loading fixtures, choose **Generate two multis** to rank future fixtures by each match's most probable 1X2 result. The page shows two non-overlapping slips with up to three picks each; the active league filter limits which fixtures are considered. Historical match results are loaded for each included league. The displayed combined probability is the product of the selected model probabilities and assumes the fixtures are independent. It is not a bookmaker price, value assessment, or guarantee, and the predictor does not place bets.

## Publish with GitHub Pages

The Pages build runs from GitHub Actions and publishes the static `index.html`. Predictions run in the visitor's browser; no PowerShell API server is required. The workflow refreshes a static fixture snapshot from public 1xBet league pages on every deploy and hourly thereafter. If the scheduled workflow cannot reach those pages, the last published site remains available until a successful build.

1. Create a GitHub repository and push this project to its `main` branch.
2. In the repository, open **Settings → Pages** and choose **GitHub Actions** as the build and deployment source.
3. Run the **Publish Matchday to GitHub Pages** workflow, or wait for the next hourly run.
4. Open the Pages URL shown in the workflow's deployment summary.

The static site loads six seasons of results per competition directly from [OpenFootball's CC0 public-domain data](https://github.com/openfootball/football.json). It does not copy those results into this repository. GitHub Actions attempts to refresh fixture metadata on deploy and hourly. If 1xBet blocks the runner or omits its public event metadata, the workflow reports a warning and publishes the last checked-in snapshot instead. The public site shows that snapshot's fetch time. To refresh it locally, run `node .\scripts\fetch-fixtures.mjs .\data\fixtures.json` and commit the updated snapshot.

The prediction result also shows team-news reports from `data/team-news.json`. Official club publications remain the preferred source, but the checked-in official-report seed is manually curated and partial. The GitHub Pages workflow refreshes injury and availability headlines from Sky Sports, BBC Sport, and ESPN RSS feeds as clearly labeled media reports; it only associates stories whose headlines name a team in the fixture snapshot, and links to the original article. OneFootball is listed as a requested source but is not connected because its public site could not be resolved from the collector environment and no accessible RSS feed was identified. The collector does not copy or infer article summaries. These feeds are not comprehensive: a missing headline is not evidence that a player is available, and media reports are not official club confirmation. For local output testing, run `node .\scripts\fetch-team-news.mjs .\data\team-news.json .\data\fixtures.json .\site\data\team-news.json`. Official reports must be reviewed against an official club publication and include the team, title, UTC publication timestamp (or publication date when the club page does not provide a time), and HTTPS source URL. Optional fields are `Player`, `Status` (`confirmed out`, `doubtful`, `available`, or `team news`), and `Summary`. The checked-in feed is an official-report seed; GitHub Actions builds the published feed and validates it. Team news is informational only: probabilities are not adjusted because the free historical dataset does not include player-level impact data, and no validated free impact feed is configured.

## CLI backtests

The PowerShell CLI can backtest or predict from a local match-results CSV. Supported schemas are `Date,HomeTeam,AwayTeam,FTHG,FTAG` and `date,home_team,away_team,fthg,ftag`.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\football-predictor.ps1 -Action Backtest -HistoryPath .\matches.csv
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\football-predictor.ps1 -Action Predict -HistoryPath .\matches.csv -HomeTeam "Arsenal" -AwayTeam "Chelsea"
```

The original English Premier League baseline on the pinned dataset scored 49.5% 1X2, 51.9% BTTS, and 54.2% over/under accuracy on a chronological 80/20 holdout. Those historical metrics do not guarantee future results and are not a performance claim for every league.

## Tests

Run the dependency-free CLI smoke tests:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smoke-test.ps1
```
