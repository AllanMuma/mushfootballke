[CmdletBinding()]
param(
    [ValidateSet('Predict', 'Backtest')]
    [string]$Action = 'Predict',
    [string]$HistoryPath,
    [string]$FixturesPath,
    [string]$HomeTeam,
    [string]$AwayTeam,
    [string]$OutputPath,
    [ValidateRange(0.05, 0.5)]
    [double]$TestFraction = 0.2,
    [ValidateRange(0.5, 10.0)]
    [double]$OverUnderLine = 2.5,
    [ValidateRange(1, 100)]
    [int]$PriorMatches = 5
)

$ErrorActionPreference = 'Stop'

function Read-MatchHistory {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "History CSV not found: $Path"
    }

    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) {
        throw 'History CSV has no match rows.'
    }

    $headers = @($rows[0].PSObject.Properties.Name)
    $aliases = @{
        Date = @('Date', 'date')
        HomeTeam = @('HomeTeam', 'home_team')
        AwayTeam = @('AwayTeam', 'away_team')
        FTHG = @('FTHG', 'fthg')
        FTAG = @('FTAG', 'ftag')
    }
    $columns = @{}
    foreach ($column in $aliases.Keys) {
        foreach ($alias in $aliases[$column]) {
            if ($headers -contains $alias) {
                $columns[$column] = $alias
                break
            }
        }
        if (-not $columns.ContainsKey($column)) {
            throw "History CSV is missing required column '$($aliases[$column][0])' (or its supported alias)."
        }
    }

    $formats = @('d/M/yy', 'dd/MM/yy', 'd/M/yyyy', 'dd/MM/yyyy', 'yyyy-MM-dd', 'M/d/yyyy', 'MM/dd/yyyy')
    $parsed = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $rows) {
        $dateText = ([string]$row.PSObject.Properties[$columns.Date].Value).Trim()
        $homeName = ([string]$row.PSObject.Properties[$columns.HomeTeam].Value).Trim()
        $awayName = ([string]$row.PSObject.Properties[$columns.AwayTeam].Value).Trim()
        if ([string]::IsNullOrWhiteSpace($homeName) -or [string]::IsNullOrWhiteSpace($awayName)) {
            throw 'History CSV contains a blank team name.'
        }
        if ($homeName -eq $awayName) {
            throw "History CSV contains a fixture with the same home and away team: '$homeName'."
        }

        $matchDate = [datetime]::MinValue
        $dateOk = $false
        foreach ($format in $formats) {
            if ([datetime]::TryParseExact(
                $dateText,
                $format,
                [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None,
                [ref]$matchDate
            )) {
                $dateOk = $true
                break
            }
        }
        if (-not $dateOk) {
            throw "Could not parse match date '$dateText'. Use day/month/year or ISO date format."
        }

        $homeGoals = 0
        $awayGoals = 0
        $homeGoalsText = ([string]$row.PSObject.Properties[$columns.FTHG].Value).Trim()
        $awayGoalsText = ([string]$row.PSObject.Properties[$columns.FTAG].Value).Trim()
        if (-not [int]::TryParse($homeGoalsText, [ref]$homeGoals) -or $homeGoals -lt 0) {
            throw "Invalid home-goal value '$homeGoalsText' on $dateText."
        }
        if (-not [int]::TryParse($awayGoalsText, [ref]$awayGoals) -or $awayGoals -lt 0) {
            throw "Invalid away-goal value '$awayGoalsText' on $dateText."
        }

        $parsed.Add([pscustomobject]@{
            Date = $matchDate
            HomeTeam = $homeName
            AwayTeam = $awayName
            HomeGoals = $homeGoals
            AwayGoals = $awayGoals
        })
    }
    return $parsed.ToArray()
}

