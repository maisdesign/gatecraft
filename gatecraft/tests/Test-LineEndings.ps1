[CmdletBinding()]
param()

# Gate: one line-ending rule for every machine (gatecraft-o03.1).
# An artifact fingerprint hashes raw checkout bytes, so the same commit must check out to the same
# bytes whatever core.autocrlf says. This gate reads Git's own view (`git ls-files --eol`) and fails
# when a tracked text file is not LF in the index, not covered by the `eol=lf` attribute, or not LF
# in this checkout.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$failures = [System.Collections.Generic.List[string]]::new()
$checks = 0
function Assert-That([bool] $Condition, [string] $Message) {
    $script:checks++
    if (-not $Condition) { $script:failures.Add($Message) }
}

$repositoryRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $git) {
    [Console]::Error.WriteLine('Line-ending gate failed: git is not on PATH.')
    exit 1
}

$topLevel = & $git.Source -C $repositoryRoot rev-parse --show-toplevel 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($topLevel)) {
    [Console]::Error.WriteLine("Line-ending gate failed: $repositoryRoot is not a Git checkout, so line endings cannot be verified.")
    exit 1
}

$attributesPath = Join-Path $repositoryRoot '.gitattributes'
Assert-That (Test-Path -LiteralPath $attributesPath -PathType Leaf) '.gitattributes is missing at the repository root.'
if (Test-Path -LiteralPath $attributesPath -PathType Leaf) {
    $rule = @(Get-Content -LiteralPath $attributesPath | Where-Object { $_ -match '^\*\s+text=auto\s+eol=lf\s*$' })
    Assert-That ($rule.Count -eq 1) ".gitattributes must contain exactly one '* text=auto eol=lf' rule; found $($rule.Count)."
}

# -z keeps unusual file names intact; each record is "i/<eol> w/<eol> attr/<attributes>\t<path>".
$raw = & $git.Source -C $repositoryRoot -c core.quotepath=false ls-files --eol -z
if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine("Line-ending gate failed: 'git ls-files --eol' exited $LASTEXITCODE.")
    exit 1
}
$records = @(($raw -join "`n") -split "`0" | Where-Object { $_ })
Assert-That ($records.Count -gt 0) "'git ls-files --eol' listed no tracked file."

$staleCheckout = [System.Collections.Generic.List[string]]::new()
foreach ($record in $records) {
    $tab = $record.IndexOf("`t")
    if ($tab -lt 0) { $failures.Add("Unparseable record from git ls-files --eol: $record"); continue }
    $path = $record.Substring($tab + 1)
    $fields = $record.Substring(0, $tab).Trim() -split '\s+', 3
    $index = $fields[0]
    $worktree = $fields[1]
    $attributes = if ($fields.Count -gt 2) { $fields[2] } else { 'attr/' }

    # Binary and empty files have no line endings to fix.
    if ($index -in @('i/-text', 'i/none')) { continue }

    $checks++
    if ($index -ne 'i/lf') { $failures.Add("${path}: stored in the repository as $index, expected i/lf.") ; continue }
    if ($attributes -notmatch '\beol=lf\b') { $failures.Add("${path}: not covered by the eol=lf attribute ($attributes).") ; continue }
    # w/ (empty) means the file is absent from this checkout, e.g. a sparse checkout: nothing to compare.
    if ($worktree -notin @('w/lf', 'w/none', 'w/')) { $staleCheckout.Add("$path ($worktree)") }
}

if ($staleCheckout.Count -gt 0) {
    $shown = ($staleCheckout | Select-Object -First 5) -join ', '
    $failures.Add("$($staleCheckout.Count) file(s) in this checkout do not have LF line endings although the repository says they must: $shown. " +
        "The checkout predates .gitattributes. With a clean working tree, rewrite it once with: git rm --cached -r -q . ; git reset --hard")
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { [Console]::Error.WriteLine("FAIL: $failure") }
    [Console]::Error.WriteLine("Line-ending gate failed: $($failures.Count) failure(s) across $checks checks.")
    exit 1
}

[Console]::Out.WriteLine("Line-ending gate passed: $checks checks; $($records.Count) tracked files, every text file is LF in the repository, covered by eol=lf and LF in this checkout.")
