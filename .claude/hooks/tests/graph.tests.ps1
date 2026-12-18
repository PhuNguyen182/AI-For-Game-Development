# Part of run.ps1 (run.ps1 -Part graph): the graph-update hook.
# graph-update: graphify is a stand-in that records its arguments, first on PATH.
$gu = Join-Path $tmp 'graphproject'; $guBin = Join-Path $tmp 'graphbin'
New-Repo $gu; New-Item -ItemType Directory -Force $guBin | Out-Null
$guCalls = Join-Path $tmp 'graph-calls.txt'
Set-Content (Join-Path $guBin 'graphify.ps1') "Add-Content -LiteralPath '$guCalls' (`$args -join ' ')"
Set-Content (Join-Path $gu '.gitignore') 'graphify-out/'
Set-Content (Join-Path $gu 'Assets/A.cs') 'class A {}'
git -C $gu add -A 2>&1 | Out-Null
git -C $gu -c user.name=t -c user.email=t@t commit -qm init 2>&1 | Out-Null
$guPath = $env:PATH
$env:PATH = $guBin + [IO.Path]::PathSeparator + $env:PATH
$env:CLAUDE_PROJECT_DIR = $gu
function Invoke-GraphRun { Remove-Item $guCalls -ErrorAction SilentlyContinue; Invoke-Hook 'graph-update.ps1' @{} @('-Mode', 'run') | Out-Null; if (Test-Path $guCalls) { (Get-Content $guCalls -Raw).Trim() } else { '' } }
Check 'graph-update: no graph, nothing runs' (Invoke-GraphRun) ''
New-Item -ItemType Directory -Force (Join-Path $gu 'graphify-out') | Out-Null
Set-Content (Join-Path $gu 'graphify-out/graph.json') '{}'
Check 'graph-update: a first run updates' (Invoke-GraphRun) 'update .'
Check 'graph-update: an unchanged tree runs nothing' (Invoke-GraphRun) ''
Set-Content (Join-Path $gu 'Assets/B.cs') 'class B {}'
Check 'graph-update: a new file updates' (Invoke-GraphRun) 'update .'
Set-Content (Join-Path $gu 'Assets/Level.prefab') 'data'
Set-Content (Join-Path $gu 'Assets/log.jsonl') '{}'
Check 'graph-update: a data-only change runs nothing' (Invoke-GraphRun) ''
Remove-Item (Join-Path $gu 'Assets/A.cs')
Check 'graph-update: a deletion forces' (Invoke-GraphRun) 'update . --force'
Set-Content (Join-Path $gu 'Assets/C.cs') 'class C {}'
Remove-Item $guCalls -ErrorAction SilentlyContinue
$r = Invoke-Hook 'graph-update.ps1' @{}
for ($i = 0; $i -lt 100 -and -not (Test-Path $guCalls); $i++) { Start-Sleep -Milliseconds 100 }
Check 'graph-update: the check exits 0' $r.Code 0
Check 'graph-update: the check starts a detached run' (Test-Path $guCalls) $true
Start-Sleep -Seconds 1  # let the detached run save its state before the folder goes
$env:PATH = $guPath
Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue
