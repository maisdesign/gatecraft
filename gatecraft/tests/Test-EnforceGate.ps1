[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -lt 7) {
    [Console]::Error.WriteLine('Test-EnforceGate requires PowerShell 7 or newer.')
    exit 1
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$enforceGateScript = Join-Path $repoRoot 'gatecraft/scripts/enforce-gate.ps1'
$pwshPath = @(Get-Command pwsh -CommandType Application -ErrorAction Stop)[0].Source
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('gatecraft-enforce-gate-tests-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)

$failures = [Collections.Generic.List[string]]::new()
function Add-Failure { param([Parameter(Mandatory)][string] $Message) $script:failures.Add($Message) }
function Assert-True { param([bool] $Condition, [string] $Message) if (-not $Condition) { Add-Failure $Message } }
function Assert-Equal {
    param([AllowNull()][object] $Actual, [AllowNull()][object] $Expected, [string] $Message)
    if ($null -eq $Actual -and $null -eq $Expected) { return }
    if ($null -eq $Actual -or $null -eq $Expected -or [string]$Actual -cne [string]$Expected) {
        Add-Failure "$Message Expected '$Expected'; found '$Actual'."
    }
}

# Dot-source for in-process function-level testing: this loads every function
# above the dispatcher guard without running the CLI dispatcher itself (the
# script checks $MyInvocation.InvocationName -ne '.' before dispatching), so
# `exit` calls in the dispatcher never fire here and this test process is safe.
. $enforceGateScript

# Receipt discovery must not promote ordinary all-caps narrative into strict
# protocol input.
Assert-True (-not (Test-GatecraftReceiptCandidateLine -Line 'AUDIT DI ALLINEAMENTO')) 'Uppercase narrative must not be treated as a receipt candidate.'
foreach ($prefix in @('VERIFY_PHASE', 'VERIFIED', 'RECOVERY', 'REVIEW_PASS', 'REVIEW_BLOCK', 'REVIEW_INCONCLUSIVE', 'REVIEW_CLARIFY')) {
    Assert-True (Test-GatecraftReceiptCandidateLine -Line "$prefix protocol=verification/v2") "Supported receipt prefix $prefix must remain discoverable."
}

# --- --receipt-file must be rejected WITHOUT GATECRAFT_ENFORCE_GATE_TEST_CONTROLS=1 (checked before setting it below for the rest of this file) ---
$env:GATECRAFT_ENFORCE_GATE_TEST_CONTROLS = $null
$disabledReceiptFilePath = Join-Path $testRoot ('disabled-receipt-' + [Guid]::NewGuid().ToString('N') + '.txt')
'VERIFY_PHASE protocol=verification/v2 receipt_id=x phase=baseline verified_by=v verified_at=2026-07-15T10:00:00Z artifact_sha=' + ('a' * 64) + ' gate="g" exit=0 result=observed required="" evidence=""' | Set-Content -LiteralPath $disabledReceiptFilePath -Encoding utf8
$disabledReceiptFile = Get-ReceiptLinesForCheck -ReceiptFile $disabledReceiptFilePath -RepositoryRoot $testRoot
Assert-True (-not $disabledReceiptFile.Ok) '--receipt-file must be rejected without GATECRAFT_ENFORCE_GATE_TEST_CONTROLS=1.'
Assert-Equal $disabledReceiptFile.Code 'argument-receipt-file-test-only' 'Disabled --receipt-file must report argument-receipt-file-test-only.'

# The remainder of this file deliberately exercises --receipt-file, so enable
# it for the rest of this in-process test run.
$env:GATECRAFT_ENFORCE_GATE_TEST_CONTROLS = '1'

function New-TestRepository {
    param([string] $Name)
    $path = Join-Path $testRoot $Name
    [void][IO.Directory]::CreateDirectory($path)
    & git -C $path init --quiet | Out-Null
    & git -C $path config user.email 'test@example.com' | Out-Null
    & git -C $path config user.name 'Test' | Out-Null
    [IO.File]::WriteAllText((Join-Path $path 'README.md'), "seed`n")
    & git -C $path add -A | Out-Null
    & git -C $path commit -m seed --quiet | Out-Null
    return $path
}

function Write-HolderJson {
    param([string] $GitDir, [object] $ProcessId, [string] $ProcessStart)
    $dir = Join-Path $GitDir 'gatecraft-local-guard-v1'
    [void][IO.Directory]::CreateDirectory($dir)
    $record = [ordered]@{ owner_token = ('t' * 32); pid = $ProcessId; process_start = $ProcessStart; protocol = 'gatecraft-local-lock/v1' }
    ($record | ConvertTo-Json -Compress) | Set-Content -LiteralPath (Join-Path $dir 'holder.json') -Encoding utf8 -NoNewline
}

function Write-ReceiptFile {
    param([string[]] $Lines)
    $path = Join-Path $testRoot ('receipt-' + [Guid]::NewGuid().ToString('N') + '.txt')
    ($Lines -join "`n") | Set-Content -LiteralPath $path -Encoding utf8 -NoNewline
    return $path
}

function Invoke-EnforceGateProcess {
    param([string[]] $Arguments, [int] $TimeoutMilliseconds = 30000, [bool] $TestControls = $false)
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $pwshPath
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    if ($TestControls) { $info.Environment['GATECRAFT_ENFORCE_GATE_TEST_CONTROLS'] = '1' }
    else { [void]$info.Environment.Remove('GATECRAFT_ENFORCE_GATE_TEST_CONTROLS') }
    $info.ArgumentList.Add('-NoLogo')
    $info.ArgumentList.Add('-NoProfile')
    $info.ArgumentList.Add('-File')
    $info.ArgumentList.Add($enforceGateScript)
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        if (-not $process.Start()) { throw 'Could not start enforce-gate child.' }
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errorTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw 'enforce-gate child exceeded its hard timeout.'
        }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $outTask.GetAwaiter().GetResult(); Error = $errorTask.GetAwaiter().GetResult() }
    }
    finally { $process.Dispose() }
}

# --- Test-LocalGuardHeldByLiveProcess: no holder file at all ---
$noLockRepo = New-TestRepository 'no-lock-repo'
$noLockCommon = (Get-GitCommonDirectory -RepositoryRoot $noLockRepo).Value
$noLock = Test-LocalGuardHeldByLiveProcess -GitCommonDir $noLockCommon
Assert-True (-not $noLock.Ok) 'Missing holder.json must fail the lock check.'
Assert-Equal $noLock.Code 'lock-not-held' 'Missing holder.json must report lock-not-held.'

# --- holder.json exists but names a different PID ---
$wrongPidRepo = New-TestRepository 'wrong-pid-repo'
$wrongPidCommon = (Get-GitCommonDirectory -RepositoryRoot $wrongPidRepo).Value
Write-HolderJson -GitDir $wrongPidCommon -ProcessId 999999999 -ProcessStart '2026-01-01T00:00:00.0000000Z'
$wrongPid = Test-LocalGuardHeldByLiveProcess -GitCommonDir $wrongPidCommon
Assert-True (-not $wrongPid.Ok) 'A holder naming a dead PID must fail.'
Assert-Equal $wrongPid.Code 'lock-holder-process-dead' 'Dead-PID holder must report lock-holder-process-dead.'

