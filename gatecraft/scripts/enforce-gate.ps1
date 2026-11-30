Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Gatecraft.Protocol.psm1') -Force

function Write-EnforceGateUsage {
    [Console]::Out.WriteLine(@'
Usage:
  enforce-gate.ps1 check-merge --repository-root <absolute-path> (--bead-id <id> | --receipt-file <path>) --artifact-sha <64-hex-uppercase> [--low-risk-no-review-required]
  enforce-gate.ps1 check-close --repository-root <absolute-path> (--bead-id <id> | --receipt-file <path>)
  enforce-gate.ps1 check-push --repository-root <absolute-path> --target <branch-name>

Blocking precondition gate for gatecraft's own critical invariants (gatecraft-i4j):
this exists so a merge/close/push cannot proceed just because an orchestrator
session forgot or misremembered a prose rule -- each check fails with a
non-zero exit and a code naming exactly which artifact is missing, rather than
silently letting the action through.

check-merge requires: the local cooperative guard (scripts/guard.ps1) is
currently held by a LIVE process (matched by PID + canonical process start
against <git-common-dir>/gatecraft-local-guard-v1/holder.json); a valid
VERIFY_PHASE phase=baseline result=observed receipt line exists for the bead;
and, by DEFAULT, a REVIEW_PASS line bound to the exact --artifact-sha. Review
is required unless the caller explicitly opts out with
--low-risk-no-review-required (deliberately long and hard to pass by accident
-- review round 1 finding, codex/lavoro: an opt-in `--require-review` flag
left the safe behavior dependent on the caller remembering to add it on every
sensitive-path call, the exact prose-discipline failure mode this bead exists
to close). This check is deliberately lighter than scripts/guard.ps1 itself:
it is a read-only informational precondition, not a lifecycle mutation, so it
does not pin native process handles the way guard.ps1 does -- a lock released
a moment after this check runs is a real (if narrow) gap the same class as
any TOCTOU check, accepted here because the alternative (no check at all) is
strictly worse.

check-close requires the full verification/v2 chain (baseline, integration/
premerge, optional review, postmerge VERIFIED) to validate with zero issues,
reusing Test-GatecraftVerificationChain from Gatecraft.Protocol.psm1 rather
than reimplementing its grammar/ordering rules. When a bead contains multiple
retry attempts (multiple baselines), check-close selects the last attempt by
default to evaluate. --baseline-id <id> can be provided to assert the exact
receipt_id of the last baseline; if provided and it does not match the actual
last baseline, the check fails closed. Unresolved or malformed blocks from the
selected attempt still block closure, preventing omission of unresolved blocks.

check-push requires an explicit push-policy file at
<repository-root>/.beads/gatecraft-push-policy.json (protocol
gatecraft-push-policy/v1). mode=manual-only always fails closed (matches
"never auto-push" -- an automated push is never authorized under that
policy, no matter the target). mode=branch-only requires --target to exactly
match the configured authorized_branch.

--receipt-file is test-only wiring, gated behind
GATECRAFT_ENFORCE_GATE_TEST_CONTROLS=1 the same way scripts/guard.ps1 gates
its own test-only surfaces (review round 2 finding, codex/lavoro: an
ungated --receipt-file let any caller substitute a fabricated file for real
bd state, defeating the whole mechanism's anti-forgery purpose). Without
that variable set to exactly '1' it fails closed with
argument-receipt-file-test-only regardless of what path is given. When
enabled, it reads receipt lines from a plain UTF-8 file (one candidate line
per line) instead of fetching bd comments, so Test-EnforceGate.ps1 can
exercise this script deterministically without a live bd database.
Production callers never set that variable and always pass --bead-id.
'@)
}

function Complete-EnforceGate {
    param([Parameter(Mandatory)][string] $Code, [string] $Detail = '')
    $exitCode = 65
    if ($Code -ceq 'ok') { $exitCode = 0 }
    elseif ($Code -match '^argument-') { $exitCode = 64 }
    elseif ($Code -match '^lock-') { $exitCode = 73 }
    elseif ($Code -match '^baseline-') { $exitCode = 74 }
    elseif ($Code -match '^review-') { $exitCode = 75 }
    elseif ($Code -match '^verification-') { $exitCode = 76 }
    elseif ($Code -match '^push-') { $exitCode = 77 }

    if ($exitCode -eq 0) {
        $passLine = 'ENFORCE_GATE_PASSED code=ok'
        if ($Detail) { $passLine += " detail=`"$($Detail -replace '"', '\"')`"" }
        [Console]::Out.WriteLine($passLine)
        exit 0
    }
    $line = "ENFORCE_GATE_FAILED code=$Code"
    if ($Detail) { $line += " detail=`"$($Detail -replace '"', '\"')`"" }
    [Console]::Error.WriteLine($line)
    exit $exitCode
}

function Get-GitCommonDirectory {
    param([Parameter(Mandatory)][string] $RepositoryRoot)
    $output = & git -C $RepositoryRoot rev-parse --git-common-dir 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$output)) {
        return [pscustomobject]@{ Ok = $false; Code = 'lock-repository-invalid'; Detail = "'$RepositoryRoot' is not inside a git repository (git rev-parse --git-common-dir failed)."; Value = $null }
    }
    $common = [string]$output
    if (-not [IO.Path]::IsPathRooted($common)) { $common = Join-Path $RepositoryRoot $common }
    return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = ''; Value = [IO.Path]::GetFullPath($common) }
}

function Get-CanonicalProcessStart {
    param([Parameter(Mandatory)][Diagnostics.Process] $Process)
    return $Process.StartTime.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", [Globalization.CultureInfo]::InvariantCulture)
}

function Get-CanonicalProcessStartForCurrentProcess {
    return Get-CanonicalProcessStart -Process ([Diagnostics.Process]::GetCurrentProcess())
}

function Test-LocalGuardHeldByLiveProcess {
    param([Parameter(Mandatory)][string] $GitCommonDir)
    $holderPath = Join-Path (Join-Path $GitCommonDir 'gatecraft-local-guard-v1') 'holder.json'
    if (-not (Test-Path -LiteralPath $holderPath -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Code = 'lock-not-held'; Detail = "No holder record at $holderPath. Acquire the local guard (scripts/guard.ps1 acquire) before merging." }
    }
    # System.Text.Json, deliberately not PowerShell's ConvertFrom-Json:
    # ConvertFrom-Json auto-coerces an ISO-8601-shaped string value into
    # [DateTime], silently truncating process_start's fractional-second
    # precision and reformatting it -- guard.ps1's own Read-LockRecord avoids
    # exactly this by parsing holder.json the same low-level way.
    try { $document = [Text.Json.JsonDocument]::Parse([IO.File]::ReadAllText($holderPath)) }
    catch { return [pscustomobject]@{ Ok = $false; Code = 'lock-record-unreadable'; Detail = "Holder record at $holderPath is not valid JSON." } }
    try {
        $root = $document.RootElement
        $pidElement = [Text.Json.JsonElement]::new()
        $startElement = [Text.Json.JsonElement]::new()
        if ($root.ValueKind -ne [Text.Json.JsonValueKind]::Object -or
            -not $root.TryGetProperty('pid', [ref] $pidElement) -or $pidElement.ValueKind -ne [Text.Json.JsonValueKind]::Number -or
            -not $root.TryGetProperty('process_start', [ref] $startElement) -or $startElement.ValueKind -ne [Text.Json.JsonValueKind]::String) {
            return [pscustomobject]@{ Ok = $false; Code = 'lock-record-unreadable'; Detail = "Holder record at $holderPath is missing a numeric 'pid' or a string 'process_start'." }
        }
        $holderPid = 0
        if (-not $pidElement.TryGetInt32([ref] $holderPid) -or $holderPid -le 0) {
            return [pscustomobject]@{ Ok = $false; Code = 'lock-record-unreadable'; Detail = "Holder record at $holderPath has an invalid pid." }
        }
        $holderStart = $startElement.GetString()
        if ($holderStart -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z$') {
            return [pscustomobject]@{ Ok = $false; Code = 'lock-record-unreadable'; Detail = "Holder record at $holderPath has a non-canonical process_start." }
        }
        try { $holderProcess = [Diagnostics.Process]::GetProcessById($holderPid) }
        catch [ArgumentException] {
            return [pscustomobject]@{ Ok = $false; Code = 'lock-holder-process-dead'; Detail = "Holder pid=$holderPid is not live. Attended stale-lock recovery is required." }
        }
        try { $expectedStart = Get-CanonicalProcessStart -Process $holderProcess }
        catch {
            return [pscustomobject]@{ Ok = $false; Code = 'lock-holder-process-unreadable'; Detail = "Holder pid=$holderPid is live but its start time could not be read." }
        }
        finally { if ($null -ne $holderProcess) { $holderProcess.Dispose() } }
        if ($holderStart -cne $expectedStart) {
            return [pscustomobject]@{ Ok = $false; Code = 'lock-holder-process-mismatch'; Detail = "Holder process_start=$holderStart does not match live pid=$holderPid start ($expectedStart). Attended stale-lock recovery is required." }
        }
        return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = '' }
    }
    finally { $document.Dispose() }
}

