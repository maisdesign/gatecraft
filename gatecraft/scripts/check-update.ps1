[CmdletBinding()]
param(
    # The skill folder to check (the one holding SKILL.md). Defaults to the folder this script was loaded from.
    [string]$SkillRoot = (Split-Path -Parent $PSScriptRoot),
    [ValidateRange(1, 600)]
    [int]$FetchTimeoutSeconds = 30
)

# Reports whether the Gatecraft checkout this skill is loaded from is behind its upstream.
#
# It writes nothing into that checkout - not the working tree, not the index, not a ref, not even
# FETCH_HEAD. The upstream branch is downloaded into a throwaway bare repository in the temp folder
# that borrows the checkout's objects read-only, and every comparison runs there on fixed commit ids.
# Output: exactly one compact JSON object on stdout. Exit 0 for every observed state, including
# "cannot tell"; exit 1 only when the script itself is misused (PowerShell < 7, missing folder).
#
# Trust boundary. Inside the checkout only plumbing queries run (rev-parse, ls-files, config --get):
# nothing that compares the working tree, so no filter, fsmonitor program, hook or lazy fetch of the
# checkout is ever started. All network access happens from the throwaway repository, so nothing in
# the checkout's own configuration (credential helper, ssh command, fetch refspecs, URL rewrites,
# upload-pack override) takes part. The user's global Git and SSH setup is used exactly as it is.
# Only https, http, ssh, git and file transports are allowed, whatever the environment says.
# Removing the temp folder is best effort: a killed process, or a file still locked on Windows,
# can leave a gatecraft-update-check-* folder behind.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -lt 7) {
    [Console]::Error.WriteLine('UPDATE_CHECK_FAILED code=powershell-version-unsupported')
    exit 1
}

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$result = [ordered]@{
    protocol             = 'gatecraft-update-check/v1'
    status               = 'unknown'
    skill_root           = $null
    repository_root      = $null
    upstream             = $null
    local_commit         = $null
    upstream_commit      = $null
    behind               = $null
    ahead                = $null
    commits              = @()
    changelog_entries    = @()
    update_command       = $null
    update_command_shell = $null
    detail               = $null
}

$scratch = $null

