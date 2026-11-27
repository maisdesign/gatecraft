[CmdletBinding()]
param()

# Gate for scripts/check-update.ps1 (and the optional tools/update-skill.ps1): the observable states,
# and the invariant that the check writes nothing into the checkout - every file of the working tree
# AND of its .git directory is byte-identical afterwards - and runs nothing the checkout configures.
# Uses only throwaway local repositories and an isolated Git configuration.
# Not covered here: the fetch timeout path (it needs a remote that stalls), and checkout-local
# credential-helper / ssh-command settings (they need an authenticated or ssh remote; the script
# never runs a network command inside the checkout, which case 18 asserts on the source).

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -lt 7) {
    [Console]::Error.WriteLine('Test-CheckUpdate requires PowerShell 7 or newer.')
    exit 1
}

$skillFolder = Split-Path -Parent $PSScriptRoot
$script = Join-Path $skillFolder 'scripts/check-update.ps1'
$updater = Join-Path (Split-Path -Parent $skillFolder) 'tools/update-skill.ps1'
$pwshPath = (Get-Process -Id $PID).Path
$failures = [System.Collections.Generic.List[string]]::new()
$notes = [System.Collections.Generic.List[string]]::new()
$checks = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) { $script:failures.Add($Message) }
}

function Invoke-TestGit {
    param([string]$Directory, [string[]]$Arguments)
    $output = & git -C $Directory -c user.name=gate -c user.email=gate@example.invalid -c commit.gpgsign=false @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') failed in ${Directory}: $output" }
    return ($output | Out-String).Trim()
}

function New-Clone {
    param([string]$Source, [string]$Destination, [string[]]$Options = @())
    & git clone --quiet @Options $Source $Destination 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git clone $Source failed." }
}

function Invoke-Check {
    param([string]$SkillRoot, [int]$Timeout = 30)
    $raw = & $pwshPath -NoLogo -NoProfile -File $script -SkillRoot $SkillRoot -FetchTimeoutSeconds $Timeout
    $exit = $LASTEXITCODE
    $text = ($raw | Out-String).Trim()
    $parsed = $null
    try { $parsed = $text | ConvertFrom-Json } catch { $parsed = $null }
    return [pscustomobject]@{ Exit = $exit; Text = $text; Json = $parsed; Lines = @($raw).Count }
}

function Get-Sha256 {
    param([byte[]]$Bytes)
    return [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes))
}

# Everything the check promises not to change: every file under the repository, .git included,
# read straight from disk. No Git command is involved, so taking the snapshot cannot alter the index.
function Get-State {
    param([string]$Repository)
    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($file in (Get-ChildItem -LiteralPath $Repository -Recurse -Force -File | Sort-Object FullName)) {
        $files.Add($file.FullName.Substring($Repository.Length) + '=' + (Get-Sha256 ([System.IO.File]::ReadAllBytes($file.FullName))))
    }
    return [pscustomobject]@{ Files = $files }
}

function Assert-Untouched {
    param($Before, [string]$Repository, [string]$Case)
    $after = Get-State $Repository
    $changed = @(Compare-Object -ReferenceObject @($Before.Files) -DifferenceObject @($after.Files) | ForEach-Object { ($_.InputObject -split '=')[0] } | Sort-Object -Unique)
    Assert-True ($changed.Count -eq 0) "${Case}: files changed inside the checkout: $($changed -join ', ')"
}

function Add-UpstreamCommit {
    param([string]$Seed, [string]$File, [string]$Content, [string]$Message)
    [System.IO.File]::AppendAllText((Join-Path $Seed $File), $Content, [System.Text.UTF8Encoding]::new($false))
    Invoke-TestGit $Seed @('add', '--', $File) | Out-Null
    Invoke-TestGit $Seed @('commit', '--quiet', '-m', $Message) | Out-Null
    Invoke-TestGit $Seed @('push', '--quiet', 'origin', 'main') | Out-Null
}

function New-Publisher {
    param([string]$Remote, [string]$Seed, [switch]$WithUpdater)
    & git init --quiet --bare --initial-branch=main $Remote | Out-Null
    New-Clone $Remote $Seed
    [void](New-Item -ItemType Directory -Path (Join-Path $Seed 'gatecraft/references') -Force)
    [System.IO.File]::WriteAllText((Join-Path $Seed 'gatecraft/SKILL.md'), '# skill')
    [System.IO.File]::WriteAllText((Join-Path $Seed 'gatecraft/references/changelog.md'), "# Changelog`n`n- **2026-01-01** first entry`n")
    if ($WithUpdater) {
        [void](New-Item -ItemType Directory -Path (Join-Path $Seed 'tools') -Force)
        Copy-Item -LiteralPath $updater -Destination (Join-Path $Seed 'tools/update-skill.ps1')
        [System.IO.File]::WriteAllText((Join-Path $Seed '.gitignore'), "/.gatecraft/`n")
    }
    Invoke-TestGit $Seed @('checkout', '--quiet', '-B', 'main') | Out-Null
    Invoke-TestGit $Seed @('add', '-A') | Out-Null
    Invoke-TestGit $Seed @('commit', '--quiet', '-m', 'initial') | Out-Null
    Invoke-TestGit $Seed @('push', '--quiet', '-u', 'origin', 'main') | Out-Null
}