# --- holder.json names this exact process's PID but the wrong start time ---
$wrongStartRepo = New-TestRepository 'wrong-start-repo'
$wrongStartCommon = (Get-GitCommonDirectory -RepositoryRoot $wrongStartRepo).Value
Write-HolderJson -GitDir $wrongStartCommon -ProcessId $PID -ProcessStart '2026-01-01T00:00:00.0000000Z'
$wrongStart = Test-LocalGuardHeldByLiveProcess -GitCommonDir $wrongStartCommon
Assert-True (-not $wrongStart.Ok) 'A holder with this PID but the wrong start time must fail (PID-reuse discipline).'
Assert-Equal $wrongStart.Code 'lock-holder-process-mismatch' 'Wrong-start holder must report lock-holder-process-mismatch.'

# --- holder.json genuinely matches this process (PID + canonical start) ---
$heldRepo = New-TestRepository 'held-repo'
$heldCommon = (Get-GitCommonDirectory -RepositoryRoot $heldRepo).Value
$ownStart = Get-CanonicalProcessStartForCurrentProcess
Write-HolderJson -GitDir $heldCommon -ProcessId $PID -ProcessStart $ownStart
$held = Test-LocalGuardHeldByLiveProcess -GitCommonDir $heldCommon
Assert-True $held.Ok 'A holder matching this exact process must pass.'

# --- holder.json names a different, live long-lived host process ---
# The orchestrator host owns the guard; enforce-gate normally runs in a short-lived
# child pwsh. The gate must validate the holder's liveness and identity, not demand
# ownership by whichever transient shell happens to invoke this check.
$hostInfo = [Diagnostics.ProcessStartInfo]::new()
$hostInfo.FileName = $pwshPath
$hostInfo.UseShellExecute = $false
$hostInfo.CreateNoWindow = $true
$hostInfo.ArgumentList.Add('-NoLogo')
$hostInfo.ArgumentList.Add('-NoProfile')
$hostInfo.ArgumentList.Add('-Command')
$hostInfo.ArgumentList.Add('Start-Sleep -Seconds 30')
$hostProcess = [Diagnostics.Process]::new()
$hostProcess.StartInfo = $hostInfo
try {
    Assert-True $hostProcess.Start() 'Could not start the long-lived holder fixture.'
    $hostStart = Get-CanonicalProcessStart -Process $hostProcess
    Write-HolderJson -GitDir $heldCommon -ProcessId $hostProcess.Id -ProcessStart $hostStart
    $heldByHost = Test-LocalGuardHeldByLiveProcess -GitCommonDir $heldCommon
    Assert-True $heldByHost.Ok 'A holder matching a different live long-lived host process must pass.'
}
finally {
    if (-not $hostProcess.HasExited) { $hostProcess.Kill($true); $hostProcess.WaitForExit() }
    $hostProcess.Dispose()
}

# --- malformed holder.json ---
$malformedDir = Join-Path $heldCommon 'gatecraft-local-guard-v1'
[IO.File]::WriteAllText((Join-Path $malformedDir 'holder.json'), '{not json')
$malformed = Test-LocalGuardHeldByLiveProcess -GitCommonDir $heldCommon
Assert-True (-not $malformed.Ok) 'Malformed holder.json must fail.'
Assert-Equal $malformed.Code 'lock-record-unreadable' 'Malformed holder.json must report lock-record-unreadable.'
Write-HolderJson -GitDir $heldCommon -ProcessId $PID -ProcessStart $ownStart

# --- Invoke-CheckMerge: lock held, no baseline in receipt file (opted out of review to isolate the baseline check) ---
$noBaselineFile = Write-ReceiptFile -Lines @('VERIFIED protocol=verification/v2 receipt_id=x phase=postmerge verified_by=v verified_at=2026-07-15T10:00:00Z commit=' + ('c' * 40) + ' main=' + ('d' * 40) + ' artifact_sha=' + ('a' * 64) + ' baseline_ref=b integration_ref=i review_ref=r gate="g" exit=0 result=pass required="" evidence=""')
$mergeNoBaseline = Invoke-CheckMerge -RepositoryRoot $heldRepo -ReceiptFile $noBaselineFile -LowRiskNoReviewRequired
Assert-True (-not $mergeNoBaseline.Ok) 'check-merge must fail without a valid baseline receipt line.'
Assert-Equal $mergeNoBaseline.Code 'baseline-missing' 'Missing baseline must report baseline-missing.'

# --- Invoke-CheckMerge: lock held, valid baseline present, review explicitly opted out ---
$baselineLine = 'VERIFY_PHASE protocol=verification/v2 receipt_id=baseline-1 phase=baseline verified_by=v verified_at=2026-07-15T10:00:00Z artifact_sha=' + ('a' * 64) + ' gate="g" exit=0 result=observed required="" evidence=""'
$withBaselineFile = Write-ReceiptFile -Lines @($baselineLine)
$mergeOk = Invoke-CheckMerge -RepositoryRoot $heldRepo -ReceiptFile $withBaselineFile -LowRiskNoReviewRequired
Assert-True $mergeOk.Ok 'check-merge must pass with lock held, a valid baseline, and review explicitly opted out.'

# --- Invoke-CheckMerge: review is required by DEFAULT -- no flags at all must demand --artifact-sha ---
$mergeMissingArtifact = Invoke-CheckMerge -RepositoryRoot $heldRepo -ReceiptFile $withBaselineFile
Assert-True (-not $mergeMissingArtifact.Ok) 'check-merge must require review by default (no opt-out, no artifact-sha).'
Assert-Equal $mergeMissingArtifact.Code 'argument-artifact-sha-required' 'Missing artifact-sha under the default-required-review path must report argument-artifact-sha-required.'

# --- Invoke-CheckMerge: artifact-sha given (review required by default) but no matching REVIEW_PASS ---
$artifactSha = 'F' * 64
$mergeNoReview = Invoke-CheckMerge -RepositoryRoot $heldRepo -ReceiptFile $withBaselineFile -ArtifactSha $artifactSha
Assert-True (-not $mergeNoReview.Ok) 'check-merge must fail without a matching REVIEW_PASS when review is required (the default).'
Assert-Equal $mergeNoReview.Code 'review-missing-for-artifact' 'Missing review must report review-missing-for-artifact.'

# --- Invoke-CheckMerge: matching REVIEW_PASS present ---
$reviewLine = "REVIEW_PASS protocol=verification/v2 receipt_id=review-1 reviewer=r reviewed_at=2026-07-15T10:00:00Z source_id=s review_id=rv artifact_sha=$artifactSha"
$withReviewFile = Write-ReceiptFile -Lines @($baselineLine, $reviewLine)
$mergeWithReview = Invoke-CheckMerge -RepositoryRoot $heldRepo -ReceiptFile $withReviewFile -ArtifactSha $artifactSha
Assert-True $mergeWithReview.Ok 'check-merge must pass once a REVIEW_PASS bound to the exact artifact_sha exists.'