function Remove-Scratch {
    if ($script:scratch -and (Test-Path -LiteralPath $script:scratch)) {
        # Git marks pack files read-only on Windows.
        Get-ChildItem -LiteralPath $script:scratch -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { try { $_.IsReadOnly = $false } catch { } }
        Remove-Item -LiteralPath $script:scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Write-Result {
    param([string]$Status, [string]$Detail)
    Remove-Scratch
    $result.status = $Status
    if ($Detail) { $result.detail = $Detail }
    [Console]::Out.WriteLine(($result | ConvertTo-Json -Compress -Depth 4))
    exit 0
}

# Git walks up from the path it is given, so a skill folder reached through a junction/symlink
# (the documented multi-profile install) has to be resolved to its real location first.
function Resolve-RealDirectory {
    param([Parameter(Mandatory)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $tail = [System.Collections.Generic.List[string]]::new()
    $current = $full
    while ($current) {
        $target = $null
        try { $target = [System.IO.Directory]::ResolveLinkTarget($current, $true) } catch { $target = $null }
        if ($null -ne $target) {
            $real = $target.FullName
            for ($index = $tail.Count - 1; $index -ge 0; $index--) { $real = Join-Path $real $tail[$index] }
            return [System.IO.Path]::GetFullPath($real)
        }
        $parent = [System.IO.Path]::GetDirectoryName($current)
        if ([string]::IsNullOrEmpty($parent)) { break }
        $tail.Add([System.IO.Path]::GetFileName($current))
        $current = $parent
    }
    return $full
}

$nullDevice = if ($IsWindows) { 'NUL' } else { '/dev/null' }

# Options placed before every Git subcommand: observe only, and run nothing a repository configures.
$hardening = @(
    '--no-optional-locks',
    '-c', 'core.fsmonitor=false',
    '-c', "core.hooksPath=$nullDevice",
    '-c', 'gc.auto=0',
    '-c', 'maintenance.auto=false',
    '-c', 'fetch.recurseSubmodules=false',
    '-c', 'protocol.ext.allow=never',
    '-c', 'core.pager=cat'
)

function Invoke-Git {
    param(
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string[]]$Arguments,
        [string[]]$ExtraConfig = @(),
        [int]$TimeoutSeconds = 20
    )
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new('git')
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    # Never wait on a prompt: an unanswered one would hang session start. The user's own ssh command
    # and credential helpers are left alone; a transport that still insists on asking hits the timeout.
    $startInfo.Environment['GIT_TERMINAL_PROMPT'] = '0'
    $startInfo.Environment['GCM_INTERACTIVE'] = 'never'
    $startInfo.Environment['LC_ALL'] = 'C'
    # A partial clone must not quietly download missing objects into the checkout while being observed.
    $startInfo.Environment['GIT_NO_LAZY_FETCH'] = '1'
    # Transports: an explicit allowlist. GIT_ALLOW_PROTOCOL takes precedence over every protocol.*
    # setting, so an inherited value such as "ext" would otherwise re-enable helpers that run a
    # command named by the URL. A stricter list set by the user is kept (intersection).
    $allowedTransports = @('https', 'http', 'ssh', 'git', 'file')
    $inheritedTransports = [Environment]::GetEnvironmentVariable('GIT_ALLOW_PROTOCOL')
    # Present-but-empty means "allow nothing" to Git, so only a missing variable leaves the list whole.
    if ($null -ne $inheritedTransports) {
        $allowedTransports = @($allowedTransports | Where-Object { $_ -cin @($inheritedTransports -split ':') })
    }
    # An empty intersection is passed as ":" - a list holding no protocol name at all, so no
    # transport and no remote helper can match it.
    $startInfo.Environment['GIT_ALLOW_PROTOCOL'] = if ($allowedTransports.Count -gt 0) { $allowedTransports -join ':' } else { ':' }
    # The working directory alone must decide which repository a command acts on. A caller that runs
    # inside a hook, or exports GIT_DIR, would otherwise redirect even `git init` and `git fetch`
    # away from the throwaway folder. This is Git's own list (`git rev-parse --local-env-vars`).
    foreach ($name in @('GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_CONFIG', 'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT', 'GIT_OBJECT_DIRECTORY', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_IMPLICIT_WORK_TREE', 'GIT_GRAFT_FILE', 'GIT_INDEX_FILE', 'GIT_NO_REPLACE_OBJECTS', 'GIT_REPLACE_REF_BASE', 'GIT_PREFIX', 'GIT_SHALLOW_FILE', 'GIT_COMMON_DIR', 'GIT_NAMESPACE')) {
        [void]$startInfo.Environment.Remove($name)
    }
    foreach ($option in $hardening) { $startInfo.ArgumentList.Add($option) }
    foreach ($pair in $ExtraConfig) { $startInfo.ArgumentList.Add('-c'); $startInfo.ArgumentList.Add($pair) }
    foreach ($argument in $Arguments) { $startInfo.ArgumentList.Add($argument) }
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
    } catch {
        return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = 'git-not-startable'; TimedOut = $false }
    }
    $process.StandardInput.Close()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    # One deadline covers the process and both pipes: a descendant holding a pipe open after Git
    # itself exits must not keep the caller waiting.
    $deadline = [System.Diagnostics.Stopwatch]::StartNew()
    $budget = $TimeoutSeconds * 1000
    $exited = $process.WaitForExit($budget)
    $remaining = [Math]::Max(0, $budget - [int]$deadline.ElapsedMilliseconds)
    $drained = $exited -and [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($stdout, $stderr), $remaining)
    if (-not $drained) {
        try { $process.Kill($true) } catch { }
        return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = 'timeout'; TimedOut = $true }
    }
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout.Result.TrimEnd("`r", "`n"); Error = $stderr.Result.Trim(); TimedOut = $false }
}

if (-not (Test-Path -LiteralPath $SkillRoot -PathType Container)) {
    [Console]::Error.WriteLine('UPDATE_CHECK_FAILED code=skill-root-missing')
    exit 1
}

$realSkillRoot = Resolve-RealDirectory -Path $SkillRoot
$result.skill_root = $realSkillRoot

$copyAdvice = 'This skill folder is a plain copy, not the Gatecraft git checkout, so it never updates on its own. See INSTALL.md: replace the copy with a junction to a clone of the repository.'
$unreachable = 'The comparison was not made; the checkout may or may not be current.'

if (-not (Test-Path -LiteralPath (Join-Path $realSkillRoot 'SKILL.md') -PathType Leaf)) {
    Write-Result -Status 'not-a-checkout' -Detail 'No SKILL.md in the skill folder.'
}

$top = Invoke-Git -WorkingDirectory $realSkillRoot -Arguments @('rev-parse', '--show-toplevel')
if ($top.Error -eq 'git-not-startable') { Write-Result -Status 'git-missing' -Detail 'git is not available on PATH.' }
if ($top.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($top.Output)) { Write-Result -Status 'not-a-checkout' -Detail $copyAdvice }
$repositoryRoot = [System.IO.Path]::GetFullPath($top.Output)