function Get-BeadReceiptLines {
    # `--directory` is bd's own `-C`-equivalent (review round 1 finding,
    # codex/lavoro): without it, `bd comments` resolved its database from
    # THIS PROCESS's current working directory, not the declared
    # --repository-root, so a caller invoking enforce-gate.ps1 from anywhere
    # else could silently read the wrong bd database or fail outright.
    param([Parameter(Mandatory)][string] $BeadId, [Parameter(Mandatory)][string] $RepositoryRoot)
    $json = & bd comments $BeadId --json --directory $RepositoryRoot 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$json)) {
        return [pscustomobject]@{ Ok = $false; Code = 'verification-bead-unreadable'; Detail = "'bd comments $BeadId --json --directory $RepositoryRoot' failed or returned nothing."; Value = @() }
    }
    try { $comments = $json | ConvertFrom-Json }
    catch { return [pscustomobject]@{ Ok = $false; Code = 'verification-bead-unreadable'; Detail = "'bd comments $BeadId --json' output is not valid JSON."; Value = @() } }
    $lines = [Collections.Generic.List[string]]::new()

    $sortedComments = @($comments) | Sort-Object -Property @(
        @{ Expression = 'created_at'; Ascending = $true },
        @{ Expression = 'id'; Ascending = $true }
    )

    foreach ($comment in $sortedComments) {
        if ($null -eq $comment.text) { continue }
        foreach ($rawLine in ([string]$comment.text -split "`n")) {
            $trimmed = $rawLine.TrimEnd("`r")
            # Only prefixes supported by Gatecraft.Protocol are receipts.
            # A broad uppercase-token filter also captured ordinary historical
            # comments such as "AUDIT ..." and made an otherwise valid bead
            # permanently impossible to close.
            if (Test-GatecraftReceiptCandidateLine -Line $trimmed) {
                $lines.Add($trimmed)
            }
        }
    }
    return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = ''; Value = $lines.ToArray() }
}

