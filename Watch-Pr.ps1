[CmdletBinding()]
param(
    [switch] $Watch,
    [switch] $Antigravity,
    [ValidateRange(60, 3600)]
    [int] $IntervalSeconds = 180
)

$ErrorActionPreference = 'Stop'
$gh = (Get-Command gh -CommandType Application).Source
if ($Antigravity) {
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
$repos = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'repos.json') -Raw | ConvertFrom-Json)
foreach ($repo in $repos) {
    if ($repo -notmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*\z') {
        throw "Expected an owner/repo entry in repos.json."
    }
}

function Invoke-GitHub {
    param([string[]] $Arguments)
    $result = & $gh @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "GitHub CLI exited with code $LASTEXITCODE."
    }
    $result -join "`n"
}

function Check-Repository {
    param([string] $Repository)
    $list = Invoke-GitHub @('pr', 'list', '-R', $Repository, '--label', 'ai-loop', '--limit', '100', '--json', 'number')
    $items = @(ConvertFrom-Json -InputObject $list | Where-Object { $_ })
    if ($items.Count -eq 0) {
        Write-Host "${Repository}: no open PRs labeled ai-loop."
    }
    foreach ($item in $items) {
        $fields = 'number,url,state,headRefOid,isDraft,isCrossRepository,labels,mergeStateStatus,reviews,statusCheckRollup'
        $pr = Invoke-GitHub @('pr', 'view', "$($item.number)", '-R', $Repository, '--json', $fields) | ConvertFrom-Json
        if ($pr.state -ne 'OPEN' -or $pr.isDraft -or $pr.isCrossRepository -or
            'ai-loop' -notin $pr.labels.name) {
            continue
        }

        $revision = $pr.headRefOid
        $reviews = @($pr.reviews | Where-Object {
            $_.commit.oid -eq $revision -and $_.author.login -in @('chatgpt-codex-connector', 'chatgpt-codex-connector[bot]')
        })
        $checks = @($pr.statusCheckRollup | Where-Object { $_ })
        $checksPassed = $checks.Count -gt 0 -and @($checks | Where-Object {
            $_.conclusion -notin @('SUCCESS', 'NEUTRAL', 'SKIPPED') -and $_.state -ne 'SUCCESS'
        }).Count -eq 0

        if ('ai-needs-human' -in $pr.labels.name -or $pr.mergeStateStatus -eq 'DIRTY') {
            $status = 'Needs human'
        } elseif ('ai-second-opinion' -in $pr.labels.name) {
            $status = 'Antigravity second opinion requested'
        } elseif ($checksPassed -and $pr.mergeStateStatus -eq 'CLEAN' -and $reviews.Count -gt 0) {
            $status = 'Checks green and Codex reviewed this commit. Confirm open threads before merging'
        } else {
            $status = 'Waiting on review, CI, or merge requirements'
        }
        Write-Host "$($pr.url) [$($revision.Substring(0, 8))] $status"
        if ($status -eq 'Antigravity second opinion requested') {
            if ($Antigravity) {
                Invoke-SecondOpinion $Repository $pr
            } else {
                Write-Host "  Use Second-opinion.md in the app or rerun with -Antigravity."
            }
        }
    }
}

function Invoke-SecondOpinion {
    param([string] $Repository, $Pr)

    $reportDirectory = Join-Path $PSScriptRoot "reports/$Repository/$($Pr.number)"
    New-Item -ItemType Directory -Path $reportDirectory -Force | Out-Null
    $report = Join-Path $reportDirectory "$($Pr.headRefOid).md"
    if (Test-Path -LiteralPath $report) {
        Write-Host "  Saved second opinion at $report"
        return
    }

    $finding = Invoke-GitHub @('api', "repos/$Repository/pulls/$($Pr.number)/comments", '--paginate',
        '--jq', '.[] | select(.user.login == "chatgpt-codex-connector[bot]") | {commit_id, path, body}') |
        ForEach-Object { $_ -split "`n" } | Where-Object { $_ } |
        ForEach-Object { ConvertFrom-Json -InputObject $_ } |
        Where-Object { $_.commit_id -eq $Pr.headRefOid } | Select-Object -Last 1
    if (!$finding) {
        Write-Host '  Waiting for a Codex inline finding on this commit.'
        return
    }
    $patch = Invoke-GitHub @('pr', 'diff', "$($Pr.number)", '-R', $Repository, '--patch')
    if ($patch.Length -gt 60000 -or $finding.body.Length -gt 8000) {
        Write-Host '  Evidence exceeds the automated review limit. Use Second-opinion.md in the app.'
        return
    }
    $current = Invoke-GitHub @('pr', 'view', "$($Pr.number)", '-R', $Repository,
        '--json', 'state,headRefOid,labels,isDraft') | ConvertFrom-Json
    if ($current.state -ne 'OPEN' -or $current.isDraft -or $current.headRefOid -ne $Pr.headRefOid -or
        'ai-loop' -notin $current.labels.name -or 'ai-second-opinion' -notin $current.labels.name -or
        'ai-needs-human' -in $current.labels.name) {
        return
    }

    $attempt = "$report.attempt"
    try {
        $claim = [IO.File]::Open($attempt, [IO.FileMode]::CreateNew)
        $claim.Dispose()
    } catch [IO.IOException] {
        if (!(Test-Path -LiteralPath $attempt)) { throw }
        Write-Warning "A second opinion was already attempted for this commit. Check $attempt before retrying."
        return
    }
    $payload = @{
        event = 'user'
        message = @{ content = "Review the finding for $($Pr.url) at $($Pr.headRefOid).`n`nFINDING`n$($finding.path)`n$($finding.body)`n`nPATCH`n$patch" }
    } | ConvertTo-Json -Depth 4 -Compress
    Push-Location -LiteralPath $PSScriptRoot
    $previousEncoding = $OutputEncoding
    try {
        $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $settings = Join-Path $PSScriptRoot 'antigravity-settings.json'
        $events = $payload | & $agy --settings $settings --agent pr-second-opinion --disable-slash-commands --input-format stream-json --output-format stream-json --print-timeout 120s
        if ($LASTEXITCODE -ne 0) { throw "Antigravity exited with code $LASTEXITCODE." }
    } finally {
        $OutputEncoding = $previousEncoding
        Pop-Location
    }
    $parsed = @($events | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    $init = $parsed | Where-Object event -eq 'init' | Select-Object -First 1
    $result = $parsed | Where-Object event -eq 'result' | Select-Object -Last 1
    if ($init.init.agent -ne 'pr-second-opinion' -or $init.init.permission_mode -ne 'strict' -or
        $result.result.status -ne 'SUCCESS' -or !$result.result.response) {
        throw 'Antigravity did not return a successful restricted review.'
    }
    Set-Content -LiteralPath $report -Encoding UTF8 -Value "# Antigravity second opinion`n`n$($Pr.url) at $($Pr.headRefOid)`n`n$($result.result.response)"
    Write-Host "  Saved second opinion at $report"
}

do {
    foreach ($repo in $repos) {
        try {
            Check-Repository $repo
        } catch {
            if (!$Watch) { throw }
            Write-Warning "${repo}: $($_.Exception.Message)"
        }
    }
    if ($Watch) { Start-Sleep -Seconds $IntervalSeconds }
} while ($Watch)