function New-GoalModel {
    param(
        [Parameter(Mandatory = $true)][object[]]$TrainingMatches,
        [Parameter(Mandatory = $true)][int]$Prior
    )

    if ($TrainingMatches.Count -eq 0) {
        throw 'At least one historical match is required to fit the model.'
    }

    $totalHomeGoals = 0.0
    $totalAwayGoals = 0.0
    $teamStats = @{}
    foreach ($match in $TrainingMatches) {
        $totalHomeGoals += $match.HomeGoals
        $totalAwayGoals += $match.AwayGoals

        if (-not $teamStats.ContainsKey($match.HomeTeam)) {
            $teamStats[$match.HomeTeam] = @{
                HomeGames = 0; HomeScored = 0; HomeConceded = 0
                AwayGames = 0; AwayScored = 0; AwayConceded = 0
            }
        }
        if (-not $teamStats.ContainsKey($match.AwayTeam)) {
            $teamStats[$match.AwayTeam] = @{
                HomeGames = 0; HomeScored = 0; HomeConceded = 0
                AwayGames = 0; AwayScored = 0; AwayConceded = 0
            }
        }

        $homeStats = $teamStats[$match.HomeTeam]
        $homeStats.HomeGames++
        $homeStats.HomeScored += $match.HomeGoals
        $homeStats.HomeConceded += $match.AwayGoals

        $awayStats = $teamStats[$match.AwayTeam]
        $awayStats.AwayGames++
        $awayStats.AwayScored += $match.AwayGoals
        $awayStats.AwayConceded += $match.HomeGoals
    }

    $leagueHomeMean = $totalHomeGoals / $TrainingMatches.Count
    $leagueAwayMean = $totalAwayGoals / $TrainingMatches.Count
    if ($leagueHomeMean -le 0 -or $leagueAwayMean -le 0) {
        throw 'Training matches must have positive average goals for both home and away teams.'
    }

    return @{
        Teams = $teamStats
        HomeMean = $leagueHomeMean
        AwayMean = $leagueAwayMean
        Prior = $Prior
        UnknownTeamWarnings = @{}
    }
}

function Get-TeamRate {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Stats,
        [Parameter(Mandatory = $true)][string]$GamesKey,
        [Parameter(Mandatory = $true)][string]$GoalsKey,
        [Parameter(Mandatory = $true)][double]$LeagueMean,
        [Parameter(Mandatory = $true)][int]$Prior
    )

    $games = [double]$Stats[$GamesKey]
    $goals = [double]$Stats[$GoalsKey]
    $smoothedRate = ($goals + $Prior * $LeagueMean) / ($games + $Prior)
    return $smoothedRate / $LeagueMean
}

function Get-PoissonMasses {
    param([Parameter(Mandatory = $true)][double]$Lambda)

    if ([double]::IsNaN($Lambda) -or [double]::IsInfinity($Lambda) -or $Lambda -le 0) {
        throw "Invalid expected-goals rate: $Lambda"
    }

    $maxGoals = [Math]::Max(15, [Math]::Ceiling($Lambda + 10 * [Math]::Sqrt($Lambda + 1)))
    $masses = [double[]]::new($maxGoals + 1)
    $masses[0] = [Math]::Exp(-$Lambda)
    for ($goals = 1; $goals -le $maxGoals; $goals++) {
        $masses[$goals] = $masses[$goals - 1] * $Lambda / $goals
    }

    $total = 0.0
    foreach ($mass in $masses) { $total += $mass }
    if ($total -le 0 -or [double]::IsNaN($total)) {
        throw "Could not normalize Poisson distribution for expected-goals rate $Lambda."
    }
    for ($goals = 0; $goals -le $maxGoals; $goals++) {
        $masses[$goals] /= $total
    }
    return @{ Masses = $masses; MaxGoals = $maxGoals }
}