function Test-GatecraftReceiptCandidateLine {
    param([AllowEmptyString()][string] $Line)
    # The attestation prefixes are ordinary English words in a way the legacy
    # prefixes are not: "ATTEST completed inventory review" is a plausible bd
    # comment, and discovering it as a receipt can block an unrelated bead
    # (review round 1 finding 2, codex/lavoro -- the same regression class commit
    # 714947e closed for "AUDIT ..."). They are therefore recognised only when
    # the protocol token itself follows. The legacy prefixes deliberately keep
    # their looser rule here: narrowing them changes how already-recorded chains
    # are discovered, which is a separate decision carrying its own risk.
    if ($Line -match '^(?:VERIFY_PHASE|VERIFIED|RECOVERY|REVIEW_PASS|REVIEW_BLOCK|REVIEW_INCONCLUSIVE|REVIEW_CLARIFY)\s') { return $true }
    return $Line -match '^(?:ATTEST_REPLAY|ATTEST_OPEN|ATTEST)\s+protocol=attestation/v1(?:\s|$)'
}

function Get-ReceiptLinesForCheck {
    param([string] $BeadId, [string] $ReceiptFile, [string] $RepositoryRoot)
    if ($ReceiptFile) {
        # Test-only surface, gated the same way guard.ps1 gates its own
        # test-only knobs (review round 2 finding, codex/lavoro): without this,
        # any production caller could pass a fabricated file instead of
        # --bead-id and satisfy check-merge/check-close against content that
        # was never actually recorded on the real bead -- a bypass of the
        # entire mechanism's anti-forgery purpose, not just a convenience.
        if ([Environment]::GetEnvironmentVariable('GATECRAFT_ENFORCE_GATE_TEST_CONTROLS', [EnvironmentVariableTarget]::Process) -cne '1') {
            return [pscustomobject]@{ Ok = $false; Code = 'argument-receipt-file-test-only'; Detail = '--receipt-file requires GATECRAFT_ENFORCE_GATE_TEST_CONTROLS=1; production callers must pass --bead-id and read real bd state.'; Value = @() }
        }
        if (-not (Test-Path -LiteralPath $ReceiptFile -PathType Leaf)) {
            return [pscustomobject]@{ Ok = $false; Code = 'argument-receipt-file-missing'; Detail = "--receipt-file '$ReceiptFile' does not exist."; Value = @() }
        }
        $lines = @(Get-Content -LiteralPath $ReceiptFile)
        return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = ''; Value = $lines }
    }
    return Get-BeadReceiptLines -BeadId $BeadId -RepositoryRoot $RepositoryRoot
}