# A copy vendored into some other repository (for example a project-scoped .claude/skills/gatecraft)
# sits inside a git work tree too. Comparing that project with its own upstream would say nothing
# about Gatecraft, so only the canonical layout - the skill tracked at <repository>/gatecraft - counts.
$tracked = Invoke-Git -WorkingDirectory $realSkillRoot -Arguments @('ls-files', '--full-name', '--', 'SKILL.md')
if ($tracked.ExitCode -ne 0 -or $tracked.Output -cne 'gatecraft/SKILL.md') { Write-Result -Status 'not-a-checkout' -Detail $copyAdvice }
$result.repository_root = $repositoryRoot

$head = Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('rev-parse', '--verify', '--quiet', 'HEAD^{commit}')
if ($head.ExitCode -ne 0 -or $head.Output -notmatch '^[0-9a-f]{40,64}$') { Write-Result -Status 'no-upstream' -Detail 'The checkout has no commit yet.' }
$localOid = $head.Output
$result.local_commit = $localOid

$upstream = Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{upstream}')
if ($upstream.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($upstream.Output)) {
    Write-Result -Status 'no-upstream' -Detail 'The current branch (or a detached HEAD) tracks no upstream branch, so there is nothing to compare against.'
}
$result.upstream = $upstream.Output

$branchName = (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('rev-parse', '--abbrev-ref', 'HEAD')).Output
$remoteName = (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('config', '--get', "branch.$branchName.remote")).Output
$mergeRef = (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('config', '--get', "branch.$branchName.merge")).Output
$remoteUrl = if ([string]::IsNullOrWhiteSpace($remoteName) -or $remoteName -eq '.') { '' } else { (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('config', '--get', "remote.$remoteName.url")).Output }
if ([string]::IsNullOrWhiteSpace($remoteUrl) -or $mergeRef -cnotmatch '^refs/heads/[^\s~^:?*\[\\]+$' -or $remoteUrl.StartsWith('-') -or $remoteUrl -match '[\r\n]') {
    Write-Result -Status 'no-upstream' -Detail 'The upstream of the current branch is not a branch on a remote with a usable URL.'
}
# A relative local path is relative to the checkout, and the download runs somewhere else.
if (-not [System.IO.Path]::IsPathRooted($remoteUrl) -and $remoteUrl -notmatch '^[A-Za-z][A-Za-z0-9+.-]*:' -and (Test-Path -LiteralPath (Join-Path $repositoryRoot $remoteUrl))) {
    $remoteUrl = [System.IO.Path]::GetFullPath((Join-Path $repositoryRoot $remoteUrl))
}

$commonDir = Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('rev-parse', '--path-format=absolute', '--git-common-dir')
if ($commonDir.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($commonDir.Output)) { Write-Result -Status 'fetch-failed' -Detail "Could not locate the checkout's object store. $unreachable" }
$objects = Join-Path ([System.IO.Path]::GetFullPath($commonDir.Output)) 'objects'

# Deliberately no `git status` here. Comparing the working tree is the one query that can run what a
# checkout configures (clean/process filters, also inside submodules) or trigger a lazy fetch in a
# partial clone, and it is not needed: `git pull --ff-only` itself refuses to overwrite local changes.

