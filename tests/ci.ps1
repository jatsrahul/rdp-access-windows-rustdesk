# End-to-end test. Runs on a throwaway GitHub Actions Windows machine, never on a real laptop:
# it creates a user, switches Remote Desktop on and off, and breaks things on purpose to prove self-heal puts them back.

param([switch]$HomeMode)

$ErrorActionPreference = 'Stop'
$script:failed = @()
function Check([string]$Name, $Cond) {
  if ($Cond) { Write-Host "PASS  $Name" } else { Write-Host "FAIL  $Name"; $script:failed += $Name }
}

$repo    = Split-Path $PSScriptRoot -Parent
$srcPs1  = Join-Path $repo 'src\rdp-access.ps1'
$dataDir = Join-Path $env:ProgramData 'rdp-access-windows'
$appDir  = Join-Path $dataDir 'app'
$appPs1  = Join-Path $appDir 'rdp-access.ps1'
$cfgFile = Join-Path $dataDir 'config.json'
$tsKey   = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$task    = 'rdp-access-windows self-heal'
$user    = 'rdptest'
$pass    = 'Rdp#Test-Pass-2026x'
$port    = 47811
$base    = "http://127.0.0.1:$port/citoken"

$env:RDPACCESS_TEST_PORT = "$port"
$env:RDPACCESS_TEST_TOKEN = 'citoken'
$env:RDPACCESS_TEST_NOBROWSER = '1'
if ($HomeMode) { $env:RDPACCESS_FORCE_HOME = '1' }