$root = Join-Path ([System.IO.Path]::GetTempPath()) ("gatecraft-check-update-" + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $root)
$savedEnvironment = @{}
foreach ($name in @('GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'PATH')) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }
try {
    # The developer's own Git configuration (autocrlf, hooks path, fsmonitor, aliases) must not decide the result.
    $isolatedConfig = Join-Path $root 'gitconfig'
    [System.IO.File]::WriteAllText($isolatedConfig, "[core]`n`tautocrlf = false`n[init]`n`tdefaultBranch = main`n[protocol `"file`"]`n`tallow = always`n")
    $env:GIT_CONFIG_GLOBAL = $isolatedConfig
    $env:GIT_CONFIG_NOSYSTEM = '1'

    $remote = Join-Path $root 'remote.git'
    $seed = Join-Path $root 'seed'
    $clone = Join-Path $root 'clone'
    New-Publisher $remote $seed
    New-Clone $remote $clone
    $skill = Join-Path $clone 'gatecraft'

    # 1. Up to date.
    $before = Get-State $clone
    $r = Invoke-Check $skill
    Assert-True ($r.Exit -eq 0 -and $null -ne $r.Json) "up-to-date: expected exit 0 and one JSON object, got exit=$($r.Exit) text=$($r.Text)"
    Assert-True ($r.Lines -eq 1) "up-to-date: stdout must be exactly one line, got $($r.Lines)."
    Assert-True ($r.Json.protocol -ceq 'gatecraft-update-check/v1') 'up-to-date: wrong protocol marker.'
    Assert-True ($r.Json.status -ceq 'up-to-date') "up-to-date: status was $($r.Json.status)."
    Assert-True ($r.Json.behind -eq 0 -and $r.Json.ahead -eq 0) 'up-to-date: counts must be 0/0.'
    Assert-True ($null -eq $r.Json.update_command) 'up-to-date: must not offer an update command.'
    Assert-Untouched $before $clone 'up-to-date'

    # 2. Behind by two commits, one of which adds a dated changelog entry.
    Add-UpstreamCommit $seed 'gatecraft/SKILL.md' "`nmore" 'docs: second'
    Add-UpstreamCommit $seed 'gatecraft/references/changelog.md' "- **2099-01-02** a new dated entry`n  - **not a headline** detail`n" 'docs: changelog entry'
    $before = Get-State $clone
    $r = Invoke-Check $skill
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'behind') "behind: status was $($r.Json.status) exit=$($r.Exit)."
    Assert-True ($r.Json.behind -eq 2 -and $r.Json.ahead -eq 0) "behind: expected 2 behind / 0 ahead, got $($r.Json.behind)/$($r.Json.ahead)."
    Assert-True (@($r.Json.commits).Count -eq 2) "behind: expected 2 commit subjects, got $(@($r.Json.commits).Count)."
    Assert-True ((@($r.Json.commits) -join '|') -match 'docs: changelog entry') 'behind: missing commit subject.'
    Assert-True ((@($r.Json.changelog_entries) -join ',') -ceq '2099-01-02') "behind: changelog_entries was '$(@($r.Json.changelog_entries) -join ',')'."
    Assert-True ($null -eq $r.Json.PSObject.Properties['dirty']) 'behind: the result must not claim to know whether the working tree is clean.'
    Assert-True ([string]$r.Json.update_command -ceq "git -C '$clone' pull --ff-only") "behind: update_command was '$($r.Json.update_command)'."
    Assert-True ($r.Json.local_commit -ceq (Invoke-TestGit $clone @('rev-parse', 'HEAD')) -and $r.Json.upstream_commit -ceq (Invoke-TestGit $seed @('rev-parse', 'HEAD'))) 'behind: commit ids are wrong.'
    Assert-True ($r.Json.update_command_shell -ceq 'powershell-or-posix') 'behind: update_command_shell is missing.'
    Assert-Untouched $before $clone 'behind'

    # 3. A stale FETCH_HEAD left in the checkout by someone else neither decides the answer nor gets overwritten.
    Invoke-TestGit $clone @('fetch', '--quiet', 'origin', (Invoke-TestGit $clone @('rev-parse', 'HEAD'))) | Out-Null
    $before = Get-State $clone
    $r = Invoke-Check $skill
    Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 2) "stale FETCH_HEAD: status=$($r.Json.status) behind=$($r.Json.behind)."
    Assert-Untouched $before $clone 'stale FETCH_HEAD'

    # 4. The same check through a junction (the documented multi-profile install), Windows only.
    if ($IsWindows) {
        $junction = Join-Path $root 'profile-skill'
        [void](New-Item -ItemType Junction -Path $junction -Target $skill)
        $r = Invoke-Check $junction
        Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 2) "junction: status was $($r.Json.status), behind $($r.Json.behind)."
        Assert-True ([System.IO.Path]::GetFullPath([string]$r.Json.repository_root) -eq [System.IO.Path]::GetFullPath($clone)) 'junction: did not resolve to the real checkout.'
        Assert-Untouched $before $clone 'junction'
    } else { $notes.Add('junction case skipped: not Windows') }

    # 5. Code the checkout configures must not run (fsmonitor program, clean filter), and a hostile
    #    fetch refspec must not move a local branch.
    $sentinelFs = Join-Path $root 'fsmonitor-ran'
    $sentinelFilter = Join-Path $root 'filter-ran'
    $fsProgram = Join-Path $root 'fsmonitor.sh'
    $filterProgram = Join-Path $root 'filter.sh'
    $toPosix = { param($p) $p -replace '\\', '/' }
    [System.IO.File]::WriteAllText($fsProgram, "#!/bin/sh`n: > '$(& $toPosix $sentinelFs)'`nexit 1`n")
    [System.IO.File]::WriteAllText($filterProgram, "#!/bin/sh`n: > '$(& $toPosix $sentinelFilter)'`ncat`n")
    if (-not $IsWindows) { & chmod +x $fsProgram $filterProgram }
    $gitDir = Invoke-TestGit $clone @('rev-parse', '--absolute-git-dir')
    [void](New-Item -ItemType Directory -Path (Join-Path $gitDir 'info') -Force)
    [System.IO.File]::WriteAllText((Join-Path $gitDir 'info/attributes'), "*.md filter=probe`n")
    Invoke-TestGit $clone @('config', 'core.fsmonitor', (& $toPosix $fsProgram)) | Out-Null
    Invoke-TestGit $clone @('config', 'filter.probe.clean', "sh '$(& $toPosix $filterProgram)'") | Out-Null
    Invoke-TestGit $clone @('branch', 'saved-work', 'HEAD') | Out-Null
    Invoke-TestGit $clone @('config', '--add', 'remote.origin.fetch', '+refs/heads/main:refs/heads/saved-work') | Out-Null
    $savedWork = Invoke-TestGit $clone @('rev-parse', 'refs/heads/saved-work')
    $skillFile = Join-Path $clone 'gatecraft/SKILL.md'
    # Arm: plain Git, without the script's protections, must actually run both programs on this
    # machine, otherwise the assertions below would pass without proving anything.
    (Get-Item -LiteralPath $skillFile).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-7)
    & git -C $clone status --porcelain 2>$null | Out-Null
    $armedFs = Test-Path -LiteralPath $sentinelFs
    $armedFilter = Test-Path -LiteralPath $sentinelFilter
    Remove-Item -LiteralPath $sentinelFs, $sentinelFilter -Force -ErrorAction SilentlyContinue
    # Plain Git just refreshed the index, so make the tracked file look changed again: only then
    # would an unprotected status have to run the filter a second time.
    (Get-Item -LiteralPath $skillFile).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-3)
    $before = Get-State $clone
    $r = Invoke-Check $skill
    Assert-True ($r.Json.status -ceq 'behind') "configured code: status was $($r.Json.status)."
    Assert-True $armedFs 'configured code: plain Git did not run the fsmonitor sentinel here, so this gate cannot prove the script avoids it.'
    Assert-True $armedFilter 'configured code: plain Git did not run the clean-filter sentinel here, so this gate cannot prove the script avoids it.'
    Assert-True (-not (Test-Path -LiteralPath $sentinelFs)) 'configured code: the core.fsmonitor program ran.'
    Assert-True (-not (Test-Path -LiteralPath $sentinelFilter)) 'configured code: the clean filter ran.'
    Assert-True ((Invoke-TestGit $clone @('rev-parse', 'refs/heads/saved-work')) -ceq $savedWork) 'configured code: a configured fetch refspec moved a local branch.'
    Assert-Untouched $before $clone 'configured code'
    Remove-Item -LiteralPath $sentinelFs, $sentinelFilter -Force -ErrorAction SilentlyContinue
    Invoke-TestGit $clone @('config', '--unset', 'core.fsmonitor') | Out-Null
    Invoke-TestGit $clone @('config', '--unset', 'filter.probe.clean') | Out-Null
    Invoke-TestGit $clone @('config', '--unset', 'remote.origin.fetch', 'saved-work') | Out-Null
    Invoke-TestGit $clone @('branch', '-D', 'saved-work') | Out-Null
    Remove-Item -LiteralPath (Join-Path $gitDir 'info/attributes') -Force
    Invoke-TestGit $clone @('status', '--porcelain') | Out-Null

    # 6. Local changes are not examined (that would mean comparing the working tree): the answer is the
    #    same, the untracked file is left exactly as it was, and the detail says so.
    [System.IO.File]::WriteAllText((Join-Path $clone 'untracked.txt'), 'local work')
    $before = Get-State $clone
    $r = Invoke-Check $skill
    Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 2) "local changes: status=$($r.Json.status) behind=$($r.Json.behind)."
    Assert-True ([string]$r.Json.detail -match 'Local changes in the checkout were not examined') 'local changes: the detail must say they were not examined.'
    Assert-Untouched $before $clone 'local changes'
    Remove-Item -LiteralPath (Join-Path $clone 'untracked.txt')

    # 6b. A submodule with its own clean filter and a stat-dirty file: nothing inside it is run either.
    $subRemote = Join-Path $root 'sub.git'
    $subSeed = Join-Path $root 'sub-seed'
    New-Publisher $subRemote $subSeed
    $withSub = Join-Path $root 'with-sub'
    New-Clone $remote $withSub
    Invoke-TestGit $withSub @('reset', '--quiet', '--hard', 'HEAD~1') | Out-Null
    Invoke-TestGit $withSub @('-c', 'protocol.file.allow=always', 'submodule', '--quiet', 'add', ($subRemote -replace '\\', '/'), 'vendor-sub') | Out-Null
    $subDir = Join-Path $withSub 'vendor-sub'
    $subGitDir = Invoke-TestGit $subDir @('rev-parse', '--absolute-git-dir')
    [void](New-Item -ItemType Directory -Path (Join-Path $subGitDir 'info') -Force)
    [System.IO.File]::WriteAllText((Join-Path $subGitDir 'info/attributes'), "*.md filter=probe`n")
    Invoke-TestGit $subDir @('config', 'filter.probe.clean', "sh '$(& $toPosix $filterProgram)'") | Out-Null
    $subFile = Join-Path $subDir 'gatecraft/SKILL.md'
    (Get-Item -LiteralPath $subFile).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-7)
    & git -C $withSub status --porcelain 2>$null | Out-Null
    $armedSub = Test-Path -LiteralPath $sentinelFilter
    Remove-Item -LiteralPath $sentinelFilter -Force -ErrorAction SilentlyContinue
    (Get-Item -LiteralPath $subFile).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-3)
    $before = Get-State $withSub
    $r = Invoke-Check (Join-Path $withSub 'gatecraft')
    Assert-True $armedSub 'submodule: plain Git did not run the submodule filter sentinel here, so this gate cannot prove the script avoids it.'
    Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 1) "submodule: status=$($r.Json.status) behind=$($r.Json.behind)."
    Assert-True (-not (Test-Path -LiteralPath $sentinelFilter)) 'submodule: a filter configured inside the submodule ran.'
    Assert-Untouched $before $withSub 'submodule'
    Remove-Item -LiteralPath $sentinelFilter -Force -ErrorAction SilentlyContinue

    # 6c. A caller that exports GIT_DIR / GIT_WORK_TREE (as inside a hook) must not redirect the check:
    #     the answer is still about the skill's checkout, and the repository GIT_DIR names is untouched.
    $victim = Join-Path $root 'victim'
    New-Clone $remote $victim
    $beforeVictim = Get-State $victim
    $before = Get-State $clone
    $env:GIT_DIR = Join-Path $victim '.git'
    $env:GIT_WORK_TREE = $victim
    try { $r = Invoke-Check $skill } finally { Remove-Item Env:GIT_DIR, Env:GIT_WORK_TREE -ErrorAction SilentlyContinue }
    Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 2 -and [System.IO.Path]::GetFullPath([string]$r.Json.repository_root) -eq [System.IO.Path]::GetFullPath($clone)) "inherited GIT_DIR: status=$($r.Json.status) behind=$($r.Json.behind) root=$($r.Json.repository_root)."
    Assert-Untouched $beforeVictim $victim 'inherited GIT_DIR (the repository it names)'
    Assert-Untouched $before $clone 'inherited GIT_DIR (the checkout)'

    # 6d. An environment that allows the ext:: transport plus a checkout whose remote URL names a
    #     command: the command must not run, and the answer is "could not tell".
    $sentinelExt = Join-Path $root 'ext-ran'
    $extProgram = Join-Path $root 'ext.sh'
    [System.IO.File]::WriteAllText($extProgram, "#!/bin/sh`n: > '$(& $toPosix $sentinelExt)'`nexit 1`n")
    if (-not $IsWindows) { & chmod +x $extProgram }
    $extUrl = "ext::sh $(& $toPosix $extProgram)"
    $extClone = Join-Path $root 'ext-clone'
    New-Clone $remote $extClone
    Invoke-TestGit $extClone @('remote', 'set-url', 'origin', $extUrl) | Out-Null
    $env:GIT_ALLOW_PROTOCOL = 'ext:file'
    try {
        & git -C $extClone ls-remote origin 2>$null | Out-Null
        $armedExt = Test-Path -LiteralPath $sentinelExt
        Remove-Item -LiteralPath $sentinelExt -Force -ErrorAction SilentlyContinue
        $before = Get-State $extClone
        $r = Invoke-Check (Join-Path $extClone 'gatecraft')
    } finally { Remove-Item Env:GIT_ALLOW_PROTOCOL -ErrorAction SilentlyContinue }
    Assert-True $armedExt 'ext transport: plain Git did not run the ext:: sentinel here, so this gate cannot prove the script avoids it.'
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'fetch-failed') "ext transport: status=$($r.Json.status) exit=$($r.Exit)."
    Assert-True (-not (Test-Path -LiteralPath $sentinelExt)) 'ext transport: the command named by an ext:: remote URL ran.'
    Assert-Untouched $before $extClone 'ext transport'
    # An environment that allows only transports outside the script's list leaves nothing usable:
    # the answer is "could not tell", not a silent fallback to the full list.
    $env:GIT_ALLOW_PROTOCOL = 'ext'
    try { $r = Invoke-Check $skill } finally { Remove-Item Env:GIT_ALLOW_PROTOCOL -ErrorAction SilentlyContinue }
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'fetch-failed') "empty transport intersection: status=$($r.Json.status) exit=$($r.Exit)."
    Remove-Item -LiteralPath $sentinelExt -Force -ErrorAction SilentlyContinue

    # 7. Local commit plus missing upstream commits: diverged, no update command.
    [System.IO.File]::WriteAllText((Join-Path $clone 'local.txt'), 'local commit')
    Invoke-TestGit $clone @('add', '-A') | Out-Null
    Invoke-TestGit $clone @('commit', '--quiet', '-m', 'local only') | Out-Null
    $before = Get-State $clone
    $r = Invoke-Check $skill
    Assert-True ($r.Json.status -ceq 'diverged' -and $r.Json.ahead -eq 1 -and $r.Json.behind -eq 2) "diverged: status=$($r.Json.status) ahead=$($r.Json.ahead) behind=$($r.Json.behind)."
    Assert-True ($null -eq $r.Json.update_command) 'diverged: must not offer a fast-forward.'
    Assert-Untouched $before $clone 'diverged'

    # 8. Only ahead.
    $aheadClone = Join-Path $root 'ahead'
    New-Clone $remote $aheadClone
    [System.IO.File]::WriteAllText((Join-Path $aheadClone 'local.txt'), 'local commit')
    Invoke-TestGit $aheadClone @('add', '-A') | Out-Null
    Invoke-TestGit $aheadClone @('commit', '--quiet', '-m', 'local only') | Out-Null
    $before = Get-State $aheadClone
    $r = Invoke-Check (Join-Path $aheadClone 'gatecraft')
    Assert-True ($r.Json.status -ceq 'ahead' -and $r.Json.ahead -eq 1 -and $r.Json.behind -eq 0) "ahead: status=$($r.Json.status)."
    Assert-Untouched $before $aheadClone 'ahead'

    # 9. Detached HEAD / no upstream.
    $detached = Join-Path $root 'detached'
    New-Clone $remote $detached
    Invoke-TestGit $detached @('checkout', '--quiet', '--detach') | Out-Null
    $before = Get-State $detached
    $r = Invoke-Check (Join-Path $detached 'gatecraft')
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'no-upstream') "no-upstream: status=$($r.Json.status) exit=$($r.Exit)."
    Assert-Untouched $before $detached 'no-upstream'

    # 10. Remote unreachable: says it could not tell, exit 0, never claims up to date.
    $offline = Join-Path $root 'offline'
    New-Clone $remote $offline
    Invoke-TestGit $offline @('remote', 'set-url', 'origin', (Join-Path $root 'no-such-remote.git')) | Out-Null
    $before = Get-State $offline
    $r = Invoke-Check (Join-Path $offline 'gatecraft')
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'fetch-failed') "fetch-failed: status=$($r.Json.status) exit=$($r.Exit)."
    Assert-True ($null -eq $r.Json.behind -and $null -eq $r.Json.update_command) 'fetch-failed: must not report counts or an update command.'
    Assert-Untouched $before $offline 'fetch-failed'

    # 11. A path with spaces and shell metacharacters: the offered command must carry it literally.
    $oddParent = Join-Path $root 'odd $(Write-Output PROBE) & `tick'
    $odd = Join-Path $oddParent 'clone'
    [void](New-Item -ItemType Directory -Path $oddParent)
    New-Clone $remote $odd
    Invoke-TestGit $odd @('reset', '--quiet', '--hard', 'HEAD~1') | Out-Null
    $r = Invoke-Check (Join-Path $odd 'gatecraft')
    Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 1) "odd path: status=$($r.Json.status) behind=$($r.Json.behind)."
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput([string]$r.Json.update_command, [ref]$tokens, [ref]$parseErrors)
    $elements = @($ast.EndBlock.Statements[0].PipelineElements[0].CommandElements)
    Assert-True (@($parseErrors).Count -eq 0 -and $elements.Count -eq 5) "odd path: update_command does not parse as one five-word command: $($r.Json.update_command)"
    Assert-True ($elements.Count -eq 5 -and $elements[2] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $elements[2].Value -ceq $odd) 'odd path: the path is not a single literal string in update_command.'

    # 12. A path containing a single quote: no ready-made command at all.
    $quoteParent = Join-Path $root "it's here"
    $quoted = Join-Path $quoteParent 'clone'
    [void](New-Item -ItemType Directory -Path $quoteParent)
    New-Clone $remote $quoted
    Invoke-TestGit $quoted @('reset', '--quiet', '--hard', 'HEAD~1') | Out-Null
    $r = Invoke-Check (Join-Path $quoted 'gatecraft')
    Assert-True ($r.Json.status -ceq 'behind' -and $null -eq $r.Json.update_command) "quote path: status=$($r.Json.status) update_command=$($r.Json.update_command)."

    # 12b. A typographic quote (U+2019) closes a single-quoted string in PowerShell just like ': same rule.
    $curlyParent = Join-Path $root ("curly" + [char]0x2019 + " ; Write-Output PROBE; #")
    $curly = Join-Path $curlyParent 'clone'
    [void](New-Item -ItemType Directory -Path $curlyParent)
    New-Clone $remote $curly
    Invoke-TestGit $curly @('reset', '--quiet', '--hard', 'HEAD~1') | Out-Null
    $r = Invoke-Check (Join-Path $curly 'gatecraft')
    Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 1 -and $null -eq $r.Json.update_command) "typographic quote path: status=$($r.Json.status) update_command=$($r.Json.update_command)."

    # 13. A shallow clone: the upstream's full history is downloaded aside, so "behind" is still exact;
    #     once the upstream no longer contains the shallow commit the answer is "cannot tell".
    $remote2 = Join-Path $root 'remote2.git'
    $seed2 = Join-Path $root 'seed2'
    New-Publisher $remote2 $seed2
    Add-UpstreamCommit $seed2 'gatecraft/SKILL.md' "`nsecond" 'docs: second'
    $shallow = Join-Path $root 'shallow'
    New-Clone ('file:///' + ($remote2 -replace '\\', '/').TrimStart('/')) $shallow @('--depth', '1')
    Add-UpstreamCommit $seed2 'gatecraft/SKILL.md' "`nthird" 'docs: third'
    $before = Get-State $shallow
    $r = Invoke-Check (Join-Path $shallow 'gatecraft')
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'behind' -and $r.Json.behind -eq 1 -and $r.Json.ahead -eq 0) "shallow behind: status=$($r.Json.status) behind=$($r.Json.behind) ahead=$($r.Json.ahead)."
    Assert-Untouched $before $shallow 'shallow behind'
    Invoke-TestGit $seed2 @('reset', '--quiet', '--hard', 'HEAD~2') | Out-Null
    Invoke-TestGit $seed2 @('push', '--quiet', '--force', 'origin', 'main') | Out-Null
    $r = Invoke-Check (Join-Path $shallow 'gatecraft')
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'incomplete-history' -and $null -eq $r.Json.behind -and $null -eq $r.Json.update_command) "shallow rewound upstream: expected incomplete-history without counts (never a false diverged), got status=$($r.Json.status) ahead=$($r.Json.ahead) behind=$($r.Json.behind)."
    Assert-Untouched $before $shallow 'shallow rewound upstream'

    # 13b. An upstream replaced by an unrelated history: cannot tell, never "diverged" with made-up counts.
    Invoke-TestGit $seed2 @('checkout', '--quiet', '--orphan', 'fresh') | Out-Null
    Invoke-TestGit $seed2 @('commit', '--quiet', '-m', 'unrelated root') | Out-Null
    Invoke-TestGit $seed2 @('push', '--quiet', '--force', 'origin', 'fresh:main') | Out-Null
    $r = Invoke-Check (Join-Path $shallow 'gatecraft')
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'incomplete-history') "unrelated history: status=$($r.Json.status) exit=$($r.Exit)."
    Assert-True ($null -eq $r.Json.behind -and $null -eq $r.Json.update_command) 'unrelated history: must not report counts or an update command.'
    Assert-Untouched $before $shallow 'unrelated history'

    # 13c. A remote whose name is not plain letters, with a relative URL.
    $named = Join-Path $root 'named'
    New-Clone $remote $named @('--origin', 'team+ci')
    Invoke-TestGit $named @('remote', 'set-url', 'team+ci', '../remote.git') | Out-Null
    Invoke-TestGit $named @('reset', '--quiet', '--hard', 'HEAD~1') | Out-Null
    $before = Get-State $named
    $r = Invoke-Check (Join-Path $named 'gatecraft')
    Assert-True ($r.Json.status -ceq 'behind' -and $r.Json.behind -eq 1 -and $r.Json.upstream -ceq 'team+ci/main') "named remote: status=$($r.Json.status) behind=$($r.Json.behind) upstream=$($r.Json.upstream)."
    Assert-Untouched $before $named 'named remote'

    # 14. A plain copy outside any repository.
    $copy = Join-Path $root 'plain-copy/gatecraft'
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $copy) -Force)
    Copy-Item -LiteralPath (Join-Path $seed 'gatecraft') -Destination $copy -Recurse
    $r = Invoke-Check $copy
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'not-a-checkout') "plain copy: status=$($r.Json.status) exit=$($r.Exit)."
    Assert-True ([string]$r.Json.detail -match 'INSTALL\.md') 'plain copy: the detail must point at INSTALL.md.'

    # 15. A copy committed inside some other repository must not be compared with that project's upstream.
    $projectRemote = Join-Path $root 'project.git'
    $project = Join-Path $root 'project'
    & git init --quiet --bare --initial-branch=main $projectRemote | Out-Null
    New-Clone $projectRemote $project
    $vendored = Join-Path $project '.claude/skills/gatecraft'
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $vendored) -Force)
    Copy-Item -LiteralPath (Join-Path $seed 'gatecraft') -Destination $vendored -Recurse
    Invoke-TestGit $project @('checkout', '--quiet', '-B', 'main') | Out-Null
    Invoke-TestGit $project @('add', '-A') | Out-Null
    Invoke-TestGit $project @('commit', '--quiet', '-m', 'project with vendored skill') | Out-Null
    Invoke-TestGit $project @('push', '--quiet', '-u', 'origin', 'main') | Out-Null
    $before = Get-State $project
    $r = Invoke-Check $vendored
    Assert-True ($r.Exit -eq 0 -and $r.Json.status -ceq 'not-a-checkout') "vendored copy: status=$($r.Json.status) exit=$($r.Exit)."
    Assert-True ($null -eq $r.Json.repository_root) 'vendored copy: must not name the host project as the Gatecraft repository.'
    Assert-Untouched $before $project 'vendored copy'

    # 16. Git not on PATH.
    $emptyPath = Join-Path $root 'empty-path'
    [void](New-Item -ItemType Directory -Path $emptyPath)
    $env:PATH = $emptyPath
    try { $r = Invoke-Check $skill } finally { $env:PATH = $savedEnvironment['PATH'] }
    Assert-True ($r.Exit -eq 0 -and $null -ne $r.Json -and $r.Json.status -ceq 'git-missing') "git-missing: exit=$($r.Exit) text=$($r.Text)"

    # 17. Misuse is the only nonzero exit.
    & $pwshPath -NoLogo -NoProfile -File $script -SkillRoot (Join-Path $root 'does-not-exist') 2>$null | Out-Null
    Assert-True ($LASTEXITCODE -eq 1) "missing folder: expected exit 1, got $LASTEXITCODE."

    # 18. The script source: only read-only subcommands, and the two that write or use the network
    #     (init, fetch) run in the throwaway repository, never in the checkout.
    $source = Get-Content -LiteralPath $script -Raw
    $calls = @([regex]::Matches($source, "Invoke-Git -WorkingDirectory (\S+)[^\r\n]*?-Arguments @\('([a-z-]+)'"))
    $subcommands = @($calls | ForEach-Object { $_.Groups[2].Value } | Sort-Object -Unique)
    $allowed = @('config', 'diff', 'fetch', 'init', 'log', 'ls-files', 'merge-base', 'rev-list', 'rev-parse')
    Assert-True ($subcommands.Count -eq $allowed.Count -and @($subcommands | Where-Object { $_ -notin $allowed }).Count -eq 0) "source: unexpected git subcommands: $($subcommands -join ', ')"
    Assert-True (@([regex]::Matches($source, "(?m)^[^#\r\n]*Invoke-Git -WorkingDirectory ")).Count -eq $calls.Count) 'source: an Invoke-Git call was not recognised by this gate.'
    foreach ($call in $calls) {
        $where = $call.Groups[1].Value
        $what = $call.Groups[2].Value
        if ($what -in @('fetch', 'init', 'diff', 'log', 'merge-base', 'rev-list')) { Assert-True ($where -ceq '$scratch') "source: git $what runs in $where instead of the throwaway repository." }
        if ($what -in @('ls-files', 'config')) { Assert-True ($where -cne '$scratch') "source: git $what unexpectedly runs in the throwaway repository." }
    }
    Assert-True ($source -notmatch "'config',\s*'(?!--get')") 'source: git config is used for something other than reading.'
    Assert-True ($source -match "Environment\['GIT_NO_LAZY_FETCH'\] = '1'") 'source: lazy fetching in a partial clone is not disabled.'
    foreach ($treeCommand in @('status', 'diff-index', 'diff-files', 'update-index', 'add', 'stash', 'checkout', 'submodule')) {
        Assert-True ($subcommands -notcontains $treeCommand) "source: git $treeCommand compares or changes the working tree."
    }

    # 19. tools/update-skill.ps1 on a fresh clone: fast-forwards a clean main, logs it, exits 0.
    $remote3 = Join-Path $root 'remote3.git'
    $seed3 = Join-Path $root 'seed3'
    New-Publisher $remote3 $seed3 -WithUpdater
    $auto = Join-Path $root 'auto'
    New-Clone $remote3 $auto
    Add-UpstreamCommit $seed3 'gatecraft/SKILL.md' "`nnew" 'docs: new'
    & $pwshPath -NoLogo -NoProfile -File (Join-Path $auto 'tools/update-skill.ps1') | Out-Null
    $autoLog = Get-Content -LiteralPath (Join-Path $auto '.gatecraft/update-skill.log') -Raw
    Assert-True ($LASTEXITCODE -eq 0 -and $autoLog -match 'pulled 1 commit') "updater: expected a logged fast-forward, exit=$LASTEXITCODE log=$autoLog"
    Assert-True ((Invoke-TestGit $auto @('rev-parse', 'HEAD')) -ceq (Invoke-TestGit $seed3 @('rev-parse', 'HEAD'))) 'updater: the clean clone was not fast-forwarded.'

    # 20. The updater skips a dirty checkout and any branch that is not main tracking origin/main.
    Add-UpstreamCommit $seed3 'gatecraft/SKILL.md' "`nnewer" 'docs: newer'
    [System.IO.File]::WriteAllText((Join-Path $auto 'wip.txt'), 'work in progress')
    $headBefore = Invoke-TestGit $auto @('rev-parse', 'HEAD')
    & $pwshPath -NoLogo -NoProfile -File (Join-Path $auto 'tools/update-skill.ps1') | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and (Invoke-TestGit $auto @('rev-parse', 'HEAD')) -ceq $headBefore) 'updater: pulled over local changes.'
    Remove-Item -LiteralPath (Join-Path $auto 'wip.txt')
    Invoke-TestGit $auto @('checkout', '--quiet', '-b', 'release') | Out-Null
    Invoke-TestGit $auto @('branch', '--quiet', '--set-upstream-to=origin/main') | Out-Null
    & $pwshPath -NoLogo -NoProfile -File (Join-Path $auto 'tools/update-skill.ps1') | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and (Invoke-TestGit $auto @('rev-parse', 'HEAD')) -ceq $headBefore) 'updater: updated a branch other than main.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $auto '.gatecraft/update-skill.log') -Raw) -match "SKIPPED: this tool only fast-forwards branch main") 'updater: the wrong-branch skip was not logged.'

    # 21. The updater reports a failed Git step as a failure instead of logging success.
    Invoke-TestGit $auto @('checkout', '--quiet', 'main') | Out-Null
    Invoke-TestGit $auto @('remote', 'set-url', 'origin', (Join-Path $root 'no-such-remote.git')) | Out-Null
    & $pwshPath -NoLogo -NoProfile -File (Join-Path $auto 'tools/update-skill.ps1') | Out-Null
    Assert-True ($LASTEXITCODE -eq 1) "updater: an unreachable remote must exit 1, got $LASTEXITCODE."
    $autoLog = Get-Content -LiteralPath (Join-Path $auto '.gatecraft/update-skill.log') -Raw
    Assert-True ($autoLog -match 'ERROR: git fetch failed' -and @([regex]::Matches($autoLog, 'pulled \d+ commit')).Count -eq 1) 'updater: a failed fetch was not logged as an error, or success was logged again.'

    # 21b. The updater treats an unreadable repository as a failure, not as a deliberate skip.
    [System.IO.File]::AppendAllText((Join-Path (Invoke-TestGit $auto @('rev-parse', '--absolute-git-dir')) 'config'), "`n[broken`n")
    & $pwshPath -NoLogo -NoProfile -File (Join-Path $auto 'tools/update-skill.ps1') | Out-Null
    Assert-True ($LASTEXITCODE -eq 1) "updater: a malformed repository configuration must exit 1, got $LASTEXITCODE."

    # 22. Wiring: the bootstrap, the contract and the install guide name the script and every status it can emit.
    $statuses = @([regex]::Matches($source, "-Status '([a-z-]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    Assert-True ($statuses.Count -eq 9) "wiring: expected 9 distinct statuses in the script, found $($statuses.Count): $($statuses -join ', ')"
    foreach ($doc in @('references/step0-bootstrap.md', 'references/execution-contract.md', 'SKILL.md')) {
        $text = Get-Content -LiteralPath (Join-Path $skillFolder $doc) -Raw
        Assert-True ($text -match 'scripts/check-update\.ps1') "wiring: $doc does not cite scripts/check-update.ps1."
    }
    $install = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $skillFolder) 'INSTALL.md') -Raw
    $bootstrap = Get-Content -LiteralPath (Join-Path $skillFolder 'references/step0-bootstrap.md') -Raw
    Assert-True ($install -match 'check-update\.ps1' -and $install -match 'pull --ff-only') 'wiring: INSTALL.md does not explain how to check for and apply an update.'
    foreach ($status in $statuses) {
        Assert-True ($install.Contains("``$status``")) "wiring: INSTALL.md does not document status $status."
        Assert-True ($bootstrap.Contains("``$status``")) "wiring: step0-bootstrap.md does not say what to do on status $status."
    }
    Assert-True (Test-Path -LiteralPath (Join-Path $skillFolder 'scripts/check-update.sh') -PathType Leaf) 'wiring: scripts/check-update.sh is missing.'
} finally {
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
    # Git marks pack files read-only on Windows; clear that before removing the sandbox.
    Get-ChildItem -LiteralPath $root -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { try { $_.IsReadOnly = $false } catch { } }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

foreach ($note in $notes) { [Console]::Out.WriteLine(" - note: $note") }
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { [Console]::Error.WriteLine("FAIL: $failure") }
    [Console]::Error.WriteLine("Test-CheckUpdate failed: $($failures.Count) of $checks checks.")
    exit 1
}

[Console]::Out.WriteLine("Skill update check gate passed: $checks checks; every status of check-update.ps1, junction and hostile-path handling, armed sentinels (fsmonitor, filter, submodule filter) not run, checkout left byte-identical, and the optional updater's pull/skip/failure paths.")