function Invoke-CheckMerge {
    # Review is required by DEFAULT (review round 1 finding, codex/lavoro): an
    # opt-in `--require-review` flag left the safe behavior dependent on the
    # caller remembering to add it, exactly the prose-discipline failure mode
    # this whole bead exists to close. `-LowRiskNoReviewRequired` is the only
    # way to skip it -- a long, deliberately hard-to-pass-by-accident name, so
    # skipping review is something a caller must consciously choose to type,
    # never the silent default of omitting a flag.
    param([string] $RepositoryRoot, [string] $BeadId, [string] $ReceiptFile, [switch] $LowRiskNoReviewRequired, [string] $ArtifactSha)

    if (-not $BeadId -and -not $ReceiptFile) { return [pscustomobject]@{ Ok = $false; Code = 'argument-bead-id-or-receipt-file-required'; Detail = 'Pass --bead-id <id> (or, under test controls only, --receipt-file <path>).' } }
    if (-not $LowRiskNoReviewRequired -and -not $ArtifactSha) { return [pscustomobject]@{ Ok = $false; Code = 'argument-artifact-sha-required'; Detail = 'Review is required by default; pass --artifact-sha to bind it to the exact merge candidate, or explicitly opt out with --low-risk-no-review-required.' } }
    if ($ArtifactSha -and $ArtifactSha -cnotmatch '^[0-9A-F]{64}$') { return [pscustomobject]@{ Ok = $false; Code = 'argument-artifact-sha-malformed'; Detail = '--artifact-sha must be exactly 64 uppercase hexadecimal characters.' } }

    $commonResult = Get-GitCommonDirectory -RepositoryRoot $RepositoryRoot
    if (-not $commonResult.Ok) { return $commonResult }
    $lockResult = Test-LocalGuardHeldByLiveProcess -GitCommonDir $commonResult.Value
    if (-not $lockResult.Ok) { return $lockResult }

    $linesResult = Get-ReceiptLinesForCheck -BeadId $BeadId -ReceiptFile $ReceiptFile -RepositoryRoot $RepositoryRoot
    if (-not $linesResult.Ok) { return $linesResult }

    $baselineFound = $false
    $reviewPassFound = $false
    $identityPattern = '^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,127}$'
    foreach ($line in $linesResult.Value) {
        $parsed = ConvertFrom-GatecraftReceiptLine -Line $line
        if (-not $parsed.IsValid) { continue }
        if ($parsed.Type -ceq 'VERIFY_PHASE' -and $parsed.Fields['phase'] -ceq 'baseline' -and $parsed.Fields['result'] -ceq 'observed') { $baselineFound = $true }
        if ($LowRiskNoReviewRequired -or $parsed.Type -cne 'REVIEW_PASS' -or $parsed.Fields['artifact_sha'] -cne $ArtifactSha) { continue }
        # A REVIEW_PASS candidate must pass the SAME semantic checks
        # Test-GatecraftVerificationChain applies to every receipt (review
        # round 2 finding, codex/lavoro): ConvertFrom-GatecraftReceiptLine only
        # validates grammar and field presence, so a structurally well-formed
        # but forged line -- wrong protocol, garbage timestamp -- otherwise
        # parsed as IsValid=true and satisfied this check on artifact_sha
        # equality alone.
        if ($parsed.Fields['protocol'] -cne 'verification/v2') { continue }
        if (-not (Test-GatecraftIso8601 -Value $parsed.Fields['reviewed_at'])) { continue }
        if ($parsed.Fields['reviewer'] -notmatch $identityPattern -or $parsed.Fields['source_id'] -notmatch $identityPattern -or $parsed.Fields['review_id'] -notmatch $identityPattern) { continue }
        $reviewPassFound = $true
    }
    if (-not $baselineFound) {
        return [pscustomobject]@{ Ok = $false; Code = 'baseline-missing'; Detail = "No valid 'VERIFY_PHASE ... phase=baseline result=observed' receipt line found." }
    }
    if (-not $LowRiskNoReviewRequired -and -not $reviewPassFound) {
        return [pscustomobject]@{ Ok = $false; Code = 'review-missing-for-artifact'; Detail = "No 'REVIEW_PASS' receipt line bound to artifact_sha=$ArtifactSha found." }
    }
    return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = '' }
}

