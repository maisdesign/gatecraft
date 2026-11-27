$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent $PSScriptRoot
$log = Join-Path $repo ".gatecraft\update-skill.log"

# Optional unattended updater for a clone nobody edits by hand: fast-forwards `main` from
# `origin/main` when the checkout is clean. It pulls without asking - schedule it only where
# that is wanted. Exit 0 = up to date, updated, or deliberately skipped; exit 1 = a Git step failed.

# The log lives in a git-ignored folder that a fresh clone does not have yet.
[void](New-Item -ItemType Directory -Path (Split-Path -Parent $log) -Force)

Set-Location $repo

function Write-Log {
    param([string]$Message)
    Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message)
}

# A native command's nonzero exit is not an exception in PowerShell: check it after every Git step.
function Invoke-GitStep {
    param([string[]]$Arguments)
    $output = & git @Arguments 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Code = $code; Text = (($output | Out-String).Trim()) }
}

Write-Log "checking for updates..."

# An unreadable repository is a failure; a different branch or a missing upstream is a deliberate skip.
$probe = Invoke-GitStep @('rev-parse', '--git-dir')
$branch = Invoke-GitStep @('rev-parse', '--abbrev-ref', 'HEAD')
if ($probe.Code -ne 0 -or $branch.Code -ne 0) {
    Write-Log "ERROR: the repository could not be read (exit $($branch.Code)): $($branch.Text)"
    exit 1
}
$upstream = Invoke-GitStep @('rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{upstream}')
if ($branch.Text -cne 'main' -or $upstream.Code -ne 0 -or $upstream.Text -cne 'origin/main') {
    Write-Log "SKIPPED: this tool only fast-forwards branch main tracking origin/main (found branch '$($branch.Text)', upstream '$($upstream.Text)')."
    exit 0
}

$fetch = Invoke-GitStep @('fetch', '--quiet', 'origin', 'main')
if ($fetch.Code -ne 0) {
    Write-Log "ERROR: git fetch failed (exit $($fetch.Code)): $($fetch.Text)"
    exit 1
}

$counts = Invoke-GitStep @('rev-list', '--left-right', '--count', 'HEAD...origin/main')
if ($counts.Code -ne 0 -or $counts.Text -notmatch '^(\d+)\s+(\d+)$') {
    Write-Log "ERROR: could not compare HEAD with origin/main: $($counts.Text)"
    exit 1
}
$ahead = [int]$Matches[1]
$behind = [int]$Matches[2]

if ($behind -eq 0) {
    Write-Log "already up to date."
    exit 0
}
if ($ahead -gt 0) {
    Write-Log "SKIPPED: main has $ahead local commit(s) and is $behind behind; not a fast-forward."
    exit 0
}

$porcelain = Invoke-GitStep @('status', '--porcelain', '--untracked-files=all', '--ignore-submodules=none')
if ($porcelain.Code -ne 0) {
    Write-Log "ERROR: git status failed: $($porcelain.Text)"
    exit 1
}
if (-not [string]::IsNullOrWhiteSpace($porcelain.Text)) {
    Write-Log "SKIPPED: local changes present, not pulling ($behind commit(s) behind)."
    exit 0
}

$pull = Invoke-GitStep @('pull', '--ff-only', 'origin', 'main')
if ($pull.Code -ne 0) {
    Write-Log "ERROR: git pull --ff-only failed (exit $($pull.Code)): $($pull.Text)"
    exit 1
}
Write-Log "pulled $behind commit(s) successfully."
exit 0