function Test-Cred([string]$U, [string]$P) {
  if (-not ('CiTest.Native' -as [type])) {
    Add-Type -Namespace CiTest -Name Native -MemberDefinition @'
[DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out IntPtr token);
'@
  }
  $token = [IntPtr]::Zero
  return [CiTest.Native]::LogonUser($U, '.', $P, 3, 0, [ref]$token)
}
function Post($Route, $Body) {
  if ($null -eq $Body) { $Body = @{} }
  return Invoke-RestMethod -Uri "$base/$Route" -Method Post -ContentType 'application/json' -Body ($Body | ConvertTo-Json) -TimeoutSec 1200 -UseBasicParsing
}
function Start-Page([string]$Cmd, [string]$Tag) {
  $p = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:pageScript, $Cmd) -PassThru `
    -RedirectStandardOutput "$env:TEMP\$Tag-out.txt" -RedirectStandardError "$env:TEMP\$Tag-err.txt"
  for ($i = 0; $i -lt 90; $i++) {
    Start-Sleep -Seconds 2
    try { Invoke-RestMethod -Uri "$base/state" -TimeoutSec 60 -UseBasicParsing | Out-Null; return $p } catch { }
    if ($p.HasExited) { break }
  }
  Get-Content "$env:TEMP\$Tag-out.txt", "$env:TEMP\$Tag-err.txt" -ErrorAction SilentlyContinue | Write-Host
  throw "The settings page did not come up for '$Cmd'."
}
function Wait-Exit($Proc, [string]$Tag) {
  if (-not $Proc.WaitForExit(120000)) { $Proc.Kill(); Check "$Tag exits after Close" $false } else { Check "$Tag exits after Close" $true }
  Write-Host "----- $Tag output -----"
  Get-Content "$env:TEMP\$Tag-out.txt", "$env:TEMP\$Tag-err.txt" -ErrorAction SilentlyContinue | Write-Host
}
function Run([string]$Script, [string]$Cmd, [int]$TimeoutSec = 900) {
  $out = "$env:TEMP\run-$Cmd.txt"
  $p = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script, $Cmd) -PassThru `
    -RedirectStandardOutput $out -RedirectStandardError "$out.err"
  $done = $p.WaitForExit($TimeoutSec * 1000)
  if (-not $done) { $p.Kill() }
  $text = (Get-Content $out, "$out.err" -Raw -ErrorAction SilentlyContinue) -join "`n"
  Write-Host "----- rdp-access $Cmd -----"; Write-Host $text
  return @{ finished = $done; text = $text }
}
function RunCmd([string]$File, [string]$Arg, [int]$TimeoutSec = 900) {
  # Runs one of the .cmd files the way a person would from a terminal (already elevated here, so no prompt).
  $out = "$env:TEMP\cmd-$Arg.txt"
  $p = Start-Process cmd.exe -ArgumentList "/c `"`"$File`" $Arg < NUL`"" -PassThru -RedirectStandardOutput $out -RedirectStandardError "$out.err"
  $done = $p.WaitForExit($TimeoutSec * 1000)
  if (-not $done) { $p.Kill() }
  $text = (Get-Content $out, "$out.err" -Raw -ErrorAction SilentlyContinue) -join "`n"
  Write-Host "----- $(Split-Path $File -Leaf) $Arg -----"; Write-Host $text
  return @{ finished = $done; text = $text }
}
function RdpOn { return ((Get-ItemProperty $tsKey).fDenyTSConnections -eq 0) }
function InRdpGroup { return [bool](Get-LocalGroupMember -SID 'S-1-5-32-555' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*\$user" }) }

Write-Host "=== Machine: $((Get-CimInstance Win32_OperatingSystem).Caption), PowerShell $($PSVersionTable.PSVersion), Home mode: $HomeMode"

# ---- 1. scripts parse cleanly
foreach ($f in @($srcPs1, $PSCommandPath)) {
  $tokens = $null; $errs = $null
  [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errs) | Out-Null
  $errs | ForEach-Object { Write-Host $_ }
  Check "Parses: $(Split-Path $f -Leaf)" ($errs.Count -eq 0)
}

# ---- 2. first run: setup installs and opens the settings page
$script:pageScript = $srcPs1
$proc = Start-Page 'setup' 'setup'
Check 'First run opens the settings page' $true
$html = Invoke-WebRequest -Uri "$base/" -UseBasicParsing
Check 'Page is served' ($html.Content -match 'RDP access for this laptop')
$denied = $false
try { Invoke-WebRequest -Uri "http://127.0.0.1:$port/wrongtoken/state" -UseBasicParsing | Out-Null } catch { $denied = $true }
Check 'Page refuses a wrong token' $denied

$s0 = Invoke-RestMethod -Uri "$base/state" -UseBasicParsing
Check 'Not configured before first save' (-not $s0.configured)

$bad = Post 'save' @{ computerName = 'bad name!'; user = $user; password = $pass; makeAdmin = $false; tailscale = $false }
Check 'Rejects an invalid laptop name' (-not $bad.ok)
$short = Post 'save' @{ computerName = $env:COMPUTERNAME; user = $user; password = 'short'; makeAdmin = $false; tailscale = $false }
Check 'Rejects a short password' (-not $short.ok)

$r = Post 'save' @{ computerName = $env:COMPUTERNAME; user = $user; password = $pass; makeAdmin = $false; tailscale = (-not $HomeMode) }
Write-Host ($r | ConvertTo-Json -Depth 5)
Check 'Save succeeds' ([bool]$r.ok)
Check 'Save reports no problems' (@($r.problems).Count -eq 0)
Check 'Show returns the saved password' ((Post 'reveal').password -eq $pass)

$s1 = Invoke-RestMethod -Uri "$base/state" -UseBasicParsing
$s1.items | ForEach-Object { Write-Host ("   [{0}] {1}  {2}" -f $(if ($_.ok) { 'OK ' } else { 'FIX' }), $_.name, $_.detail) }
Check 'Configured after save' ([bool]$s1.configured)
Check 'No restart needed when the name is unchanged' (-not $s1.rebootNeeded)
Post 'close' | Out-Null
Wait-Exit $proc 'setup'

# ---- 3. what setup must have done
Check 'Installed copy exists' (Test-Path $appPs1)
Check 'rdp-access command installed' (Test-Path (Join-Path $appDir 'rdp-access.cmd'))
Check 'Command folder is on PATH' (([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';') -contains $appDir)
Check 'Settings file exists' (Test-Path $cfgFile)
Check 'Password is not stored as plain text' (-not ((Get-Content $cfgFile -Raw) -match [regex]::Escape($pass)))
$u = Get-LocalUser -Name $user -ErrorAction SilentlyContinue
Check 'User exists and is enabled' ($u -and $u.Enabled)
Check 'User is in Remote Desktop Users' (InRdpGroup)
Check 'Saved password signs in' (Test-Cred $user $pass)
$t = Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
Check 'Self-heal task exists' ([bool]$t)
Check 'Self-heal task runs as SYSTEM' ($t -and $t.Principal.UserId -eq 'SYSTEM')
Check 'Self-heal task has startup, daily and hourly triggers' ($t -and @($t.Triggers).Count -eq 3)

if ($HomeMode) {
  Check 'Home: page says this is Home' ([bool]$s1.isHome)
  Check 'Home: RustDesk installed' (Test-Path "$env:ProgramFiles\RustDesk\rustdesk.exe")
  $rs = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
  Check 'Home: RustDesk service running' ($rs -and $rs.Status -eq 'Running')
  Check 'Home: RustDesk ID shown' ("$($s1.connect.rustdeskId)" -match '^[0-9]{6,}$')
  Check 'Home: Tailscale not required' (-not $s1.tailscaleNeeded)
} else {
  Check 'Remote Desktop is on' (RdpOn)
  Check 'Network Level Authentication is on' ((Get-ItemProperty "$tsKey\WinStations\RDP-Tcp").UserAuthentication -eq 1)
  Check 'Remote Desktop service running' ((Get-Service TermService).Status -eq 'Running')
  Check 'Firewall rule enabled' ([bool](Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' | Where-Object { $_.Enabled -eq 'True' }))
  Check 'Port 3389 answers' ((Test-NetConnection -ComputerName 127.0.0.1 -Port 3389 -WarningAction SilentlyContinue).TcpTestSucceeded)
  Check 'Tailscale installed' ((Test-Path "$env:ProgramFiles\Tailscale\tailscale.exe") -or (Test-Path "${env:ProgramFiles(x86)}\Tailscale\tailscale.exe"))
  Check 'Tailscale sign-in link offered' ("$($r.tailscaleLoginUrl)" -match '^https://login\.tailscale\.com/')
  Check 'Status says Tailscale is needed' ([bool]$s1.tailscaleNeeded)
}

# ---- 4. break it, then heal (run directly)
function Break-It {
  Set-ItemProperty -Path $tsKey -Name 'fDenyTSConnections' -Value 1 -Type DWord
  Set-LocalUser -Name $user -Password (ConvertTo-SecureString 'Someone-Changed-It-99!' -AsPlainText -Force)
  Remove-LocalGroupMember -SID 'S-1-5-32-555' -Member $user -ErrorAction SilentlyContinue
  Disable-LocalUser -Name $user
}
function Check-Healed([string]$How) {
  Check "$How : user enabled again" ((Get-LocalUser -Name $user).Enabled)
  Check "$How : user back in Remote Desktop Users" (InRdpGroup)
  Check "$How : saved password works again" (Test-Cred $user $pass)
  if (-not $HomeMode) { Check "$How : Remote Desktop back on" (RdpOn) }
}
Break-It
Enable-LocalUser -Name $user
Check 'Break worked (password no longer signs in)' (-not (Test-Cred $user $pass))
Check 'Break worked (changed password signs in)' (Test-Cred $user 'Someone-Changed-It-99!')
Disable-LocalUser -Name $user
(Run $appPs1 'heal' 300) | Out-Null
Check-Healed 'Heal command'

# ---- 5. break it again, heal through the real scheduled task (SYSTEM)
if (-not $HomeMode) {
  Break-It
  Start-ScheduledTask -TaskName $task
  for ($i = 0; $i -lt 90; $i++) { Start-Sleep -Seconds 2; if ((Get-ScheduledTask -TaskName $task).State -eq 'Ready') { break } }
  $info = Get-ScheduledTaskInfo -TaskName $task
  Check 'Scheduled task finished with success' ($info.LastTaskResult -eq 0)
  Check-Healed 'Scheduled task'
}

# ---- 6. running setup again must not open the page
$again = RunCmd (Join-Path $repo 'setup.cmd') '' 900
Check 'Second setup finishes without opening the page' ($again.finished -and $again.text -match 'not opened again')

# ---- 7. rdp-access gui shows what is saved and keeps the password when left empty
$script:pageScript = $appPs1
$proc = Start-Page 'gui' 'gui'
$s2 = Invoke-RestMethod -Uri "$base/state" -UseBasicParsing
Check 'gui shows the saved user name' ($s2.config.user -eq $user)
Check 'gui shows the saved laptop name' ($s2.config.computerName -eq $env:COMPUTERNAME)
Check 'gui can show the saved password' ((Post 'reveal').password -eq $pass)
$keep = Post 'save' @{ computerName = $env:COMPUTERNAME; user = $user; password = ''; makeAdmin = $false; tailscale = $false }
Check 'Saving with an empty password keeps the old one' ($keep.ok -and (Test-Cred $user $pass))
$new = 'New#Pass-After-Change-77'
$chg = Post 'save' @{ computerName = $env:COMPUTERNAME; user = $user; password = $new; makeAdmin = $false; tailscale = $false }
Check 'Changing the password works' ($chg.ok -and (Test-Cred $user $new) -and ((Post 'reveal').password -eq $new))
Post 'close' | Out-Null
Wait-Exit $proc 'gui'

# ---- 8. status, off, repair, uninstall
$st = RunCmd (Join-Path $appDir 'rdp-access.cmd') 'status' 300
$st0 = RunCmd (Join-Path $appDir 'rdp-access.cmd') '' 300
Check 'rdp-access with no command shows the status' ($st0.finished -and $st0.text -match 'Restart needed')
Check 'status prints the checklist' ($st.text -match 'Restart needed' -and $st.text -match 'Tailscale needed')
(Run $appPs1 'off' 120) | Out-Null
Check 'off: Remote Desktop off' (-not (RdpOn))
Check 'off: self-heal paused' ((Get-ScheduledTask -TaskName $task).State -eq 'Disabled')
(Run $appPs1 'repair' 900) | Out-Null
Check 'repair: self-heal back' ((Get-ScheduledTask -TaskName $task).State -ne 'Disabled')
if (-not $HomeMode) { Check 'repair: Remote Desktop back on' (RdpOn) }
(Run $appPs1 'uninstall' 120) | Out-Null
Check 'uninstall: task removed' (-not (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue))
Check 'uninstall: saved settings deleted' (-not (Test-Path $cfgFile))

Write-Host '----- heal.log -----'
Get-Content (Join-Path $dataDir 'heal.log') -ErrorAction SilentlyContinue | Write-Host

Write-Host ''
if ($script:failed.Count -gt 0) {
  Write-Host "FAILED ($($script:failed.Count)):"; $script:failed | ForEach-Object { Write-Host "  - $_" }
  exit 1
}
Write-Host 'ALL CHECKS PASSED'