function Invoke-CheckCloseAttestation {
    # The light path is EARNED, not declared: enforce-gate measures the
    # repository itself. A bead whose work actually landed -- HEAD moved off the
    # attested base_commit, or a dirty tree -- cannot use it, so there is no flag
    # a caller can forget (or remember) that would let real code past review.
    # This is deliberately stronger than check-merge's --low-risk-no-review-required,
    # whose opt-in ancestor was rejected in review round 1 (codex/lavoro,
    # gatecraft-i4j) precisely for leaving safety to the memory of the caller.
    #
    # Residual gap, named rather than hidden: an author who COMMITS the change
    # first and then attests against the new HEAD still satisfies this
    # measurement. What stands against that is the independent replayer plus the
    # convention that every commit names its bead. This check does not close it.
    param([string] $RepositoryRoot, [string] $BeadId, [string[]] $Lines)

    $chain = Test-GatecraftAttestationChain -Receipt $Lines
    if ($chain.Decision -cne 'pass') {
        $codes = @($chain.Reasons) -join ', '
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-chain-invalid'; Detail = "Attestation validation found $(@($chain.Errors).Count) issue(s): $codes" }
    }

    $attest = @($chain.Receipts | Where-Object { $_.Type -ceq 'ATTEST' })[0]
    $baseCommit = Get-GatecraftField -Receipt $attest -Name 'base_commit'

    $head = & git -C $RepositoryRoot rev-parse HEAD 2>$null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-repository-unreadable'; Detail = "Could not resolve HEAD in $RepositoryRoot." }
    }
    $head = "$head".Trim()
    if ($head -cne $baseCommit) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-repository-changed'; Detail = "HEAD is $head but the attestation declares base_commit=$baseCommit. A bead whose work landed in the repository must close through verification/v2." }
    }


    # Closes the commit-first bypass named in review round 1 finding 1 and
    # narrowed again in round 2 finding 1 (codex/lavoro). Three conditions,
    # because the first two alone were each defeatable:
    #   - the upstream must be a real remote-tracking ref. A branch can be
    #     configured to track ITSELF (branch.<name>.remote=.), which made
    #     merge-base --is-ancestor trivially true against a ref the attester
    #     controls;
    #   - HEAD must be contained in it, so nothing sits unpublished locally;
    #   - and no commit reachable from HEAD may name the bead, so pushing the
    #     work first (the remaining round-1 escape) no longer launders it.
    # What is left is not a shortcut but deliberate falsification: publishing
    # the change AND omitting its bead id from the commit message.
    $upstreamRef = & git -C $RepositoryRoot rev-parse --symbolic-full-name '@{u}' 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace("$upstreamRef")) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-upstream-missing'; Detail = 'The current branch has no upstream, so enforce-gate cannot establish that nothing was added locally. A no-artifact bead closes only on a tracked branch.' }
    }
    $upstreamRef = "$upstreamRef".Trim()
    if ($upstreamRef -notmatch '^refs/remotes/.') {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-upstream-not-remote'; Detail = "The upstream $upstreamRef is not a remote-tracking ref, so it proves nothing about what was published: a branch tracking itself is a ref the attester controls." }
    }
    # The anchor pinned when the bead was claimed is what lets this gate speak
    # about the WINDOW rather than only the endpoint. Review round 5
    # (codex/lavoro) reached the light path with an ordinary unlabelled commit:
    # every other condition looks at close time, and close-time state cannot
    # tell "added nothing" apart from "added something nobody labelled". This
    # repository proves the failure is not adversarial -- main carries five
    # commits with no bead id, which is why gatecraft-m54.6 exists.
    $open = @($chain.Receipts | Where-Object { $_.Type -ceq 'ATTEST_OPEN' })[0]
    $openBead = Get-GatecraftField -Receipt $open -Name 'bead'
    $anchor = Get-GatecraftField -Receipt $open -Name 'anchor_commit'
    if ($BeadId -and $BeadId -cne $openBead) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-bead-mismatch'; Detail = "The chain was opened for $openBead but this close is for $BeadId." }
    }
    & git -C $RepositoryRoot cat-file -e "$anchor^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-anchor-unreachable'; Detail = "The anchor commit $anchor is not present in this repository, so the window this bead spans cannot be established." }
    }
    & git -C $RepositoryRoot merge-base --is-ancestor $anchor HEAD 2>$null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-anchor-not-ancestor'; Detail = "The anchor commit $anchor is not an ancestor of HEAD, so it does not describe the history this close is claiming about." }
    }
    # Every commit that landed while this bead was open must name SOME bead of
    # this project. Other beads' work is therefore fine; an unlabelled commit is
    # not, and it blocks the light path until somebody accounts for it.
    # A bead id with no project prefix leaves nothing to attribute commits by.
    # Deriving "id-" from it would silently treat every commit in the window as
    # unlabelled, which looks like a strict check and is really an accident
    # (review round 6, codex/lavoro). Refuse explicitly instead.
    if ($openBead -cnotmatch '-') {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-bead-prefix-underivable'; Detail = "No project prefix can be derived from bead id $openBead, so commits in the window cannot be attributed and this close cannot be decided." }
    }
    $beadPrefix = ($openBead -split '-', 2)[0] + '-'
    $labelPattern = '(?<![A-Za-z0-9._-])' + [regex]::Escape($beadPrefix) + '[A-Za-z0-9][A-Za-z0-9._-]*'
    $window = & git -C $RepositoryRoot log --format=%H%x1f%B%x1e "$anchor..HEAD" 2>$null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-anchor-unreachable'; Detail = "Could not read the commit window $anchor..HEAD." }
    }
    foreach ($record in (($window -join "`n") -split "`u{1e}")) {
        $parts = $record -split "`u{1f}", 2
        if ($parts.Count -ne 2) { continue }
        if ($parts[1] -notmatch $labelPattern) {
            return [pscustomobject]@{ Ok = $false; Code = 'attestation-unlabelled-commit'; Detail = "Commit $($parts[0].Trim()) landed while $openBead was open and names no $beadPrefix bead. A no-artifact close cannot be decided while unattributed work sits in its window." }
        }
    }

    # Ask the REMOTE, not the local cache. refs/remotes/... is an ordinary local
    # ref that git update-ref rewrites without contacting anything, and review
    # round 3 (codex/lavoro) measured exactly that: advancing the tracking ref
    # to an unpushed commit made the previous containment check return ok. The
    # only thing that establishes what was published is the remote itself.
    # This is fail-closed by design: if the remote cannot be reached or its tip
    # is not present locally, the close is refused rather than decided on a
    # cache the attester can rewrite.
    $localBranch = ("$(& git -C $RepositoryRoot rev-parse --abbrev-ref HEAD 2>$null)").Trim()
    $remoteName = ("$(& git -C $RepositoryRoot config --get "branch.$localBranch.remote" 2>$null)").Trim()
    $mergeRef = ("$(& git -C $RepositoryRoot config --get "branch.$localBranch.merge" 2>$null)").Trim()
    $remoteUrl = ("$(& git -C $RepositoryRoot remote get-url $remoteName 2>$null)").Trim()
    if (-not $remoteName -or -not $mergeRef) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-upstream-missing'; Detail = "Branch $localBranch has no resolvable remote and merge ref, so what it published cannot be established." }
    }
    $lsRemote = & git -C $RepositoryRoot ls-remote --exit-code $remoteName $mergeRef 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($lsRemote -join "`n"))) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-remote-unreachable'; Detail = "Could not read $mergeRef from remote $remoteName. A no-artifact bead is refused rather than decided on the local remote-tracking cache, which any local write can rewrite." }
    }
    $remoteLines = @(($lsRemote -join "`n") -split "`n" | Where-Object { $_.Trim() })
    if ($remoteLines.Count -ne 1) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-remote-ambiguous'; Detail = "Remote $remoteName returned $($remoteLines.Count) refs for $mergeRef; containment must be decided against exactly one tip, never the first of several." }
    }
    $remoteSha = (($remoteLines[0] -split '\s+')[0]).Trim()
    & git -C $RepositoryRoot cat-file -e "$remoteSha^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-remote-unfetched'; Detail = "Remote $remoteName has $mergeRef at $remoteSha, which is not present locally. Fetch before closing so containment can be decided against what the remote actually holds." }
    }
    & git -C $RepositoryRoot merge-base --is-ancestor HEAD $remoteSha 2>$null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-repository-changed'; Detail = "HEAD is not contained in $remoteName/$mergeRef at $remoteSha, so the branch carries commits the remote has never seen and this bead cannot claim to have produced no artifact." }
    }
    if ($BeadId) {
        $named = & git -C $RepositoryRoot log --fixed-strings --grep=$BeadId --format=%H%x1f%B%x1e HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace(($named -join "`n"))) {
            # git --grep is a substring match, so asking about gatecraft-m54.9
            # would also hit a commit naming gatecraft-m54.90 and refuse a bead
            # that never landed anything. git narrows the candidates; a real
            # word boundary decides. Erring here is fail-closed either way, but
            # a gate that refuses the wrong bead teaches people to bypass it.
            $pattern = '(?<![A-Za-z0-9._-])' + [regex]::Escape($BeadId) + '(?![A-Za-z0-9._-])'
            foreach ($record in (($named -join "`n") -split "`u{1e}")) {
                $parts = $record -split "`u{1f}", 2
                if ($parts.Count -eq 2 -and $parts[1] -match $pattern) {
                    return [pscustomobject]@{ Ok = $false; Code = 'attestation-bead-has-commits'; Detail = "Commit $($parts[0].Trim()) names $BeadId, so this bead did land work in the repository and must close through verification/v2." }
                }
            }
        }
    }
    $status = @(& git -C $RepositoryRoot status --porcelain 2>$null)
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-repository-unreadable'; Detail = "Could not read the working tree status in $RepositoryRoot." }
    }
    if ($status.Count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Code = 'attestation-repository-changed'; Detail = "The working tree carries $($status.Count) uncommitted change(s); a no-artifact bead must leave it clean." }
    }

    # This gate establishes containment against THE REMOTE THIS REPOSITORY IS
    # CONFIGURED TO USE. It cannot vouch for that remote's identity, and it
    # deliberately does not try: an actor who can rewrite .git/config can
    # rewrite this script too, so a URL allowlist here would be theatre
    # (review round 4, codex/lavoro). What it can do is refuse to be silent
    # about it -- the pass names the remote and tip it trusted, so the
    # evidence recorded on the bead shows a human which endpoint decided it.
    return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = "containment decided against remote $remoteName ($remoteUrl) at $remoteSha" }
}

