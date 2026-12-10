param(
    [Parameter(Position = 0)]
    [string]$Spec = "all",
    [switch]$Rebuild
)

$ErrorActionPreference = "Stop"

$Image = "synaptica-tlc:local"
$TlaDir = $PSScriptRoot

$AllSpecs = @(
    "MvccSnapshotIsolation",
    "TwoPhaseCommit",
    "RaftStorageCrash",
    "PartitionRebalance"
)

if ($Rebuild -or -not (docker image inspect $Image 2>$null)) {
    Write-Host "Building $Image ..." -ForegroundColor Cyan
    docker build -t $Image $TlaDir
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

$Targets = if ($Spec -eq "all") { $AllSpecs } else { @($Spec) }

foreach ($name in $Targets) {
    $cfg = Join-Path $TlaDir "$name.cfg"
    if (-not (Test-Path $cfg)) {
        Write-Error "Config not found: $cfg"
        exit 1
    }
    Write-Host "`n=== Model checking $name ===" -ForegroundColor Green
    docker run --rm -v "${TlaDir}:/specs:ro" $Image -workers auto -config "${name}.cfg" "${name}.tla"
    if ($LASTEXITCODE -ne 0) {
        Write-Error "TLC failed for $name (exit code $LASTEXITCODE)"
        exit $LASTEXITCODE
    }
}

Write-Host "`nAll requested TLA+ checks passed." -ForegroundColor Green
