[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]$Port = 8765
)

$ErrorActionPreference = 'Stop'
$pagePath = Join-Path $PSScriptRoot 'index.html'
$predictorPath = Join-Path $PSScriptRoot 'football-predictor.ps1'
$teamNewsPath = Join-Path $PSScriptRoot 'data\team-news.json'
$maxRequestBytes = 10 * 1024 * 1024
$script:FixtureCache = @()
$script:FixtureCacheFetchedAt = [datetimeoffset]::MinValue
$script:FixtureCacheInitialized = $false
$script:PremierLeagueHistoryCache = $null
$script:EuropeanHistoryCache = @{}
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$Port/")

function Send-Response {
    param(
        [Parameter(Mandatory = $true)][System.Net.HttpListenerResponse]$Response,
        [Parameter(Mandatory = $true)][int]$StatusCode,
        [Parameter(Mandatory = $true)][string]$ContentType,
        [Parameter(Mandatory = $true)][string]$Body
    )

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.ContentEncoding = [System.Text.Encoding]::UTF8
    $Response.ContentLength64 = $bytes.Length
    $Response.Headers['Cache-Control'] = 'no-store'
    $Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $Response.Headers['Content-Security-Policy'] = "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; connect-src 'self' https://raw.githubusercontent.com; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.Close()
}

function Send-JsonError {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        [string]$Message
    )
    $json = ConvertTo-Json -InputObject @{ error = $Message } -Compress
    Send-Response $Response $StatusCode 'application/json; charset=utf-8' $json
}

function Get-1xBetFixtures {
    if ($script:FixtureCacheInitialized -and ([datetimeoffset]::UtcNow - $script:FixtureCacheFetchedAt).TotalMinutes -lt 5) {
        return @{
            Source = '1xBet public league pages'
            FetchedAtUtc = $script:FixtureCacheFetchedAt.ToString('o')
            Fixtures = @($script:FixtureCache)
        }
    }

    $leagues = @(
        [pscustomobject]@{
            Name = 'Premier League'
            Url = 'https://1xbet.com/en/line/football/88637-england-premier-league'
        },
        [pscustomobject]@{
            Name = 'La Liga'
            Url = 'https://1xbet.com/en/line/football/127733-spain-la-liga'
        },
        [pscustomobject]@{
            Name = 'Serie A'
            Url = 'https://1xbet.com/en/line/football/110163-italy-serie-a'
        }
    )
    $fixturesByUrl = @{}
    foreach ($league in $leagues) {
        try {
            $response = Invoke-WebRequest -Uri $league.Url -UseBasicParsing -TimeoutSec 15
        } catch {
            throw "Could not fetch $($league.Name) fixtures from 1xBet: $($_.Exception.Message)"
        }

        $blocks = [regex]::Matches(
            $response.Content,
            '(?is)<script\b[^>]*type=["'']application/ld\+json["''][^>]*>(.*?)</script>'
        )
        if ($blocks.Count -eq 0) {
            throw "No public structured fixture data was found for $($league.Name) on 1xBet."
        }

        foreach ($block in $blocks) {
            try {
                $document = ConvertFrom-Json -InputObject $block.Groups[1].Value -ErrorAction Stop
            } catch {
                throw "Could not parse $($league.Name) fixture metadata from 1xBet: $($_.Exception.Message)"
            }
            foreach ($event in @($document)) {
                if (@($event.'@type') -notcontains 'SportsEvent') {
                    continue
                }

                $homeName = [string]$event.homeTeam.name
                $awayName = [string]$event.awayTeam.name
                $startText = [string]$event.startDate
                $kickoff = [datetimeoffset]::MinValue
                if ([string]::IsNullOrWhiteSpace($homeName) -or [string]::IsNullOrWhiteSpace($awayName)) {
                    throw "1xBet returned a $($league.Name) event without both team names."
                }
                if (-not [datetimeoffset]::TryParse(
                    $startText,
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AssumeUniversal,
                    [ref]$kickoff
                )) {
                    throw "1xBet returned an invalid kickoff time '$startText' for $homeName vs $awayName."
                }
                if ($kickoff -le [datetimeoffset]::UtcNow) {
                    continue
                }

                $sourceUrl = [string]$event.url
                if ([string]::IsNullOrWhiteSpace($sourceUrl)) {
                    $sourceUrl = $league.Url
                } elseif ($sourceUrl -notmatch '^https://1xbet\.com/') {
                    throw "1xBet returned an unexpected event link for $homeName vs $awayName."
                }
                $fixturesByUrl[$sourceUrl] = [pscustomobject]@{
                    League = $league.Name
                    HomeTeam = $homeName
                    AwayTeam = $awayName
                    KickoffUtc = $kickoff.ToUniversalTime().ToString('o')
                    SourceUrl = $sourceUrl
                }
            }
        }
    }

    $script:FixtureCache = @($fixturesByUrl.Values | Sort-Object KickoffUtc, League, HomeTeam)
    $script:FixtureCacheFetchedAt = [datetimeoffset]::UtcNow
    $script:FixtureCacheInitialized = $true
    return @{
        Source = '1xBet public league pages'
        FetchedAtUtc = $script:FixtureCacheFetchedAt.ToString('o')
        Fixtures = @($script:FixtureCache)
    }
}