function Get-FixturePrediction {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Model,
        [Parameter(Mandatory = $true)][string]$HomeName,
        [Parameter(Mandatory = $true)][string]$AwayName,
        [Parameter(Mandatory = $true)][double]$GoalLine
    )

    if ($HomeName -eq $AwayName) {
        throw "Home and away teams must differ: '$HomeName'."
    }

    $homeStats = $Model.Teams[$HomeName]
    $awayStats = $Model.Teams[$AwayName]
    if (-not $homeStats -and -not $Model.UnknownTeamWarnings.ContainsKey($HomeName)) {
        Write-Warning "No historical ratings for '$HomeName'; using competition-average strength."
        $Model.UnknownTeamWarnings[$HomeName] = $true
    }
    if (-not $awayStats -and -not $Model.UnknownTeamWarnings.ContainsKey($AwayName)) {
        Write-Warning "No historical ratings for '$AwayName'; using competition-average strength."
        $Model.UnknownTeamWarnings[$AwayName] = $true
    }
    $homeAttack = if ($homeStats) { Get-TeamRate $homeStats 'HomeGames' 'HomeScored' $Model.HomeMean $Model.Prior } else { 1.0 }
    $awayDefense = if ($awayStats) { Get-TeamRate $awayStats 'AwayGames' 'AwayConceded' $Model.HomeMean $Model.Prior } else { 1.0 }
    $awayAttack = if ($awayStats) { Get-TeamRate $awayStats 'AwayGames' 'AwayScored' $Model.AwayMean $Model.Prior } else { 1.0 }
    $homeDefense = if ($homeStats) { Get-TeamRate $homeStats 'HomeGames' 'HomeConceded' $Model.AwayMean $Model.Prior } else { 1.0 }
    $homeLambda = $Model.HomeMean * $homeAttack * $awayDefense
    $awayLambda = $Model.AwayMean * $awayAttack * $homeDefense

    $homeDistribution = Get-PoissonMasses $homeLambda
    $awayDistribution = Get-PoissonMasses $awayLambda
    $homeWin = 0.0
    $draw = 0.0
    $awayWin = 0.0
    $bothScore = 0.0
    $over = 0.0
    for ($homeGoals = 0; $homeGoals -le $homeDistribution.MaxGoals; $homeGoals++) {
        for ($awayGoals = 0; $awayGoals -le $awayDistribution.MaxGoals; $awayGoals++) {
            $probability = $homeDistribution.Masses[$homeGoals] * $awayDistribution.Masses[$awayGoals]
            if ($homeGoals -gt $awayGoals) { $homeWin += $probability }
            elseif ($homeGoals -eq $awayGoals) { $draw += $probability }
            else { $awayWin += $probability }
            if ($homeGoals -gt 0 -and $awayGoals -gt 0) { $bothScore += $probability }
            if (($homeGoals + $awayGoals) -gt $GoalLine) { $over += $probability }
        }
    }

    $resultProbabilities = @($homeWin, $draw, $awayWin)
    $resultNames = @('Home', 'Draw', 'Away')
    $resultIndex = 0
    for ($i = 1; $i -lt $resultProbabilities.Count; $i++) {
        if ($resultProbabilities[$i] -gt $resultProbabilities[$resultIndex]) { $resultIndex = $i }
    }
    $bttsPick = if ($bothScore -ge 0.5) { 'Yes' } else { 'No' }
    $overUnderPick = if ($over -ge 0.5) { 'Over' } else { 'Under' }

    return [pscustomobject]@{
        HomeTeam = $HomeName
        AwayTeam = $AwayName
        ExpectedHomeGoals = [Math]::Round($homeLambda, 3)
        ExpectedAwayGoals = [Math]::Round($awayLambda, 3)
        HomeWinProbability = $homeWin
        DrawProbability = $draw
        AwayWinProbability = $awayWin
        ResultPick = $resultNames[$resultIndex]
        BothTeamsToScoreYesProbability = $bothScore
        BothTeamsToScorePick = $bttsPick
        OverProbability = $over
        UnderProbability = 1.0 - $over
        OverUnderPick = $overUnderPick
    }
}

function Export-Predictions {
    param(
        [Parameter(Mandatory = $true)][object[]]$Predictions,
        [Parameter(Mandatory = $true)][string]$Path
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        throw "Output directory does not exist: $parent"
    }
    $Predictions | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
}