# --- Invoke-CheckClose: full valid verification/v2 chain ---
$artifact = 'B' * 64
$commit = 'c' * 40
$main = 'd' * 40
$validChainLines = @(
    "VERIFY_PHASE protocol=verification/v2 receipt_id=baseline-1 phase=baseline verified_by=v verified_at=2026-07-15T10:00:00Z artifact_sha=$artifact gate=`"g`" exit=0 result=observed required=`"gate-check`" evidence=`"gate-check`""
    "VERIFY_PHASE protocol=verification/v2 receipt_id=integration-1 phase=integration/premerge verified_by=v verified_at=2026-07-15T10:00:00Z artifact_sha=$artifact baseline_ref=baseline-1 gate=`"g`" exit=0 result=pass required=`"gate-check`" evidence=`"gate-check`""
    "REVIEW_PASS protocol=verification/v2 receipt_id=review-1 reviewer=r reviewed_at=2026-07-15T10:00:00Z source_id=s review_id=rv artifact_sha=$artifact"
    "VERIFIED protocol=verification/v2 receipt_id=postmerge-1 phase=postmerge verified_by=v verified_at=2026-07-15T10:00:00Z commit=$commit main=$main artifact_sha=$artifact baseline_ref=baseline-1 integration_ref=integration-1 review_ref=review-1 gate=`"g`" exit=0 result=pass required=`"gate-check`" evidence=`"gate-check`""
)
$validChainFile = Write-ReceiptFile -Lines $validChainLines
$closeOk = Invoke-CheckClose -RepositoryRoot $heldRepo -ReceiptFile $validChainFile
Assert-True $closeOk.Ok "check-close must pass a genuinely complete chain. Detail=$($closeOk.Detail)"

# --- Invoke-CheckClose: missing the postmerge VERIFIED line ---
$incompleteChainFile = Write-ReceiptFile -Lines $validChainLines[0..2]
$closeIncomplete = Invoke-CheckClose -RepositoryRoot $heldRepo -ReceiptFile $incompleteChainFile
Assert-True (-not $closeIncomplete.Ok) 'check-close must fail without a postmerge VERIFIED line.'
Assert-Equal $closeIncomplete.Code 'verification-chain-invalid' 'Incomplete chain must report verification-chain-invalid.'

# --- Invoke-CheckClose: retry chain (multiple baselines), the second is a valid chain ---
$failedBaselineLine = "VERIFY_PHASE protocol=verification/v2 receipt_id=baseline-fail phase=baseline verified_by=v verified_at=2026-07-15T09:00:00Z artifact_sha=$artifact gate=`"g`" exit=0 result=observed required=`"gate-check`" evidence=`"gate-check`""
$failedIntegrationLine = "VERIFY_PHASE protocol=verification/v2 receipt_id=integration-fail phase=integration/premerge verified_by=v verified_at=2026-07-15T09:05:00Z artifact_sha=$artifact baseline_ref=baseline-fail gate=`"g`" exit=1 result=fail required=`"gate-check`" evidence=`"gate-check`""
$retryChainLines = @($failedBaselineLine, $failedIntegrationLine) + $validChainLines
$retryChainFile = Write-ReceiptFile -Lines $retryChainLines
$closeRetryOk = Invoke-CheckClose -RepositoryRoot $heldRepo -ReceiptFile $retryChainFile
Assert-True $closeRetryOk.Ok "check-close must select the last attempt and pass on a valid retry chain. Detail=$($closeRetryOk.Detail)"

# --- Invoke-CheckClose: explicit --baseline-id selection (cannot select older attempt) ---
$closeRetryOlder = Invoke-CheckClose -RepositoryRoot $heldRepo -ReceiptFile $retryChainFile -BaselineId 'baseline-fail'
Assert-True (-not $closeRetryOlder.Ok) 'check-close --baseline-id must fail if selecting an older baseline when a newer one exists.'
Assert-Equal $closeRetryOlder.Code 'verification-baseline-id-mismatch' 'Selecting an older attempt must yield verification-baseline-id-mismatch.'

# --- Invoke-CheckClose: explicitly selecting the latest attempt with --baseline-id works ---
$closeRetryLatest = Invoke-CheckClose -RepositoryRoot $heldRepo -ReceiptFile $retryChainFile -BaselineId 'baseline-1'
Assert-True $closeRetryLatest.Ok "check-close --baseline-id must pass when asserting the actual latest baseline. Detail=$($closeRetryLatest.Detail)"

# --- Invoke-CheckClose: unresolved block in selected attempt (must not be omitted) ---
$blockedReviewLine = "REVIEW_BLOCK protocol=verification/v2 receipt_id=review-blocked reviewer=r reviewed_at=2026-07-15T11:00:00Z source_id=s review_id=rv artifact_sha=$artifact"
$retryChainWithBlock = @($failedBaselineLine, $failedIntegrationLine) + $validChainLines[0..1] + @($blockedReviewLine, $validChainLines[2], $validChainLines[3])
$retryWithBlockFile = Write-ReceiptFile -Lines $retryChainWithBlock
$closeRetryBlocked = Invoke-CheckClose -RepositoryRoot $heldRepo -ReceiptFile $retryWithBlockFile
Assert-True (-not $closeRetryBlocked.Ok) 'check-close must not omit an unresolved REVIEW_BLOCK in the selected attempt.'
Assert-Equal $closeRetryBlocked.Code 'verification-chain-invalid' 'Unresolved block inside the selected attempt must fail chain validation.'
Assert-True ($closeRetryBlocked.Detail -match 'review\.block-unresolved') 'Must specifically report review.block-unresolved.'

# --- Invoke-CheckClose: structured parser correctly handles reordered fields and quoted fake tokens ---
$reorderedBaseline = "VERIFY_PHASE protocol=verification/v2 phase=baseline receipt_id=baseline-tricky required=`"gate-check`" verified_by=v verified_at=2026-07-15T12:00:00Z artifact_sha=$artifact gate=`"g receipt_id=bogus phase=baseline`" exit=0 result=observed evidence=`"gate-check`""
$trickyIntegration = "VERIFY_PHASE protocol=verification/v2 phase=integration/premerge receipt_id=integration-tricky baseline_ref=baseline-tricky verified_by=v verified_at=2026-07-15T12:05:00Z artifact_sha=$artifact gate=`"g receipt_id=bogus phase=baseline`" exit=0 result=pass required=`"gate-check`" evidence=`"gate-check`""
$trickyPostmerge = "VERIFIED protocol=verification/v2 phase=postmerge receipt_id=postmerge-tricky baseline_ref=baseline-tricky integration_ref=integration-tricky review_ref=review-1 verified_by=v verified_at=2026-07-15T12:10:00Z commit=$commit main=$main artifact_sha=$artifact gate=`"g receipt_id=bogus phase=baseline`" exit=0 result=pass required=`"gate-check`" evidence=`"gate-check`""
$trickyChain = @($failedBaselineLine, $failedIntegrationLine, $reorderedBaseline, $trickyIntegration, $validChainLines[2], $trickyPostmerge)
$trickyChainFile = Write-ReceiptFile -Lines $trickyChain
$closeTricky = Invoke-CheckClose -RepositoryRoot $heldRepo -ReceiptFile $trickyChainFile -BaselineId 'baseline-tricky'
Assert-True $closeTricky.Ok "check-close must correctly parse reordered fields and ignore quoted fake tokens. Detail=$($closeTricky.Detail)"