function Get-PremierLeagueHistory {
    if ($null -ne $script:PremierLeagueHistoryCache) {
        return $script:PremierLeagueHistoryCache
    }

    $uri = 'https://raw.githubusercontent.com/AnishKhetani/premier-league-data/d69530c645c10c7844ee416a6af56a4b392e37be/data/processed/results.csv'
    try {
        $response = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 30
    } catch {
        throw "Could not fetch Premier League history: $($_.Exception.Message)"
    }
    $csv = [string]$response.Content
    if ([string]::IsNullOrWhiteSpace($csv) -or $csv -notmatch '(?m)^match_id,season,season_code,date,home_team,away_team,fthg,ftag,') {
        throw 'The Premier League history source returned an empty or unexpected CSV.'
    }

    $script:PremierLeagueHistoryCache = $csv
    return $script:PremierLeagueHistoryCache
}

function Get-EuropeanLeagueHistory {
    param([Parameter(Mandatory = $true)][ValidateSet('La Liga', 'Serie A')][string]$League)

    if ($script:EuropeanHistoryCache.ContainsKey($League)) {
        return $script:EuropeanHistoryCache[$League]
    }

    $leagueCode = if ($League -eq 'La Liga') { 'SP1' } else { 'I1' }
    $now = [datetime]::UtcNow
    $currentSeasonStart = if ($now.Month -ge 7) { $now.Year } else { $now.Year - 1 }
    $matches = [System.Collections.Generic.List[object]]::new()
    for ($offset = 5; $offset -ge 0; $offset--) {
        $startYear = $currentSeasonStart - $offset
        $seasonCode = '{0:00}{1:00}' -f ($startYear % 100), (($startYear + 1) % 100)
        $uri = "https://www.football-data.co.uk/mmz4281/$seasonCode/$leagueCode.csv"
        try {
            $response = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 30
        } catch {
            throw "Could not fetch $League results for season $seasonCode from football-data.co.uk: $($_.Exception.Message)"
        }

        $rows = @($response.Content | ConvertFrom-Csv)
        if ($rows.Count -eq 0) {
            throw "No results were returned for $League season $seasonCode."
        }
        $headers = @($rows[0].PSObject.Properties.Name)
        foreach ($requiredHeader in @('Date', 'HomeTeam', 'AwayTeam', 'FTHG', 'FTAG')) {
            if ($headers -notcontains $requiredHeader) {
                throw "$League season $seasonCode is missing the required '$requiredHeader' column."
            }
        }

        foreach ($row in $rows) {
            $homeName = ([string]$row.HomeTeam).Trim()
            $away = ([string]$row.AwayTeam).Trim()
            $date = ([string]$row.Date).Trim()
            $homeGoalsText = ([string]$row.FTHG).Trim()
            $awayGoalsText = ([string]$row.FTAG).Trim()
            $homeGoals = 0
            $awayGoals = 0
            if (
                [string]::IsNullOrWhiteSpace($date) -or
                [string]::IsNullOrWhiteSpace($homeName) -or
                [string]::IsNullOrWhiteSpace($away) -or
                -not [int]::TryParse($homeGoalsText, [ref]$homeGoals) -or
                -not [int]::TryParse($awayGoalsText, [ref]$awayGoals)
            ) {
                continue
            }

            $matches.Add([pscustomobject][ordered]@{
                Date = $date
                HomeTeam = $homeName
                AwayTeam = $away
                FTHG = $homeGoals
                FTAG = $awayGoals
            })
        }
    }

    if ($matches.Count -eq 0) {
        throw "No completed results were found for $League."
    }
    $lines = @($matches.ToArray() | ConvertTo-Csv -NoTypeInformation)
    $csv = [string]::Join("`n", $lines) + "`n"
    $script:EuropeanHistoryCache[$League] = $csv
    return $csv
}