function Invoke-Backtest {
    param(
        [Parameter(Mandatory = $true)][object[]]$Matches,
        [Parameter(Mandatory = $true)][double]$Fraction,
        [Parameter(Mandatory = $true)][int]$Prior,
        [Parameter(Mandatory = $true)][double]$GoalLine
    )

    $ordered = @($Matches | Sort-Object Date)
    $splitIndex = [int][Math]::Floor($ordered.Count * (1.0 - $Fraction))
    if ($splitIndex -lt 5 -or $splitIndex -ge $ordered.Count) {
        throw "Not enough data for backtesting: need at least 5 training matches and 1 held-out match; found $($ordered.Count)."
    }

    $training = @($ordered[0..($splitIndex - 1)])
    $testing = @($ordered[$splitIndex..($ordered.Count - 1)])
    $model = New-GoalModel $training $Prior
    $predictions = [System.Collections.Generic.List[object]]::new()
    $resultCorrect = 0
    $bttsCorrect = 0
    $overUnderCorrect = 0
    $resultLogLoss = 0.0
    $resultBrier = 0.0
    $bttsBrier = 0.0
    $overUnderBrier = 0.0

    foreach ($match in $testing) {
        $prediction = Get-FixturePrediction $model $match.HomeTeam $match.AwayTeam $GoalLine
        $actualResult = if ($match.HomeGoals -gt $match.AwayGoals) { 'Home' } elseif ($match.HomeGoals -eq $match.AwayGoals) { 'Draw' } else { 'Away' }
        $actualBtts = ($match.HomeGoals -gt 0 -and $match.AwayGoals -gt 0)
        $actualOver = (($match.HomeGoals + $match.AwayGoals) -gt $GoalLine)
        if ($prediction.ResultPick -eq $actualResult) { $resultCorrect++ }
        if (($prediction.BothTeamsToScorePick -eq 'Yes') -eq $actualBtts) { $bttsCorrect++ }
        if (($prediction.OverUnderPick -eq 'Over') -eq $actualOver) { $overUnderCorrect++ }

        $actualIndex = switch ($actualResult) { 'Home' { 0 } 'Draw' { 1 } 'Away' { 2 } }
        $probabilities = @($prediction.HomeWinProbability, $prediction.DrawProbability, $prediction.AwayWinProbability)
        $resultLogLoss -= [Math]::Log([Math]::Max($probabilities[$actualIndex], 1e-15))
        for ($i = 0; $i -lt 3; $i++) {
            $target = if ($i -eq $actualIndex) { 1.0 } else { 0.0 }
            $resultBrier += [Math]::Pow($probabilities[$i] - $target, 2)
        }
        $bttsTarget = if ($actualBtts) { 1.0 } else { 0.0 }
        $overTarget = if ($actualOver) { 1.0 } else { 0.0 }
        $bttsBrier += [Math]::Pow($prediction.BothTeamsToScoreYesProbability - $bttsTarget, 2)
        $overUnderBrier += [Math]::Pow($prediction.OverProbability - $overTarget, 2)

        $backtestRow = [ordered]@{
            Date = $match.Date.ToString('yyyy-MM-dd')
            HomeTeam = $match.HomeTeam
            AwayTeam = $match.AwayTeam
            ActualHomeGoals = $match.HomeGoals
            ActualAwayGoals = $match.AwayGoals
            ActualResult = $actualResult
        }
        foreach ($property in $prediction.PSObject.Properties) {
            if ($property.Name -notin @('HomeTeam', 'AwayTeam')) {
                $backtestRow[$property.Name] = $property.Value
            }
        }
        $predictions.Add([pscustomobject]$backtestRow)
    }

    $count = [double]$testing.Count
    return @{
        Predictions = $predictions.ToArray()
        TrainingCount = $training.Count
        TestingCount = $testing.Count
        ResultAccuracy = $resultCorrect / $count
        ResultLogLoss = $resultLogLoss / $count
        ResultBrier = $resultBrier / $count
        BttsAccuracy = $bttsCorrect / $count
        BttsBrier = $bttsBrier / $count
        OverUnderAccuracy = $overUnderCorrect / $count
        OverUnderBrier = $overUnderBrier / $count
    }
}

