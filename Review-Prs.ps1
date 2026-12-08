[CmdletBinding()]
param(
    [switch] $Watch,
    [switch] $Generate,
    [switch] $Publish,
    [switch] $Baseline,
    [ValidateRange(120, 3600)]
    [int] $IntervalSeconds = 300
)

$ErrorActionPreference = 'Stop'
$gh = (Get-Command gh -CommandType Application).Source
$settings = Join-Path $PSScriptRoot 'antigravity-settings.json'
$reports = Join-Path $PSScriptRoot 'reports'
$generateReview = $Generate -or $Publish
if ($Baseline -and ($generateReview -or $Watch)) { throw 'Run -Baseline on its own.' }
if ($generateReview) {
    $agy = (Get-Command agy -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (!$agy) {
        $agy = if ($env:OS -eq 'Windows_NT') {
            Join-Path $env:LOCALAPPDATA 'agy/bin/agy.exe'
        } else {
            Join-Path $HOME '.local/bin/agy'
        }
    }
    if (!(Test-Path -LiteralPath $agy -PathType Leaf)) {
        throw 'Install the official Antigravity CLI and sign in before generating reviews.'
    }
}

function Invoke-GitHub {
    param([string[]] $Arguments)
    $result = & $gh @Arguments
    if ($LASTEXITCODE -ne 0) { throw 'GitHub CLI request failed.' }
    $result -join "`n"
}

function Get-Pr {
    param([string] $Repository, [int] $Number)
    Invoke-GitHub @('api', "repos/$Repository/pulls/$Number") | ConvertFrom-Json
}

function Test-Eligible {
    param($Pr, [string] $Repository)
    $Pr.state -eq 'open' -and !$Pr.draft -and $Pr.head.repo.full_name -eq $Repository -and
        'ai-needs-human' -notin $Pr.labels.name
}

function Invoke-GeminiReview {
    param([string] $Model, [string] $Patch)
    $payload = @{
        event = 'user'
        message = @{ content = "Review this diff for concrete regressions or correctness bugs.`n`n$Patch" }
    } | ConvertTo-Json -Depth 4 -Compress
    $oldEncoding = $OutputEncoding
    Push-Location -LiteralPath $PSScriptRoot
    try {
        $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $events = $payload | & $agy --settings $settings --agent pr-reviewer --model $Model --disable-slash-commands --input-format stream-json --output-format stream-json --print-timeout 120s
        if ($LASTEXITCODE -ne 0) { throw 'Antigravity review failed.' }
    } finally {
        $OutputEncoding = $oldEncoding
        Pop-Location
    }
    $parsed = @($events | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    $init = $parsed | Where-Object event -eq 'init' | Select-Object -First 1
    $result = $parsed | Where-Object event -eq 'result' | Select-Object -Last 1
    if ($init.init.agent -ne 'pr-reviewer' -or $init.init.permission_mode -ne 'strict' -or
        $result.result.status -ne 'SUCCESS' -or !$result.result.response) {
        throw 'Antigravity did not return a successful restricted review.'
    }
    $answer = $result.result.response.Trim() -replace '\A```(?:json)?\s*|\s*```\z', ''
    $review = ConvertFrom-Json -InputObject $answer
    if ($null -eq $review.findings -or @($review.findings).Count -gt 5) { throw 'Invalid review response.' }
    foreach ($finding in $review.findings) {
        if (!$finding.path -or $finding.line -isnot [int] -or $finding.line -lt 1 -or
            [string]::IsNullOrWhiteSpace($finding.body) -or $finding.body.Length -gt 1500) {
            throw 'Invalid inline finding.'
        }
    }
    $review
}

function Review-PullRequest {
    param([string] $Repository, [int] $Number, [string] $Model, [int] $MaxRevisions)
    $pr = Get-Pr $Repository $Number
    if (!(Test-Eligible $pr $Repository)) { return }
    $revision = $pr.head.sha
    if ($revision -notmatch '\A[0-9a-f]{40}\z') { throw 'Invalid PR commit.' }
    $directory = Join-Path $reports "auto/$Repository/$Number"
    $report = Join-Path $directory "$revision.json"
    $marker = "<!-- local-pr-review:$revision -->"
    $baselineFile = Join-Path $directory 'starting-revision.txt'
    if ($Baseline) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
        if (!(Test-Path -LiteralPath $baselineFile)) {
            Set-Content -LiteralPath $baselineFile -Value $revision -Encoding ASCII
        }
        return
    }
    if ((Test-Path -LiteralPath $baselineFile) -and
        (Get-Content -LiteralPath $baselineFile -Raw).Trim() -eq $revision) { return }
    Write-Host "$($pr.html_url) [$($revision.Substring(0, 8))] $Model"
    if (!$generateReview) { return }

    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $lock = [IO.File]::Open((Join-Path $directory 'review.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        if (!(Test-Path -LiteralPath $report)) {
            $attempts = @(Get-ChildItem -LiteralPath $directory -Filter '*.attempt')
            if ($attempts.Count -ge $MaxRevisions) {
                Write-Warning "PR #$Number reached its review limit. Review it manually."
                return
            }
            $attempt = "$report.attempt"
            if (Test-Path -LiteralPath $attempt) { return }
            $patch = Invoke-GitHub @('pr', 'diff', "$Number", '-R', $Repository, '--color', 'never')
            if (!$patch -or $patch.Length -gt 60000) {
                Write-Warning 'Diff is empty or exceeds the review size limit.'
                return
            }
            $current = Get-Pr $Repository $Number
            if ($current.head.sha -ne $revision -or $current.base.sha -ne $pr.base.sha -or
                !(Test-Eligible $current $Repository)) { return }
            New-Item -ItemType File -Path $attempt | Out-Null
            $review = Invoke-GeminiReview $Model $patch
            $record = @{ model = $Model; base = $pr.base.sha; findings = @($review.findings) }
            $record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$report.tmp" -Encoding UTF8
            Move-Item -LiteralPath "$report.tmp" -Destination $report
        }
        Write-Host "  Review saved at $report"
        if (!$Publish -or (Test-Path -LiteralPath "$report.posted")) { return }
        $saved = Get-Content -LiteralPath $report -Raw | ConvertFrom-Json
        if (@($saved.findings).Count -eq 0) { return }

        $endpoint = "repos/$Repository/pulls/$Number/reviews"
        $existing = Invoke-GitHub @('api', $endpoint, '--paginate', '--jq', '.[].body')
        if ($existing.Contains($marker)) {
            New-Item -ItemType File -Path "$report.posted" | Out-Null
            return
        }
        if (Test-Path -LiteralPath "$report.publish-attempt") {
            Write-Warning "Check the prior publishing attempt for PR #$Number before retrying."
            return
        }
        $current = Get-Pr $Repository $Number
        if ($current.head.sha -ne $revision -or $current.base.sha -ne $saved.base -or
            !(Test-Eligible $current $Repository)) { return }

        $comments = @($saved.findings | ForEach-Object {
            @{ path = $_.path; line = $_.line; side = 'RIGHT'; body = ($_.body -replace '@', [string][char]0xFF20) }
        })
        $body = @{
            commit_id = $revision
            event = 'COMMENT'
            body = "Automated Gemini PR review ($($saved.model)).`n`n$marker"
            comments = $comments
        } | ConvertTo-Json -Depth 5
        $request = "$report.request"
        [IO.File]::WriteAllText($request, $body, (New-Object System.Text.UTF8Encoding($false)))
        try {
            New-Item -ItemType File -Path "$report.publish-attempt" | Out-Null
            Invoke-GitHub @('api', '--method', 'POST', $endpoint, '--input', $request, '--jq', '.html_url') | Write-Host
            New-Item -ItemType File -Path "$report.posted" | Out-Null
        } finally {
            Remove-Item -LiteralPath $request
        }
    } finally {
        $lock.Dispose()
    }
}

do {
    $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'review-config.json') -Raw | ConvertFrom-Json
    if ($config.model -notmatch '\Agemini-[a-z0-9-]+\z' -or $config.maxRevisionsPerPr -notin (1..10)) {
        throw 'Set a Gemini model slug and a revision limit from 1 to 10.'
    }
    foreach ($entry in $config.repositories.PSObject.Properties) {
        if ($entry.Name -notmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*\z' -or
            $entry.Value -notmatch '\A(?:gemini(?:-[a-z0-9-]+)?|off)\z') {
            throw 'Use owner/repo entries with gemini, a Gemini model slug, or off.'
        }
        if ($entry.Value -eq 'off') { continue }
        $repository = $entry.Name
        $model = if ($entry.Value -eq 'gemini') { $config.model } else { $entry.Value }
        try {
            $json = Invoke-GitHub @('pr', 'list', '-R', $repository, '--author', '@me', '--limit', '100',
                '--json', 'number,isDraft,isCrossRepository')
            $items = @((ConvertFrom-Json -InputObject $json) | Where-Object { $_ -and !$_.isDraft -and !$_.isCrossRepository })
            if (!$items.Count) { Write-Host "${repository}: no eligible open PRs." }
            foreach ($item in $items) {
                try {
                    Review-PullRequest $repository $item.number $model $config.maxRevisionsPerPr
                } catch {
                    Write-Warning "${repository}#$($item.number): $($_.Exception.Message)"
                }
            }
        } catch {
            Write-Warning "${repository}: $($_.Exception.Message)"
        }
    }
    if ($Watch) { Start-Sleep -Seconds $IntervalSeconds }
} while ($Watch)