# --- Invoke-CheckClose: --repository-root is actually threaded into the bd lookup, not ignored (review round 1 finding, codex/lavoro) ---
$distinctRepoRoot = Join-Path $testRoot 'distinct-repo-root-marker'
$closeWithBeadId = Invoke-CheckClose -RepositoryRoot $distinctRepoRoot -BeadId 'no-such-bead-id'
Assert-True (-not $closeWithBeadId.Ok) 'check-close with a --bead-id path (no --receipt-file) must attempt a real bd lookup.'
Assert-Equal $closeWithBeadId.Code 'verification-bead-unreadable' 'A bd lookup against a bogus bead must report verification-bead-unreadable.'
Assert-True ($closeWithBeadId.Detail -like "*--directory $distinctRepoRoot*") "The bd invocation must be scoped to the declared --repository-root, not the test process's own CWD. Detail=$($closeWithBeadId.Detail)"

# --- Invoke-CheckPush: no policy file ---
$noPolicyRepo = New-TestRepository 'no-policy-repo'
$pushNoPolicy = Invoke-CheckPush -RepositoryRoot $noPolicyRepo -Target 'main'
Assert-True (-not $pushNoPolicy.Ok) 'check-push must fail without a policy file.'
Assert-Equal $pushNoPolicy.Code 'push-policy-missing' 'Missing policy file must report push-policy-missing.'

# --- Invoke-CheckPush: mode=manual-only always fails closed ---
$manualOnlyRepo = New-TestRepository 'manual-only-repo'
[void][IO.Directory]::CreateDirectory((Join-Path $manualOnlyRepo '.beads'))
(@{ protocol = 'gatecraft-push-policy/v1'; mode = 'manual-only'; authorized_branch = $null } | ConvertTo-Json) |
    Set-Content -LiteralPath (Join-Path $manualOnlyRepo '.beads/gatecraft-push-policy.json') -Encoding utf8
$pushManualOnly = Invoke-CheckPush -RepositoryRoot $manualOnlyRepo -Target 'main'
Assert-True (-not $pushManualOnly.Ok) 'mode=manual-only must always fail closed.'
Assert-Equal $pushManualOnly.Code 'push-manual-only' 'manual-only policy must report push-manual-only.'

# --- Invoke-CheckPush: mode=branch-only, matching target ---
$branchOnlyRepo = New-TestRepository 'branch-only-repo'
[void][IO.Directory]::CreateDirectory((Join-Path $branchOnlyRepo '.beads'))
(@{ protocol = 'gatecraft-push-policy/v1'; mode = 'branch-only'; authorized_branch = 'orchestration/overnight' } | ConvertTo-Json) |
    Set-Content -LiteralPath (Join-Path $branchOnlyRepo '.beads/gatecraft-push-policy.json') -Encoding utf8
$pushMatching = Invoke-CheckPush -RepositoryRoot $branchOnlyRepo -Target 'orchestration/overnight'
Assert-True $pushMatching.Ok 'A push target matching the authorized branch must pass.'
$pushMismatch = Invoke-CheckPush -RepositoryRoot $branchOnlyRepo -Target 'main'
Assert-True (-not $pushMismatch.Ok) 'A push target other than the authorized branch must fail.'
Assert-Equal $pushMismatch.Code 'push-target-not-authorized' 'Mismatched target must report push-target-not-authorized.'

# --- Invoke-CheckPush: malformed policy JSON ---
$malformedPolicyRepo = New-TestRepository 'malformed-policy-repo'
[void][IO.Directory]::CreateDirectory((Join-Path $malformedPolicyRepo '.beads'))
[IO.File]::WriteAllText((Join-Path $malformedPolicyRepo '.beads/gatecraft-push-policy.json'), '{not json')
$pushMalformed = Invoke-CheckPush -RepositoryRoot $malformedPolicyRepo -Target 'main'
Assert-True (-not $pushMalformed.Ok) 'Malformed policy JSON must fail.'
Assert-Equal $pushMalformed.Code 'push-policy-malformed' 'Malformed policy must report push-policy-malformed.'

# --- End-to-end CLI/subprocess sanity: exit codes for a few race-free cases ---
$helpResult = Invoke-EnforceGateProcess -Arguments @('--help')
Assert-Equal $helpResult.ExitCode 0 '--help must exit 0.'
Assert-True ($helpResult.Output -match 'Usage:') '--help must print usage.'

$missingRepoRootResult = Invoke-EnforceGateProcess -Arguments @('check-push', '--target', 'main')
Assert-Equal $missingRepoRootResult.ExitCode 64 'Missing --repository-root must exit 64.'
Assert-True ($missingRepoRootResult.Error -match 'code=argument-repository-root-required') 'Missing --repository-root must name its exact code.'

$badCommandResult = Invoke-EnforceGateProcess -Arguments @('bogus-command', '--repository-root', $noLockRepo)
Assert-Equal $badCommandResult.ExitCode 64 'Unknown command must exit 64.'
Assert-True ($badCommandResult.Error -match 'code=argument-command-invalid') 'Unknown command must name its exact code.'

$realLockNotHeldResult = Invoke-EnforceGateProcess -Arguments @('check-merge', '--repository-root', $noLockRepo, '--receipt-file', $withBaselineFile, '--low-risk-no-review-required') -TestControls $true
Assert-Equal $realLockNotHeldResult.ExitCode 73 'A real subprocess with no held lock must exit 73.'
Assert-True ($realLockNotHeldResult.Error -match 'code=lock-not-held') 'A real subprocess with no held lock must name lock-not-held.'

$realPushManualOnlyResult = Invoke-EnforceGateProcess -Arguments @('check-push', '--repository-root', $manualOnlyRepo, '--target', 'main')
Assert-Equal $realPushManualOnlyResult.ExitCode 77 'A real subprocess under manual-only policy must exit 77.'
Assert-True ($realPushManualOnlyResult.Error -match 'code=push-manual-only') 'A real subprocess under manual-only policy must name push-manual-only.'

# --- A missing required argument must be answered with a verdict line, never with a PowerShell exception ---
# (gatecraft-cie, lived: `check-push --repository-root <repo>` without --target died on a strict-mode
# property error instead of printing ENFORCE_GATE_FAILED code=argument-target-required.)
$missingArgumentCases = @(
    @{ Command = 'check-push'; Code = 'argument-target-required' },
    @{ Command = 'check-merge'; Code = 'argument-bead-id-or-receipt-file-required' },
    @{ Command = 'check-close'; Code = 'argument-bead-id-or-receipt-file-required' }
)
foreach ($case in $missingArgumentCases) {
    $missingArgumentResult = Invoke-EnforceGateProcess -Arguments @($case.Command, '--repository-root', $noLockRepo)
    Assert-Equal $missingArgumentResult.ExitCode 64 "$($case.Command) without its required argument must exit 64."
    Assert-True ($missingArgumentResult.Error -match "ENFORCE_GATE_FAILED code=$($case.Code)") "$($case.Command) without its required argument must print the verdict line for $($case.Code)."
    Assert-True ($missingArgumentResult.Error -match 'detail="') "$($case.Command) without its required argument must say which argument is missing."
    Assert-True ($missingArgumentResult.Error -notmatch 'Exception|PropertyNotFound') "$($case.Command) without its required argument must not surface a PowerShell exception."
}