function Invoke-CheckClose {
    param([string] $RepositoryRoot, [string] $BeadId, [string] $ReceiptFile, [string] $BaselineId)

    if (-not $BeadId -and -not $ReceiptFile) { return [pscustomobject]@{ Ok = $false; Code = 'argument-bead-id-or-receipt-file-required'; Detail = 'Pass --bead-id <id> (or, under test controls only, --receipt-file <path>).' } }

    $linesResult = Get-ReceiptLinesForCheck -BeadId $BeadId -ReceiptFile $ReceiptFile -RepositoryRoot $RepositoryRoot
    if (-not $linesResult.Ok) { return $linesResult }

    # attestation/v1 (gatecraft-m54.9) vs verification/v2: decide by what the
    # receipts actually are, never guess, and never fall back to whichever chain
    # happens to validate.
    $attestationLines = @($linesResult.Value | Where-Object { $_ -match '^(?:ATTEST_REPLAY|ATTEST_OPEN|ATTEST)\s' })
    if ($attestationLines.Count -gt 0) {
        if ($attestationLines.Count -ne @($linesResult.Value).Count) {
            return [pscustomobject]@{ Ok = $false; Code = 'attestation-chain-mixed'; Detail = 'The bead carries both attestation/v1 and verification/v2 records. One bead closes through exactly one chain.' }
        }
        return Invoke-CheckCloseAttestation -RepositoryRoot $RepositoryRoot -BeadId $BeadId -Lines $linesResult.Value
    }

    $baselines = [Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $linesResult.Value.Count; $i++) {
        $line = $linesResult.Value[$i]
        $parsed = ConvertFrom-GatecraftReceiptLine -Line $line
        if ($parsed.IsValid -and $parsed.Type -ceq 'VERIFY_PHASE' -and (Get-GatecraftField -Receipt $parsed -Name 'phase') -ceq 'baseline') {
            $baselines.Add([pscustomobject]@{
                Index = $i
                Id = Get-GatecraftField -Receipt $parsed -Name 'receipt_id'
            })
        }
    }

    $selectedLines = $linesResult.Value
    if ($baselines.Count -gt 0) {
        $lastBaseline = $baselines[$baselines.Count - 1]

        if ($BaselineId -and $lastBaseline.Id -cne $BaselineId) {
            return [pscustomobject]@{ Ok = $false; Code = 'verification-baseline-id-mismatch'; Detail = "The requested --baseline-id '$BaselineId' does not match the actual last baseline '$($lastBaseline.Id)'. Selection of an older baseline is not permitted when a newer one exists." }
        }

        $startIndex = $lastBaseline.Index
        $endIndex = $linesResult.Value.Count - 1
        $selectedLines = $linesResult.Value[$startIndex..$endIndex]
    }
    elseif ($BaselineId) {
        return [pscustomobject]@{ Ok = $false; Code = 'verification-baseline-id-mismatch'; Detail = "The requested --baseline-id '$BaselineId' was not found because no baselines exist." }
    }

    # Test-GatecraftVerificationChain returns one summary object (.Decision/.Reasons/
    # .Errors/.Receipts), not a bare list of issues -- reuse its own pass/block
    # decision rather than re-deriving it from a miscounted wrapper.
    $chain = Test-GatecraftVerificationChain -Receipt $selectedLines
    if ($chain.Decision -cne 'pass') {
        $codes = @($chain.Reasons) -join ', '
        return [pscustomobject]@{ Ok = $false; Code = 'verification-chain-invalid'; Detail = "Chain validation found $(@($chain.Errors).Count) issue(s): $codes" }
    }
    return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = '' }
}