function Invoke-LocalPrediction {
    param([Parameter(Mandatory = $true)]$Payload)

    foreach ($name in @('csvContent', 'homeTeam', 'awayTeam', 'goalLine')) {
        if ($null -eq $Payload.$name) {
            throw "Request is missing '$name'."
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$Payload.csvContent)) {
        throw 'CSV file is empty.'
    }
    if ([string]::IsNullOrWhiteSpace([string]$Payload.homeTeam) -or [string]::IsNullOrWhiteSpace([string]$Payload.awayTeam)) {
        throw 'Choose both teams.'
    }
    if ([string]$Payload.homeTeam -eq [string]$Payload.awayTeam) {
        throw 'Home and away teams must differ.'
    }
    $goalLine = 0.0
    if (-not [double]::TryParse(
        [string]$Payload.goalLine,
        [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$goalLine
    ) -or $goalLine -lt 0.5 -or $goalLine -gt 10) {
        throw 'Goals line must be from 0.5 to 10.'
    }

    $id = [guid]::NewGuid().ToString('N')
    $historyPath = Join-Path ([System.IO.Path]::GetTempPath()) "football-history-$id.csv"
    $fixturesPath = Join-Path ([System.IO.Path]::GetTempPath()) "football-fixture-$id.csv"
    $outputPath = Join-Path ([System.IO.Path]::GetTempPath()) "football-prediction-$id.csv"
    try {
        [System.IO.File]::WriteAllText(
            $historyPath,
            [string]$Payload.csvContent,
            [System.Text.UTF8Encoding]::new($false)
        )
        [pscustomobject]@{
            HomeTeam = [string]$Payload.homeTeam
            AwayTeam = [string]$Payload.awayTeam
        } | Export-Csv -LiteralPath $fixturesPath -NoTypeInformation -Encoding UTF8

        $powershellExe = (Get-Process -Id $PID).Path
        $lineText = $goalLine.ToString([Globalization.CultureInfo]::InvariantCulture)
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action Predict -HistoryPath "{1}" -FixturesPath "{2}" -OutputPath "{3}" -OverUnderLine {4}' -f $predictorPath, $historyPath, $fixturesPath, $outputPath, $lineText
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new($powershellExe, $arguments)
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = $startInfo
        if (-not $process.Start()) {
            throw 'Could not start the prediction process.'
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        if ($process.ExitCode -ne 0) {
            throw "Prediction failed. $($stderr.Trim()) $($stdout.Trim())".Trim()
        }

        $rows = @(Import-Csv -LiteralPath $outputPath)
        if ($rows.Count -ne 1) {
            throw "Expected one prediction row, got $($rows.Count)."
        }
        return $rows[0]
    } finally {
        foreach ($path in @($historyPath, $fixturesPath, $outputPath)) {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -ErrorAction Stop
            }
        }
    }
}

if (-not (Test-Path -LiteralPath $pagePath -PathType Leaf)) {
    throw "Web page not found: $pagePath"
}
if (-not (Test-Path -LiteralPath $predictorPath -PathType Leaf)) {
    throw "Predictor script not found: $predictorPath"
}

try {
    $listener.Start()
} catch {
    throw "Could not start local web server on port $Port. $($_.Exception.Message)"
}

$address = "http://localhost:$Port/"
Write-Output "Football predictor available at $address"
Write-Output 'Press Ctrl+C to stop the server. It listens only on localhost.'
try {
    while ($listener.IsListening) {
        try {
            $context = $listener.GetContext()
        } catch [System.Net.HttpListenerException] {
            break
        }

        try {
            $request = $context.Request
            $path = $request.Url.AbsolutePath
            if ($request.HttpMethod -eq 'GET' -and $path -eq '/') {
                $html = [System.IO.File]::ReadAllText($pagePath, [System.Text.Encoding]::UTF8)
                Send-Response $context.Response 200 'text/html; charset=utf-8' $html
            } elseif ($request.HttpMethod -eq 'GET' -and $path -eq '/health') {
                Send-Response $context.Response 200 'application/json; charset=utf-8' '{"status":"ok"}'
            } elseif ($request.HttpMethod -eq 'GET' -and $path -eq '/api/history/premier-league') {
                try {
                    $history = Get-PremierLeagueHistory
                    Send-Response $context.Response 200 'text/csv; charset=utf-8' $history
                } catch {
                    Write-Warning "Premier League history request failed: $($_.Exception.Message)"
                    Send-JsonError $context.Response 502 $_.Exception.Message
                }
            } elseif ($request.HttpMethod -eq 'GET' -and $path -eq '/api/history/la-liga') {
                try {
                    $history = Get-EuropeanLeagueHistory 'La Liga'
                    Send-Response $context.Response 200 'text/csv; charset=utf-8' $history
                } catch {
                    Write-Warning "La Liga history request failed: $($_.Exception.Message)"
                    Send-JsonError $context.Response 502 $_.Exception.Message
                }
            } elseif ($request.HttpMethod -eq 'GET' -and $path -eq '/api/history/serie-a') {
                try {
                    $history = Get-EuropeanLeagueHistory 'Serie A'
                    Send-Response $context.Response 200 'text/csv; charset=utf-8' $history
                } catch {
                    Write-Warning "Serie A history request failed: $($_.Exception.Message)"
                    Send-JsonError $context.Response 502 $_.Exception.Message
                }
            } elseif ($request.HttpMethod -eq 'GET' -and $path -eq '/api/fixtures') {
                try {
                    $fixtureFeed = Get-1xBetFixtures
                    $json = ConvertTo-Json -InputObject $fixtureFeed -Compress -Depth 6
                    Send-Response $context.Response 200 'application/json; charset=utf-8' $json
                } catch {
                    Write-Warning "Fixture request failed: $($_.Exception.Message)"
                    Send-JsonError $context.Response 502 $_.Exception.Message
                }
            } elseif ($request.HttpMethod -eq 'GET' -and $path -eq '/api/team-news') {
                if (-not (Test-Path -LiteralPath $teamNewsPath -PathType Leaf)) {
                    Send-JsonError $context.Response 500 'Team-news data file is missing.'
                } else {
                    $teamNews = [System.IO.File]::ReadAllText($teamNewsPath, [System.Text.Encoding]::UTF8)
                    Send-Response $context.Response 200 'application/json; charset=utf-8' $teamNews
                }
            } elseif ($request.HttpMethod -eq 'POST' -and $path -eq '/api/predict') {
                if ($request.ContentLength64 -gt $maxRequestBytes) {
                    Send-JsonError $context.Response 413 'CSV upload exceeds the 10 MB limit.'
                    continue
                }
                $reader = [System.IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
                $body = $reader.ReadToEnd()
                $reader.Dispose()
                if ([System.Text.Encoding]::UTF8.GetByteCount($body) -gt $maxRequestBytes) {
                    Send-JsonError $context.Response 413 'CSV upload exceeds the 10 MB limit.'
                    continue
                }
                try {
                    $payload = ConvertFrom-Json -InputObject $body -ErrorAction Stop
                    $prediction = Invoke-LocalPrediction $payload
                    $json = ConvertTo-Json -InputObject $prediction -Compress -Depth 5
                    Send-Response $context.Response 200 'application/json; charset=utf-8' $json
                } catch {
                    Write-Warning "Prediction request failed: $($_.Exception.Message)"
                    Send-JsonError $context.Response 400 $_.Exception.Message
                }
            } else {
                Send-Response $context.Response 404 'text/plain; charset=utf-8' 'Not found.'
            }
        } catch {
            Write-Error "Request handling failed: $($_.Exception.Message)"
            if ($context.Response.OutputStream.CanWrite) {
                Send-JsonError $context.Response 500 'Local server error. Check the server console.'
            }
        }
    }
} finally {
    if ($listener.IsListening) {
        $listener.Stop()
    }
    $listener.Close()
}