# The same three results, in process: every result object the dispatcher can receive carries Detail.
foreach ($missingArgumentObject in @((Invoke-CheckPush -RepositoryRoot $noLockRepo -Target ''), (Invoke-CheckMerge -RepositoryRoot $noLockRepo), (Invoke-CheckClose -RepositoryRoot $noLockRepo))) {
    Assert-True (-not $missingArgumentObject.Ok) 'A missing required argument must fail.'
    Assert-True ($null -ne $missingArgumentObject.PSObject.Properties['Detail'] -and [string]$missingArgumentObject.Detail) "The result for $($missingArgumentObject.Code) must carry a non-empty Detail."
}

# --- --receipt-file must be rejected end-to-end (real subprocess) without GATECRAFT_ENFORCE_GATE_TEST_CONTROLS=1 ---
# Uses check-close (no local-guard precondition) so this isolates the
# receipt-file gate itself, rather than tripping the lock check first --
# a real subprocess's own PID never matches a holder.json written by the
# test-runner process, so check-merge can't reach this path via subprocess.
$realDisabledReceiptFileResult = Invoke-EnforceGateProcess -Arguments @('check-close', '--repository-root', $noLockRepo, '--receipt-file', $withBaselineFile) -TestControls $false
Assert-Equal $realDisabledReceiptFileResult.ExitCode 64 'A real subprocess must reject --receipt-file at exit 64 without the test-controls env var.'
Assert-True ($realDisabledReceiptFileResult.Error -match 'code=argument-receipt-file-test-only') 'Disabled --receipt-file must name argument-receipt-file-test-only end-to-end too.'

# --- REVIEW_PASS must be validated semantically, not just grammatically (review round 2 finding, codex/lavoro) ---
$forgedArtifactSha = 'E' * 64
$forgedReviewFile = Write-ReceiptFile -Lines @($baselineLine, "REVIEW_PASS protocol=evil receipt_id=review-forged reviewer=r reviewed_at=not-a-date source_id=s review_id=rv artifact_sha=$forgedArtifactSha")
$mergeForgedReview = Invoke-CheckMerge -RepositoryRoot $heldRepo -ReceiptFile $forgedReviewFile -ArtifactSha $forgedArtifactSha
Assert-True (-not $mergeForgedReview.Ok) 'A structurally-parseable but semantically-invalid REVIEW_PASS (wrong protocol, garbage timestamp) must not satisfy check-merge.'
Assert-Equal $mergeForgedReview.Code 'review-missing-for-artifact' 'A forged REVIEW_PASS must report review-missing-for-artifact, the same as a genuinely absent one.'

# --- --artifact-sha itself must be validated for shape ---
$mergeMalformedArtifactSha = Invoke-CheckMerge -RepositoryRoot $heldRepo -ReceiptFile $withBaselineFile -ArtifactSha 'not-a-real-sha'
Assert-True (-not $mergeMalformedArtifactSha.Ok) 'A malformed --artifact-sha must be rejected.'
Assert-Equal $mergeMalformedArtifactSha.Code 'argument-artifact-sha-malformed' 'Malformed --artifact-sha must report argument-artifact-sha-malformed.'


# =====================================================================
# attestation/v1: closing a bead that produces no repository artifact
# (gatecraft-m54.9). The light path is EARNED by measuring the repository,
# never granted by a caller declaration or a flag -- the same reasoning
# that made --low-risk-no-review-required an opt-out rather than an
# opt-in (review round 1, codex/lavoro, gatecraft-i4j).
# =====================================================================

foreach ($prefix in @('ATTEST', 'ATTEST_OPEN', 'ATTEST_REPLAY')) {
    Assert-True (Test-GatecraftReceiptCandidateLine -Line "$prefix protocol=attestation/v1 receipt_id=x") "Attestation receipt prefix $prefix must be discoverable."
}
# ...and must not swallow ordinary narrative that merely opens with the same
# English word: discovering it would block an unrelated bead (round 1 finding 2,
# the regression class commit 714947e closed for "AUDIT ...").
foreach ($narrative in @('ATTEST completed inventory review', 'ATTEST_REPLAY was discussed with the user', 'ATTEST_OPEN filed this morning', 'ATTESTATION pending', 'ATTEST protocol=verification/v2 receipt_id=x')) {
    Assert-True (-not (Test-GatecraftReceiptCandidateLine -Line $narrative)) "Narrative must not be discovered as a receipt: $narrative"
}

function New-TestRepositoryWithUpstream {
    param([string] $Name)
    $path = New-TestRepository -Name $Name
    $remotePath = Join-Path $testRoot ($Name + '-remote.git')
    & git init --bare --quiet $remotePath | Out-Null
    & git -C $path remote add origin $remotePath | Out-Null
    $branch = (& git -C $path rev-parse --abbrev-ref HEAD).Trim()
    & git -C $path push --quiet -u origin $branch | Out-Null
    return $path
}

# This digest was computed OUTSIDE this codebase (printf '<check>\n0\n' |
# sha256sum) so the assertion is not the implementation agreeing with itself.
$attestCheck = 'git rev-parse --verify rescue/gc-ui.3'
$attestEvidenceSha = 'E9EDF820A41913AB691B4C269CB13471E3B9C6217C091AC637D36D32F29A8F3F'
Assert-Equal (Get-GatecraftAttestationEvidenceSha -Check $attestCheck -Exit '0') $attestEvidenceSha 'The canonical evidence digest must match an independently computed SHA-256.'

$attesterSlug = 'claude-cli/personale'
$replayerSlug = 'codex/lavoro'