function Invoke-CheckPush {
    param([string] $RepositoryRoot, [string] $Target)

    if (-not $Target) { return [pscustomobject]@{ Ok = $false; Code = 'argument-target-required'; Detail = 'Pass --target <branch>, the branch being pushed.' } }

    $policyPath = Join-Path (Join-Path $RepositoryRoot '.beads') 'gatecraft-push-policy.json'
    if (-not (Test-Path -LiteralPath $policyPath -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Code = 'push-policy-missing'; Detail = "No push policy file at $policyPath. Push authorization (0.9) must be explicit and persisted there before any automated push." }
    }
    try { $policy = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json }
    catch { return [pscustomobject]@{ Ok = $false; Code = 'push-policy-malformed'; Detail = "$policyPath is not valid JSON." } }

    if ($policy.protocol -cne 'gatecraft-push-policy/v1') {
        return [pscustomobject]@{ Ok = $false; Code = 'push-policy-malformed'; Detail = "$policyPath does not declare protocol 'gatecraft-push-policy/v1'." }
    }
    if ($policy.mode -ceq 'manual-only') {
        return [pscustomobject]@{ Ok = $false; Code = 'push-manual-only'; Detail = 'Standing policy (0.9) is manual-only: every push waits for the user, no automated target is ever authorized.' }
    }
    if ($policy.mode -ceq 'branch-only') {
        $authorizedBranch = [string]$policy.authorized_branch
        if ([string]::IsNullOrWhiteSpace($authorizedBranch)) {
            return [pscustomobject]@{ Ok = $false; Code = 'push-policy-malformed'; Detail = "$policyPath has mode=branch-only but no non-empty authorized_branch." }
        }
        if ($Target -cne $authorizedBranch) {
            return [pscustomobject]@{ Ok = $false; Code = 'push-target-not-authorized'; Detail = "Standing policy only authorizes pushing '$authorizedBranch'; '$Target' is not authorized." }
        }
        return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = '' }
    }
    return [pscustomobject]@{ Ok = $false; Code = 'push-policy-malformed'; Detail = "$policyPath has unknown mode '$($policy.mode)'." }
}