# Download the upstream branch into a throwaway bare repository that borrows the checkout's objects.
$scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('gatecraft-update-check-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $scratch)
try {
    $init = Invoke-Git -WorkingDirectory $scratch -Arguments @('init', '--quiet', '--bare', '.')
    if ($init.ExitCode -ne 0) { Write-Result -Status 'fetch-failed' -Detail "Could not prepare a temporary repository. $unreachable" }
    # Borrowing the checkout's objects keeps the download small, but a shallow checkout would make the
    # remote skip history this side does not really have: in that case download everything instead.
    $shallow = (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('rev-parse', '--is-shallow-repository')).Output -cne 'false'
    if (-not $shallow) {
        [System.IO.File]::WriteAllText((Join-Path $scratch 'objects/info/alternates'), (($objects -replace '\\', '/') + "`n"), [System.Text.UTF8Encoding]::new($false))
    }

    $fetch = Invoke-Git -WorkingDirectory $scratch -Arguments @('fetch', '--quiet', '--no-tags', '--no-recurse-submodules', '--refmap=', '--end-of-options', $remoteUrl, $mergeRef) -TimeoutSeconds $FetchTimeoutSeconds
    if ($fetch.ExitCode -ne 0) {
        $reason = if ($fetch.TimedOut) { "The remote did not answer within $FetchTimeoutSeconds seconds." } else { 'The upstream branch could not be downloaded (offline, remote unreachable, branch deleted, or credentials needed).' }
        Write-Result -Status 'fetch-failed' -Detail "$reason $unreachable"
    }
    $fetched = Invoke-Git -WorkingDirectory $scratch -Arguments @('rev-parse', '--verify', '--quiet', 'FETCH_HEAD^{commit}')
    if ($fetched.ExitCode -ne 0 -or $fetched.Output -notmatch '^[0-9a-f]{40,64}$') { Write-Result -Status 'fetch-failed' -Detail "The download left no commit to compare against. $unreachable" }
    $upstreamOid = $fetched.Output
    $result.upstream_commit = $upstreamOid

    # The checkout's own commit has to be readable next to the upstream's. It is not when a shallow
    # checkout sits on a commit the upstream does not contain.
    $known = Invoke-Git -WorkingDirectory $scratch -Arguments @('rev-parse', '--verify', '--quiet', "$localOid^{commit}")
    if ($known.ExitCode -ne 0) {
        Write-Result -Status 'incomplete-history' -Detail 'This is a shallow clone on a commit its upstream does not contain, so the two cannot be compared. The check cannot tell whether the checkout is current.'
    }

    # Without a common ancestor the two-way count means nothing (unrelated histories, or a shallow
    # checkout whose cut-off history the upstream does not contain): say so instead of "diverged".
    $base = Invoke-Git -WorkingDirectory $scratch -Arguments @('merge-base', $localOid, $upstreamOid)
    if ($base.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($base.Output)) {
        Write-Result -Status 'incomplete-history' -Detail 'The checkout and its upstream share no history that can be read here (unrelated histories, or a shallow clone). The check cannot tell whether the checkout is current.'
    }

    $counts = Invoke-Git -WorkingDirectory $scratch -Arguments @('rev-list', '--left-right', '--count', "$localOid...$upstreamOid")
    if ($counts.ExitCode -ne 0 -or $counts.Output -notmatch '^(\d+)\s+(\d+)$') {
        Write-Result -Status 'incomplete-history' -Detail 'The history between the checkout and its upstream could not be walked (a shallow clone). The check cannot tell whether the checkout is current.'
    }
    $ahead = [int]$Matches[1]
    $behind = [int]$Matches[2]
    $result.ahead = $ahead
    $result.behind = $behind

    if ($behind -gt 0) {
        $log = Invoke-Git -WorkingDirectory $scratch -Arguments @('log', '--max-count=20', '--format=%h %s', "$localOid..$upstreamOid")
        if ($log.ExitCode -eq 0 -and $log.Output) { $result.commits = @($log.Output -split "`r?`n") }

        # Dated headline entries the upstream changelog has and this checkout does not.
        $diff = Invoke-Git -WorkingDirectory $scratch -Arguments @('diff', '--no-color', '--no-ext-diff', '--no-textconv', '--unified=0', "$localOid...$upstreamOid", '--', 'gatecraft/references/changelog.md')
        if ($diff.ExitCode -eq 0 -and $diff.Output) {
            $dates = [System.Collections.Generic.List[string]]::new()
            foreach ($line in ($diff.Output -split "`r?`n")) {
                if ($line -cmatch '^\+- \*\*(\d{4}-\d{2}-\d{2})\*\*' -and -not $dates.Contains($Matches[1])) { $dates.Add($Matches[1]) }
            }
            $result.changelog_entries = @($dates)
        }
    }
} finally {
    Remove-Scratch
}

if ($behind -gt 0 -and $ahead -gt 0) {
    Write-Result -Status 'diverged' -Detail 'The checkout has local commits and is also missing upstream commits; a fast-forward is not possible. Decide how to reconcile before updating.'
}
if ($behind -gt 0) {
    # The command is meant to be pasted into PowerShell or a POSIX shell, where single quotes are
    # literal (not cmd.exe). A path that itself contains one is not offered as a ready-made command.
    # PowerShell also treats the typographic quotes U+2018..U+201B as single-quote delimiters.
    if ($repositoryRoot -match "['‘’‚‛\r\n]") {
        Write-Result -Status 'behind' -Detail 'The checkout path contains a quote or line break, so no ready-made command is offered: run a fast-forward-only pull in repository_root yourself, between sessions.'
    }
    $result.update_command = "git -C '$repositoryRoot' pull --ff-only"
    $result.update_command_shell = 'powershell-or-posix'
    Write-Result -Status 'behind' -Detail 'Run update_command in PowerShell or a POSIX shell (not cmd.exe), between sessions; a running session keeps the skill text it already loaded. Local changes in the checkout were not examined: a fast-forward-only pull normally stops by itself if they are in the way (not when Git is configured to autostash).'
}
if ($ahead -gt 0) { Write-Result -Status 'ahead' -Detail 'The checkout has local commits its upstream does not have; nothing to download.' }
Write-Result -Status 'up-to-date' -Detail $null