if ([string]::IsNullOrWhiteSpace($HistoryPath)) {
    throw '-HistoryPath is required.'
}
$history = @(Read-MatchHistory $HistoryPath)

if ($Action -eq 'Backtest') {
    $report = Invoke-Backtest $history $TestFraction $PriorMatches $OverUnderLine
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        Export-Predictions $report.Predictions $OutputPath
        Write-Output "Predictions saved to $OutputPath"
    }
    Write-Output "Training matches: $($report.TrainingCount)"
    Write-Output "Held-out matches: $($report.TestingCount)"
    Write-Output ('1X2 accuracy: {0:P1} | log loss: {1:F4} | Brier: {2:F4}' -f $report.ResultAccuracy, $report.ResultLogLoss, $report.ResultBrier)
    Write-Output ('BTTS accuracy: {0:P1} | Brier: {1:F4}' -f $report.BttsAccuracy, $report.BttsBrier)
    Write-Output ('Over/under accuracy: {0:P1} | Brier: {1:F4}' -f $report.OverUnderAccuracy, $report.OverUnderBrier)
    return
}

$model = New-GoalModel $history $PriorMatches
$fixtures = [System.Collections.Generic.List[object]]::new()
if (-not [string]::IsNullOrWhiteSpace($FixturesPath)) {
    if (-not (Test-Path -LiteralPath $FixturesPath -PathType Leaf)) {
        throw "Fixtures CSV not found: $FixturesPath"
    }
    $fixtureRows = @(Import-Csv -LiteralPath $FixturesPath)
    if ($fixtureRows.Count -eq 0) {
        throw 'Fixtures CSV has no rows.'
    }
    $fixtureHeaders = @($fixtureRows[0].PSObject.Properties.Name)
    foreach ($column in @('HomeTeam', 'AwayTeam')) {
        if ($fixtureHeaders -notcontains $column) {
            throw "Fixtures CSV is missing required column '$column'."
        }
    }
    foreach ($row in $fixtureRows) {
        $fixtures.Add(@{
            Home = ([string]$row.HomeTeam).Trim()
            Away = ([string]$row.AwayTeam).Trim()
        })
    }
} else {
    if ([string]::IsNullOrWhiteSpace($HomeTeam) -or [string]::IsNullOrWhiteSpace($AwayTeam)) {
        throw 'For a single prediction, provide both -HomeTeam and -AwayTeam, or use -FixturesPath.'
    }
    $fixtures.Add(@{ Home = $HomeTeam.Trim(); Away = $AwayTeam.Trim() })
}

$predictionRows = [System.Collections.Generic.List[object]]::new()
foreach ($fixture in $fixtures) {
    $predictionRows.Add((Get-FixturePrediction $model $fixture.Home $fixture.Away $OverUnderLine))
}
if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    Export-Predictions $predictionRows.ToArray() $OutputPath
    Write-Output "Predictions saved to $OutputPath"
} else {
    foreach ($prediction in $predictionRows) {
        Write-Output ''
        Write-Output "$($prediction.HomeTeam) vs $($prediction.AwayTeam)"
        Write-Output ('Expected goals: {0} - {1}' -f $prediction.ExpectedHomeGoals, $prediction.ExpectedAwayGoals)
        Write-Output ('1X2: Home {0:P1} | Draw {1:P1} | Away {2:P1} (pick: {3})' -f $prediction.HomeWinProbability, $prediction.DrawProbability, $prediction.AwayWinProbability, $prediction.ResultPick)
        Write-Output ('BTTS yes: {0:P1} (pick: {1})' -f $prediction.BothTeamsToScoreYesProbability, $prediction.BothTeamsToScorePick)
        Write-Output ('Over {0}: {1:P1} | Under {0}: {2:P1} (pick: {3})' -f $OverUnderLine, $prediction.OverProbability, $prediction.UnderProbability, $prediction.OverUnderPick)
    }
}