function Read-EnforceGateArguments {
    param([Parameter(Mandatory)][object[]] $Tokens)
    if ($Tokens.Count -eq 1 -and [string]$Tokens[0] -ceq '--help') { Write-EnforceGateUsage; exit 0 }
    if ($Tokens.Count -lt 1) { Complete-EnforceGate -Code 'argument-command-required' }
    $command = [string]$Tokens[0]
    if ($command -cnotin @('check-merge', 'check-close', 'check-push')) { Complete-EnforceGate -Code 'argument-command-invalid' -Detail "'$command' is not check-merge, check-close, or check-push." }

    $allowedByCommand = @{
        'check-merge' = @('--repository-root', '--bead-id', '--receipt-file', '--low-risk-no-review-required', '--artifact-sha')
        'check-close' = @('--repository-root', '--bead-id', '--receipt-file', '--baseline-id')
        'check-push' = @('--repository-root', '--target')
    }
    $allowed = $allowedByCommand[$command]
    $values = @{}
    $index = 1
    while ($index -lt $Tokens.Count) {
        $token = [string]$Tokens[$index]
        if ($token -cnotin $allowed) { Complete-EnforceGate -Code 'argument-flag-unknown' -Detail "'$token' is not valid for $command." }
        if ($token -ceq '--low-risk-no-review-required') { $values[$token] = 'true'; $index++; continue }
        if ($index + 1 -ge $Tokens.Count) { Complete-EnforceGate -Code 'argument-value-missing' -Detail "'$token' requires a value." }
        $values[$token] = [string]$Tokens[$index + 1]
        $index += 2
    }
    return [pscustomobject]@{ Command = $command; Values = $values }
}

# Dot-sourcing this file (". enforce-gate.ps1") loads only the functions above,
# for in-process unit testing (Test-EnforceGate.ps1) without a subprocess and
# without this script's own `exit` calls tearing down the caller's session.
# Normal execution (`pwsh -File enforce-gate.ps1 ...`) runs the dispatcher below.
if ($MyInvocation.InvocationName -ne '.') {
    $parsed = Read-EnforceGateArguments -Tokens $args
    $repositoryRoot = $parsed.Values['--repository-root']
    if (-not $repositoryRoot) { Complete-EnforceGate -Code 'argument-repository-root-required' }
    $repositoryRoot = [IO.Path]::GetFullPath($repositoryRoot)

    $result = switch ($parsed.Command) {
        'check-merge' {
            Invoke-CheckMerge -RepositoryRoot $repositoryRoot -BeadId $parsed.Values['--bead-id'] -ReceiptFile $parsed.Values['--receipt-file'] `
                -LowRiskNoReviewRequired:($parsed.Values.ContainsKey('--low-risk-no-review-required')) -ArtifactSha $parsed.Values['--artifact-sha']
        }
        'check-close' {
            Invoke-CheckClose -RepositoryRoot $repositoryRoot -BeadId $parsed.Values['--bead-id'] -ReceiptFile $parsed.Values['--receipt-file'] -BaselineId $parsed.Values['--baseline-id']
        }
        'check-push' {
            Invoke-CheckPush -RepositoryRoot $repositoryRoot -Target $parsed.Values['--target']
        }
    }

    # A result without Detail must still end in a verdict line: under strict mode, reading a missing
    # property throws, and the caller would see a PowerShell exception instead of the refusal.
    $resultDetail = if ($result.PSObject.Properties['Detail']) { [string]$result.Detail } else { '' }
    Complete-EnforceGate -Code $result.Code -Detail $resultDetail
}