function New-AttestLines {
    param(
        [string] $BaseCommit,
        [string] $Anchor = $null,
        [string] $Bead = 'gatecraft-test',
        [string] $EvidenceSha = $attestEvidenceSha,
        [string] $ReplayEvidenceSha = $null,
        [string] $AttestedBy = $attesterSlug,
        [string] $ReplayedBy = $replayerSlug,
        [string] $ReplayCheck = $null,
        [string] $AttestedAt = '2026-09-02T10:52:00Z',
        [string] $OpenRef = 'open-1',
        [switch] $OmitOpen
    )
    if (-not $Anchor) { $Anchor = $BaseCommit }
    if (-not $ReplayEvidenceSha) { $ReplayEvidenceSha = $EvidenceSha }
    if (-not $ReplayCheck) { $ReplayCheck = $attestCheck }
    $lines = @(
        "ATTEST_OPEN protocol=attestation/v1 receipt_id=open-1 class=no-artifact bead=$Bead opened_by=$AttestedBy opened_at=2026-09-02T09:00:00Z anchor_commit=$Anchor"
        "ATTEST protocol=attestation/v1 receipt_id=attest-1 class=no-artifact open_ref=$OpenRef attested_by=$AttestedBy attested_at=$AttestedAt base_commit=$BaseCommit evidence_sha=$EvidenceSha check=`"$attestCheck`" exit=0 result=pass required=`"ref-exists`" evidence=`"ref-exists`""
        "ATTEST_REPLAY protocol=attestation/v1 receipt_id=replay-1 attest_ref=attest-1 replayed_by=$ReplayedBy replayed_at=2026-09-02T11:10:00Z evidence_sha=$ReplayEvidenceSha check=`"$ReplayCheck`" exit=0 result=pass required=`"ref-exists`" evidence=`"ref-exists`""
    )
    if ($OmitOpen) { return $lines[1..2] }
    return $lines
}

$attestRepo = New-TestRepositoryWithUpstream -Name 'attest-clean'
$attestHead = (& git -C $attestRepo rev-parse HEAD).Trim()

# --- the whole point: a no-artifact bead closes with exit 0, forging nothing ---
$attestOkFile = Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead)
$attestOk = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile $attestOkFile
Assert-True $attestOk.Ok "check-close must accept a complete attestation/v1 chain on an unchanged, fully published repository. Detail=$($attestOk.Detail)"
Assert-Equal $attestOk.Code 'ok' 'An accepted attestation must report code ok, not merely a truthy Ok (round 1 finding 5).'
Assert-True ($attestOk.Detail -match 'containment decided against remote') 'An accepted attestation must name the remote and tip it trusted: the gate cannot vouch for that endpoint, so it must at least not be silent about which one decided the close (round 4 finding, codex/lavoro).'

# --- a dirty working tree disqualifies the light path ---
[IO.File]::WriteAllText((Join-Path $attestRepo 'dirty.txt'), "changed`n")
$attestDirty = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile $attestOkFile
Assert-True (-not $attestDirty.Ok) 'A dirty working tree must disqualify the attestation path.'
Assert-Equal $attestDirty.Code 'attestation-repository-changed' 'A dirty tree must report attestation-repository-changed.'
[IO.File]::Delete((Join-Path $attestRepo 'dirty.txt'))

# --- round 1 finding 1: committing the work FIRST and attesting against the new
#     HEAD used to satisfy both HEAD-equality and a clean tree. The branch now
#     also has to carry nothing unpublished, so the laundering no longer works ---
$bypassRepo = New-TestRepositoryWithUpstream -Name 'attest-commit-first'
$bypassSeed = (& git -C $bypassRepo rev-parse HEAD).Trim()
[IO.File]::WriteAllText((Join-Path $bypassRepo 'artifact.txt'), "real work`n")
& git -C $bypassRepo add -A | Out-Null
& git -C $bypassRepo commit -m 'real change' --quiet | Out-Null
$bypassHead = (& git -C $bypassRepo rev-parse HEAD).Trim()
$bypassFile = Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $bypassHead)
$bypass = Invoke-CheckClose -RepositoryRoot $bypassRepo -ReceiptFile $bypassFile
Assert-True (-not $bypass.Ok) 'Committing the work first and attesting against the new HEAD must not authorize the light path.'
Assert-Equal $bypass.Code 'attestation-repository-changed' 'The commit-first bypass must report attestation-repository-changed.'

# --- ...and attesting against the OLD base after moving HEAD fails too ---
$movedFile = Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $bypassSeed)
$moved = Invoke-CheckClose -RepositoryRoot $bypassRepo -ReceiptFile $movedFile
Assert-True (-not $moved.Ok) 'A bead whose work landed must not close through the attestation path.'
Assert-Equal $moved.Code 'attestation-repository-changed' 'A moved HEAD must report attestation-repository-changed.'

# --- with no upstream at all, enforce-gate cannot establish that nothing was
#     added locally, so it must refuse rather than assume ---
$noUpstreamRepo = New-TestRepository -Name 'attest-no-upstream'
$noUpstreamHead = (& git -C $noUpstreamRepo rev-parse HEAD).Trim()
$noUpstream = Invoke-CheckClose -RepositoryRoot $noUpstreamRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $noUpstreamHead))
Assert-True (-not $noUpstream.Ok) 'An untracked branch must not satisfy the attestation path.'
Assert-Equal $noUpstream.Code 'attestation-upstream-missing' 'A missing upstream must report attestation-upstream-missing.'

# --- the replay is the independence guarantee: same slug is self-signing ---
$sameSlug = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead -ReplayedBy $attesterSlug))
Assert-True (-not $sameSlug.Ok) 'A replay performed by the attesting slug is self-signing and must not be admissible.'
Assert-Equal $sameSlug.Code 'attestation-chain-invalid' 'A same-slug replay must report attestation-chain-invalid.'
Assert-True ($sameSlug.Detail.Contains('attestation.replay-same-slug')) 'attestation-chain-invalid is one bucket covering many distinct issues: assert the specific reason too, or a same-slug replay could be passing because of an unrelated defect.'

# --- round 1 finding 4: evidence_sha must be DERIVED from the check and its
#     exit, not merely agreed between two records. Two records sharing a
#     fabricated digest reproduce nothing ---
$fabricated = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead -EvidenceSha ('A' * 64)))
Assert-True (-not $fabricated.Ok) 'A fabricated evidence_sha agreed by both records must not be admissible.'
Assert-Equal $fabricated.Code 'attestation-chain-invalid' 'A non-derived evidence_sha must report attestation-chain-invalid.'
Assert-True ($fabricated.Detail.Contains('attestation.evidence-sha-not-derived')) 'attestation-chain-invalid is one bucket covering many distinct issues: assert the specific reason too, or a non-derived digest could be passing because of an unrelated defect.'

# --- ...and a replay that ran a different command is not a reproduction ---
$otherCheck = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead -ReplayCheck 'echo something else'))
Assert-True (-not $otherCheck.Ok) 'A replay restating a different command is not a reproduction.'
Assert-Equal $otherCheck.Code 'attestation-chain-invalid' 'A divergent replay check must report attestation-chain-invalid.'
Assert-True ($otherCheck.Detail.Contains('attestation.replay-check-divergent')) 'attestation-chain-invalid is one bucket covering many distinct issues: assert the specific reason too, or a divergent replay check could be passing because of an unrelated defect.'

# --- a replay reporting a different digest is not a reproduction either ---
$mismatch = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead -ReplayEvidenceSha ('B' * 64)))
Assert-True (-not $mismatch.Ok) 'A replay reporting a different evidence_sha is not an independent reproduction.'
Assert-Equal $mismatch.Code 'attestation-chain-invalid' 'An evidence_sha mismatch must report attestation-chain-invalid.'
Assert-True ($mismatch.Detail.Contains('attestation.evidence-sha-mismatch')) 'attestation-chain-invalid is one bucket covering many distinct issues: assert the specific reason too, or a digest mismatch could be passing because of an unrelated defect.'

