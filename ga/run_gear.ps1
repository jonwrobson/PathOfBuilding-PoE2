# Usage: .\run.ps1 --ascendancy Infernalist --skill Fireball [options]   (see --help)
$here = $PSScriptRoot
$def = if (Test-Path (Join-Path $here "..\src\Launch.lua")) { Join-Path $here ".." } else { Join-Path $here "..\PathOfBuilding-PoE2" }
$pob = if ($env:POB_DIR) { $env:POB_DIR } else { $def }
$env:GA_CWD = (Get-Location).Path
Push-Location (Join-Path $pob "src")
try { & luajit (Join-Path $here "gear_optimizer.lua") @args } finally { Pop-Location }
