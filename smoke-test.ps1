$ErrorActionPreference = 'Stop'
$predictor = Join-Path $PSScriptRoot 'football-predictor.ps1'
$tempCsv = Join-Path ([System.IO.Path]::GetTempPath()) ('football-predictor-{0}.csv' -f [guid]::NewGuid().ToString('N'))
$tempOutput = Join-Path ([System.IO.Path]::GetTempPath()) ('football-predictor-output-{0}.csv' -f [guid]::NewGuid().ToString('N'))

$rows = @(
    'Date,HomeTeam,AwayTeam,FTHG,FTAG'
    '01/01/2024,Alpha,Beta,2,0'
    '02/01/2024,Beta,Gamma,1,1'
    '03/01/2024,Gamma,Alpha,0,2'
    '04/01/2024,Alpha,Gamma,3,1'
    '05/01/2024,Beta,Alpha,0,1'
    '06/01/2024,Gamma,Beta,2,1'
    '07/01/2024,Alpha,Beta,1,0'
    '08/01/2024,Beta,Gamma,2,2'
    '09/01/2024,Gamma,Alpha,1,1'
    '10/01/2024,Alpha,Gamma,2,0'
    '11/01/2024,Beta,Alpha,1,3'
    '12/01/2024,Gamma,Beta,0,0'
)

try {
    Set-Content -LiteralPath $tempCsv -Value $rows -Encoding UTF8
    $backtest = (& $predictor -Action Backtest -HistoryPath $tempCsv -TestFraction 0.25 -OutputPath $tempOutput) -join "`n"
    if ($backtest -notmatch '1X2 accuracy:' -or $backtest -notmatch 'BTTS accuracy:' -or $backtest -notmatch 'Over/under accuracy:') {
        throw "Backtest did not report all target metrics.`n$backtest"
    }
    $predictionRow = Import-Csv -LiteralPath $tempOutput | Select-Object -First 1
    $resultTotal = [double]$predictionRow.HomeWinProbability + [double]$predictionRow.DrawProbability + [double]$predictionRow.AwayWinProbability
    $goalTotal = [double]$predictionRow.OverProbability + [double]$predictionRow.UnderProbability
    if ([Math]::Abs($resultTotal - 1.0) -gt 1e-8 -or [Math]::Abs($goalTotal - 1.0) -gt 1e-8) {
        throw 'Exported outcome probabilities do not sum to 1.'
    }

    $single = (& $predictor -Action Predict -HistoryPath $tempCsv -HomeTeam Alpha -AwayTeam Beta) -join "`n"
    if ($single -notmatch 'Home \d+[.,]\d+% \| Draw \d+[.,]\d+% \| Away \d+[.,]\d+%') {
        throw "Prediction output did not include all three 1X2 probabilities.`n$single"
    }
    if ($single -notmatch 'BTTS yes:' -or $single -notmatch 'Over 2\.5:') {
        throw "Prediction output is missing BTTS or over/under probabilities.`n$single"
    }

    Write-Output 'Smoke tests passed.'
} finally {
    if (Test-Path -LiteralPath $tempCsv) {
        Remove-Item -LiteralPath $tempCsv
    }
    if (Test-Path -LiteralPath $tempOutput) {
        Remove-Item -LiteralPath $tempOutput
    }
}