# --- round 1 finding 3: identities and timestamps must be validated here too ---
$badSlug = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead -AttestedBy '-not-a-token'))
Assert-True (-not $badSlug.Ok) 'A malformed identity token must not be admissible.'
Assert-Equal $badSlug.Code 'attestation-chain-invalid' 'A malformed identity must report attestation-chain-invalid.'
Assert-True ($badSlug.Detail.Contains('attestation.identity-malformed')) 'attestation-chain-invalid is one bucket covering many distinct issues: assert the specific reason too, or a malformed identity could be passing because of an unrelated defect.'
$badStamp = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead -AttestedAt 'not-a-date'))
Assert-True (-not $badStamp.Ok) 'A malformed timestamp must not be admissible.'
Assert-Equal $badStamp.Code 'attestation-chain-invalid' 'A malformed timestamp must report attestation-chain-invalid.'
Assert-True ($badStamp.Detail.Contains('attestation.timestamp-malformed')) 'attestation-chain-invalid is one bucket covering many distinct issues: assert the specific reason too, or a malformed timestamp could be passing because of an unrelated defect.'

# --- an attestation alone, with nobody reproducing it, closes nothing ---
$lone = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $attestHead)[0..1])
Assert-True (-not $lone.Ok) 'An ATTEST with no ATTEST_REPLAY must not close a bead.'
Assert-Equal $lone.Code 'attestation-chain-invalid' 'A missing replay must report attestation-chain-invalid.'
Assert-True ($lone.Detail.Contains('attestation.replay-count')) 'attestation-chain-invalid is one bucket covering many distinct issues: assert the specific reason too, or an absent replay could be passing because of an unrelated defect.'

# --- round 2 finding 1: a branch can be configured to track ITSELF, which made
#     the containment check trivially true against a ref the attester controls ---
$selfUpstreamRepo = New-TestRepository -Name 'attest-self-upstream'
$selfBranch = (& git -C $selfUpstreamRepo rev-parse --abbrev-ref HEAD).Trim()
& git -C $selfUpstreamRepo config "branch.$selfBranch.remote" '.' | Out-Null
& git -C $selfUpstreamRepo config "branch.$selfBranch.merge" "refs/heads/$selfBranch" | Out-Null
$selfHead = (& git -C $selfUpstreamRepo rev-parse HEAD).Trim()
$selfUpstream = Invoke-CheckClose -RepositoryRoot $selfUpstreamRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $selfHead))
Assert-True (-not $selfUpstream.Ok) 'A branch tracking itself must not satisfy the containment requirement.'
Assert-Equal $selfUpstream.Code 'attestation-upstream-not-remote' 'A non-remote upstream must report attestation-upstream-not-remote.'

# --- round 2 finding 1, second half: publishing the work first was the escape
#     the round-1 fix left open. A commit naming the bead now disqualifies it ---
$landedRepo = New-TestRepositoryWithUpstream -Name 'attest-bead-landed'
[IO.File]::WriteAllText((Join-Path $landedRepo 'landed.txt'), "real work`n")
& git -C $landedRepo add -A | Out-Null
& git -C $landedRepo commit -m 'feat: real change (gatecraft-zzz)' --quiet | Out-Null
& git -C $landedRepo push --quiet | Out-Null
$landedHead = (& git -C $landedRepo rev-parse HEAD).Trim()
$landedFile = Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $landedHead -Bead 'gatecraft-zzz')
$landed = Invoke-CheckClose -RepositoryRoot $landedRepo -BeadId 'gatecraft-zzz' -ReceiptFile $landedFile
Assert-True (-not $landed.Ok) 'Publishing the work first must not launder a repository-changing bead into the light path.'
Assert-Equal $landed.Code 'attestation-bead-has-commits' 'A bead named by a commit must report attestation-bead-has-commits.'

# --- ...and that scan must not refuse a legitimate no-artifact bead: a check
#     that refuses everything would pass the assertion above for free ---
$cleanBead = Invoke-CheckClose -RepositoryRoot $landedRepo -BeadId 'gatecraft-not-mentioned' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $landedHead -Bead 'gatecraft-not-mentioned'))
Assert-True $cleanBead.Ok "A bead named by no commit must still close. Detail=$($cleanBead.Detail)"
Assert-Equal $cleanBead.Code 'ok' 'A legitimate no-artifact close must still report code ok.'

# --- the bead-id scan is a substring match in git, so it must not refuse a
#     bead whose id is a prefix of the one actually named in the commit ---
$prefixRepo = New-TestRepositoryWithUpstream -Name 'attest-bead-prefix'
[IO.File]::WriteAllText((Join-Path $prefixRepo 'other.txt'), "other work`n")
& git -C $prefixRepo add -A | Out-Null
& git -C $prefixRepo commit -m 'feat: unrelated change (gatecraft-m54.90)' --quiet | Out-Null
& git -C $prefixRepo push --quiet | Out-Null
$prefixHead = (& git -C $prefixRepo rev-parse HEAD).Trim()
$prefixFile = Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $prefixHead -Bead 'gatecraft-m54.9')
$prefixOk = Invoke-CheckClose -RepositoryRoot $prefixRepo -BeadId 'gatecraft-m54.9' -ReceiptFile $prefixFile
Assert-True $prefixOk.Ok "A bead whose id is only a prefix of the one named in the commit must still close. Detail=$($prefixOk.Detail)"
Assert-Equal $prefixOk.Code 'ok' 'A prefix-only match must not be treated as the bead landing work.'
$prefixHit = Invoke-CheckClose -RepositoryRoot $prefixRepo -BeadId 'gatecraft-m54.90' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $prefixHead -Bead 'gatecraft-m54.90'))
Assert-True (-not $prefixHit.Ok) 'The bead actually named in the commit must still be refused.'
Assert-Equal $prefixHit.Code 'attestation-bead-has-commits' 'The exact bead named must report attestation-bead-has-commits.'

# --- round 3 finding 1, measured by the reviewer: refs/remotes/... is an
#     ordinary local ref. Advancing it to an unpushed commit made the previous
#     containment check return ok. Containment is now decided by asking the
#     remote itself, so forging the cache proves nothing ---
$forgedRepo = New-TestRepositoryWithUpstream -Name 'attest-forged-tracking'
[IO.File]::WriteAllText((Join-Path $forgedRepo 'unpublished.txt'), "unpublished work`n")
& git -C $forgedRepo add -A | Out-Null
& git -C $forgedRepo commit -m 'unpublished change' --quiet | Out-Null
$forgedHead = (& git -C $forgedRepo rev-parse HEAD).Trim()
$forgedBranch = (& git -C $forgedRepo rev-parse --abbrev-ref HEAD).Trim()
& git -C $forgedRepo update-ref "refs/remotes/origin/$forgedBranch" $forgedHead | Out-Null
$forged = Invoke-CheckClose -RepositoryRoot $forgedRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $forgedHead))
Assert-True (-not $forged.Ok) 'Rewriting the local remote-tracking ref must not establish that anything was published.'
Assert-Equal $forged.Code 'attestation-repository-changed' 'A forged tracking ref must report attestation-repository-changed.'

# --- and when the remote cannot be read at all, refuse rather than silently
#     fall back to the cache the attester can rewrite ---
$goneRepo = New-TestRepositoryWithUpstream -Name 'attest-remote-gone'
$goneHead = (& git -C $goneRepo rev-parse HEAD).Trim()
& git -C $goneRepo remote set-url origin (Join-Path $testRoot 'no-such-remote.git') | Out-Null
$gone = Invoke-CheckClose -RepositoryRoot $goneRepo -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $goneHead))
Assert-True (-not $gone.Ok) 'An unreachable remote must refuse rather than fall back to the local cache.'
Assert-Equal $gone.Code 'attestation-remote-unreachable' 'An unreachable remote must report attestation-remote-unreachable.'

# --- round 5 finding, the one that needed no privilege at all: commit the work
#     with a message that omits the bead id, push it, attest against the new
#     HEAD. Every close-time condition was satisfied. The anchor pinned when the
#     bead was claimed is what makes the window visible ---
$windowRepo = New-TestRepositoryWithUpstream -Name 'attest-unlabelled-window'
$windowAnchor = (& git -C $windowRepo rev-parse HEAD).Trim()
[IO.File]::WriteAllText((Join-Path $windowRepo 'artifact.txt'), "smuggled work`n")
& git -C $windowRepo add -A | Out-Null
& git -C $windowRepo commit -m 'inventory cleanup' --quiet | Out-Null
& git -C $windowRepo push --quiet | Out-Null
$windowHead = (& git -C $windowRepo rev-parse HEAD).Trim()
$smuggled = Invoke-CheckClose -RepositoryRoot $windowRepo -BeadId 'gatecraft-test' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $windowHead -Anchor $windowAnchor))
Assert-True (-not $smuggled.Ok) 'An unlabelled commit inside the open window must not be closeable through the light path.'
Assert-Equal $smuggled.Code 'attestation-unlabelled-commit' 'An unlabelled commit in the window must report attestation-unlabelled-commit.'

# --- but other beads must keep working: a LABELLED commit in the same window is
#     ordinary parallel work, not an unattributed artifact ---
$sharedRepo = New-TestRepositoryWithUpstream -Name 'attest-labelled-window'
$sharedAnchor = (& git -C $sharedRepo rev-parse HEAD).Trim()
[IO.File]::WriteAllText((Join-Path $sharedRepo 'elsewhere.txt'), "another bead work`n")
& git -C $sharedRepo add -A | Out-Null
& git -C $sharedRepo commit -m 'feat: unrelated work (gatecraft-other)' --quiet | Out-Null
& git -C $sharedRepo push --quiet | Out-Null
$sharedHead = (& git -C $sharedRepo rev-parse HEAD).Trim()
$shared = Invoke-CheckClose -RepositoryRoot $sharedRepo -BeadId 'gatecraft-test' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $sharedHead -Anchor $sharedAnchor))
Assert-True $shared.Ok "Another bead's labelled work in the same window must not block a no-artifact close. Detail=$($shared.Detail)"
Assert-Equal $shared.Code 'ok' 'A labelled intervening commit must still allow the close.'

# --- an anchor that is not an ancestor describes a history this close is not
#     about, so it decides nothing ---
$strayAnchor = Invoke-CheckClose -RepositoryRoot $sharedRepo -BeadId 'gatecraft-test' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $sharedHead -Anchor ('0' * 40)))
Assert-True (-not $strayAnchor.Ok) 'An anchor that is not present must not decide a close.'
Assert-Equal $strayAnchor.Code 'attestation-anchor-unreachable' 'A missing anchor must report attestation-anchor-unreachable.'

# --- and a chain with no opening record has no window at all ---
$noOpen = Invoke-CheckClose -RepositoryRoot $sharedRepo -BeadId 'gatecraft-test' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $sharedHead -Anchor $sharedAnchor -OmitOpen))
Assert-True (-not $noOpen.Ok) 'A chain with no ATTEST_OPEN must not close a bead.'
Assert-Equal $noOpen.Code 'attestation-chain-invalid' 'A missing opening record must report attestation-chain-invalid.'
Assert-True ($noOpen.Detail.Contains('attestation.open-count')) 'The missing opening record must be named specifically, not left to the bucket code.'

# --- a chain opened for one bead must not be spent closing another ---
$wrongBead = Invoke-CheckClose -RepositoryRoot $sharedRepo -BeadId 'gatecraft-somethingelse' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $sharedHead -Anchor $sharedAnchor))
Assert-True (-not $wrongBead.Ok) 'A chain opened for one bead must not close a different one.'
Assert-Equal $wrongBead.Code 'attestation-bead-mismatch' 'A bead mismatch must report attestation-bead-mismatch.'

# --- round 6: a bead id with no project prefix would have derived "id-" and
#     silently treated every commit in the window as unlabelled. That looks
#     strict and is really an accident, so it is refused by name ---
$noPrefix = Invoke-CheckClose -RepositoryRoot $sharedRepo -BeadId 'beadwithoutprefix' -ReceiptFile (Write-ReceiptFile -Lines (New-AttestLines -BaseCommit $sharedHead -Anchor $sharedAnchor -Bead 'beadwithoutprefix'))
Assert-True (-not $noPrefix.Ok) 'A bead id with no derivable project prefix must not decide a close.'
Assert-Equal $noPrefix.Code 'attestation-bead-prefix-underivable' 'An underivable prefix must be refused by name, not by accidentally failing every commit.'

# --- mixing the two chains is ambiguous and must fail closed, never fall back
#     to whichever one happens to validate ---
$mixed = Invoke-CheckClose -RepositoryRoot $attestRepo -ReceiptFile (Write-ReceiptFile -Lines (@($validChainLines) + (New-AttestLines -BaseCommit $attestHead)))
Assert-True (-not $mixed.Ok) 'A chain mixing verification/v2 and attestation/v1 records must fail closed.'
Assert-Equal $mixed.Code 'attestation-chain-mixed' 'A mixed chain must report attestation-chain-mixed.'

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { [Console]::Error.WriteLine("ASSERTION FAILED: $failure") }
    exit 1
}

[Console]::Out.WriteLine('Enforce-gate gate passed: local-guard binding (missing/wrong-pid/wrong-start/malformed/held), check-merge baseline and bound-review requirements, check-close full verification/v2 chain reuse, attestation/v1 for no-artifact beads (earned by measuring the repository, refused on a dirty tree, a moved HEAD, unpublished local commits, a forged remote-tracking ref, an unreachable remote, a self-tracking branch, a missing upstream, a commit naming the bead, an unlabelled commit inside the anchored window, a missing or misplaced opening record, an unreachable anchor or a bead mismatch, refused for a same-slug replay, a non-derived evidence digest, a divergent replay check or digest, a malformed identity or timestamp, an absent replay, narrative prose that merely opens with ATTEST, or a chain mixed with verification/v2), check-push manual-only/branch-only/malformed policy, and end-to-end CLI exit codes are green.')
