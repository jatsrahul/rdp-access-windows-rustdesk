# rdp-access-windows
# Turns on Remote Desktop on this Windows laptop, keeps it on, and repairs it by itself.
# Commands: setup | gui | status | repair | heal | off | uninstall
# Works on Windows PowerShell 5.1 (built into Windows 10 and 11). No other packages needed.

param(
  [Parameter(Position = 0)][string]$Command = 'status'
)

$ErrorActionPreference = 'Stop'

$AppName   = 'rdp-access-windows'
$DataDir   = Join-Path $env:ProgramData $AppName
$AppDir    = Join-Path $DataDir 'app'
$ConfigFile = Join-Path $DataDir 'config.json'
$LogFile   = Join-Path $DataDir 'heal.log'
$TaskName  = 'rdp-access-windows self-heal'
$TsKey     = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$HomeEditions = @('Core', 'CoreN', 'CoreSingleLanguage', 'CoreCountrySpecific')

# ---------------------------------------------------------------- helpers

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log([string]$Text) {
  try {
    if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
    Add-Content -Path $LogFile -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text)
    $lines = Get-Content -Path $LogFile
    if ($lines.Count -gt 2000) { $lines | Select-Object -Last 1000 | Set-Content -Path $LogFile }
  } catch { }
}

function Protect-Text([string]$Plain) {
  Add-Type -AssemblyName System.Security
  $bytes = [Text.Encoding]::UTF8.GetBytes($Plain)
  $enc = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
  return [Convert]::ToBase64String($enc)
}

function Unprotect-Text([string]$Encoded) {
  Add-Type -AssemblyName System.Security
  $bytes = [Convert]::FromBase64String($Encoded)
  $dec = [Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
  return [Text.Encoding]::UTF8.GetString($dec)
}

function Get-Config {
  if (-not (Test-Path $ConfigFile)) { return $null }
  try { return (Get-Content -Path $ConfigFile -Raw | ConvertFrom-Json) } catch { return $null }
}

function Save-Config($Cfg) {
  if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
  ($Cfg | ConvertTo-Json) | Set-Content -Path $ConfigFile -Encoding ASCII
  Lock-DataDir
}

function Lock-DataDir {
  # Only Administrators and SYSTEM can read the folder that holds the saved settings.
  try {
    & icacls.exe $DataDir /inheritance:r /grant '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null
    # The app folder is on PATH, so everyone may read and run it (but not change it).
    if (Test-Path $AppDir) { & icacls.exe $AppDir /grant '*S-1-5-32-545:(OI)(CI)RX' | Out-Null }
  } catch { }
}

function Get-EditionId {
  return (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID
}

function Test-HomeEdition {
  # RDPACCESS_FORCE_HOME is only for the automated tests (they run on a non-Home Windows).
  if ($env:RDPACCESS_FORCE_HOME -eq '1') { return $true }
  return ($HomeEditions -contains (Get-EditionId))
}

function Get-GroupName([string]$Sid) {
  return (Get-LocalGroup -SID $Sid).Name
}

function Test-PendingRename {
  $active  = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName').ComputerName
  $pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
  return ($active -ne $pending)
}

function Get-PendingName {
  return (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
}

function Test-Credential([string]$User, [string]$Plain) {
  # Asks Windows itself to sign in with this user and password (nothing is shown or opened).
  try {
    if (-not ('RdpAccess.Native' -as [type])) {
      Add-Type -Namespace RdpAccess -Name Native -MemberDefinition @'
[DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out IntPtr token);
[DllImport("kernel32.dll")]
public static extern bool CloseHandle(IntPtr handle);
'@
    }
    $token = [IntPtr]::Zero
    $ok = [RdpAccess.Native]::LogonUser($User, '.', $Plain, 3, 0, [ref]$token)
    if ($ok) { [void][RdpAccess.Native]::CloseHandle($token) }
    return $ok
  } catch { return $false }
}

# ---------------------------------------------------------------- the things that get enforced

function Set-RdpOn {
  Set-ItemProperty -Path $TsKey -Name 'fDenyTSConnections' -Value 0 -Type DWord
  Set-ItemProperty -Path "$TsKey\WinStations\RDP-Tcp" -Name 'UserAuthentication' -Value 1 -Type DWord
  $pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
  if (Test-Path $pol) {
    $p = Get-ItemProperty -Path $pol -ErrorAction SilentlyContinue
    if ($null -ne $p -and $null -ne $p.fDenyTSConnections -and $p.fDenyTSConnections -ne 0) {
      Set-ItemProperty -Path $pol -Name 'fDenyTSConnections' -Value 0 -Type DWord
    }
  }
  # Firewall group "Remote Desktop" (the id works on every Windows language).
  try { Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop } catch {
    & netsh.exe advfirewall firewall set rule group="remote desktop" new enable=Yes | Out-Null
  }
  try {
    Set-Service -Name TermService -StartupType Automatic
    if ((Get-Service -Name TermService).Status -ne 'Running') { Start-Service -Name TermService }
  } catch { Write-Log "TermService: $($_.Exception.Message)" }
}

function Set-RdpOff {
  Set-ItemProperty -Path $TsKey -Name 'fDenyTSConnections' -Value 1 -Type DWord
  try { Disable-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop } catch { }
  # On Windows Home the way in is RustDesk, so "off" stops that too.
  if ((Test-HomeEdition) -and (Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue)) {
    try { Set-Service -Name 'RustDesk' -StartupType Manual; Stop-Service -Name 'RustDesk' -Force } catch { }
  }
}

function Set-RdpUser([string]$User, [string]$Plain, [bool]$MakeAdmin) {
  $secure = ConvertTo-SecureString $Plain -AsPlainText -Force
  $existing = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
  if ($null -eq $existing) {
    New-LocalUser -Name $User -Password $secure -PasswordNeverExpires -AccountNeverExpires -Description 'Remote Desktop user (rdp-access-windows)' | Out-Null
  } else {
    if (-not $existing.Enabled) { Enable-LocalUser -Name $User }
    if (-not (Test-Credential $User $Plain)) { Set-LocalUser -Name $User -Password $secure }
    Set-LocalUser -Name $User -PasswordNeverExpires $true
  }
  & net.exe user $User /active:yes | Out-Null
  $groups = @('S-1-5-32-555')              # Remote Desktop Users
  if ($MakeAdmin) { $groups += 'S-1-5-32-544' }   # Administrators
  foreach ($sid in $groups) {
    try { Add-LocalGroupMember -SID $sid -Member $User -ErrorAction Stop } catch {
      if ($_.Exception.Message -notmatch 'already a member') { Write-Log "Group $sid : $($_.Exception.Message)" }
    }
  }
}

function Set-StayAwake {
  # Plugged in: never sleep, never hibernate, closing the lid does nothing. Battery settings are left alone.
  & powercfg.exe /change standby-timeout-ac 0 | Out-Null
  & powercfg.exe /change hibernate-timeout-ac 0 | Out-Null
  & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0 | Out-Null
  & powercfg.exe /setactive SCHEME_CURRENT | Out-Null
}

function Set-PcName([string]$Name) {
  if ([string]::IsNullOrWhiteSpace($Name)) { return }
  if ((Get-PendingName) -ieq $Name) { return }
  Rename-Computer -NewName $Name -Force -WarningAction SilentlyContinue | Out-Null
}

# ---------------------------------------------------------------- Tailscale

function Get-TailscaleExe {
  foreach ($p in @("$env:ProgramFiles\Tailscale\tailscale.exe", "${env:ProgramFiles(x86)}\Tailscale\tailscale.exe")) {
    if ($p -and (Test-Path $p)) { return $p }
  }
  return $null
}

function Install-Tailscale {
  if (Get-TailscaleExe) { return }
  $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
  if ($winget) {
    try {
      & $winget.Source install --id Tailscale.Tailscale -e --silent --accept-package-agreements --accept-source-agreements | Out-Null
    } catch { Write-Log "winget Tailscale: $($_.Exception.Message)" }
  }
  if (Get-TailscaleExe) { return }
  # Fallback: the official installer straight from Tailscale.
  $arch = 'amd64'
  if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { $arch = 'arm64' }
  $msi = Join-Path $env:TEMP "tailscale-setup-$arch.msi"
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  Invoke-WebRequest -Uri "https://pkgs.tailscale.com/stable/tailscale-setup-latest-$arch.msi" -OutFile $msi -UseBasicParsing
  $sig = Get-AuthenticodeSignature -FilePath $msi
  if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Tailscale') {
    Remove-Item $msi -Force -ErrorAction SilentlyContinue
    throw 'The Tailscale installer did not pass its signature check, so it was not installed.'
  }
  Start-Process -FilePath msiexec.exe -ArgumentList "/i `"$msi`" /qn /norestart" -Wait
  Remove-Item $msi -Force -ErrorAction SilentlyContinue
  if (-not (Get-TailscaleExe)) { throw 'Tailscale could not be installed. Install it from https://tailscale.com/download and run: rdp-access repair' }
}

function Start-TailscaleService {
  try {
    $svc = Get-Service -Name Tailscale -ErrorAction Stop
    Set-Service -Name Tailscale -StartupType Automatic
    if ($svc.Status -ne 'Running') { Start-Service -Name Tailscale }
  } catch { Write-Log "Tailscale service: $($_.Exception.Message)" }
}

function Get-TailscaleState {
  $exe = Get-TailscaleExe
  $r = @{ installed = $false; state = 'NotInstalled'; ip = ''; dns = '' }
  if (-not $exe) { return $r }
  $r.installed = $true
  try {
    $j = (& $exe status --json 2>$null | Out-String) | ConvertFrom-Json
    $r.state = [string]$j.BackendState
    if ($j.Self) {
      if ($j.Self.TailscaleIPs) { $r.ip = [string]($j.Self.TailscaleIPs | Where-Object { $_ -notmatch ':' } | Select-Object -First 1) }
      if ($j.Self.DNSName) { $r.dns = ([string]$j.Self.DNSName).TrimEnd('.') }
    }
  } catch { $r.state = 'Unknown' }
  return $r
}

function Start-TailscaleLogin {
  # Starts "tailscale up" in the background and returns the sign-in link it prints, if one is needed.
  $exe = Get-TailscaleExe
  if (-not $exe) { return '' }
  $out = Join-Path $env:TEMP 'rdp-access-ts-out.txt'
  $err = Join-Path $env:TEMP 'rdp-access-ts-err.txt'
  Remove-Item $out, $err -Force -ErrorAction SilentlyContinue
  Start-Process -FilePath $exe -ArgumentList 'up --unattended' -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError $err | Out-Null
  for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    $text = ''
    foreach ($f in @($out, $err)) { if (Test-Path $f) { $text += (Get-Content $f -Raw -ErrorAction SilentlyContinue) } }
    if ($text -match '(https://login\.tailscale\.com/\S+)') { return $Matches[1] }
    if ((Get-TailscaleState).state -eq 'Running') { return '' }
  }
  return ''
}

# ---------------------------------------------------------------- RustDesk (Windows Home only)

# Windows Home has no Remote Desktop host, so on Home the laptop is reached with RustDesk instead:
# free, open source, runs as a Windows service, and uses the same saved password.

function Invoke-Timed([string]$File, [string[]]$Arguments, [int]$Seconds) {
  # Runs a program hidden and waits for that program only (not for helpers it leaves running), up to a time limit.
  $p = Start-Process -FilePath $File -ArgumentList $Arguments -PassThru -WindowStyle Hidden
  if (-not $p.WaitForExit($Seconds * 1000)) { Write-Log "Still running after $Seconds s: $(Split-Path $File -Leaf) $($Arguments[0])" }
}

function Get-RustDeskExe {
  $p = Join-Path $env:ProgramFiles 'RustDesk\rustdesk.exe'
  if (Test-Path $p) { return $p }
  return $null
}

function Install-RustDesk {
  if (Get-RustDeskExe) { return }
  $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
  if ($winget) {
    try {
      & $winget.Source install --id RustDesk.RustDesk -e --silent --accept-package-agreements --accept-source-agreements | Out-Null
    } catch { Write-Log "winget RustDesk: $($_.Exception.Message)" }
  }
  if (Get-RustDeskExe) { return }
  # Fallback: the official installer from RustDesk's GitHub releases.
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $url = ''
  try {
    # The "latest" page redirects to the newest version; no API (and no API limit) involved.
    $req = [Net.HttpWebRequest]::Create('https://github.com/rustdesk/rustdesk/releases/latest')
    $req.AllowAutoRedirect = $false
    $req.UserAgent = 'rdp-access-windows'
    $resp = $req.GetResponse()
    $loc = [string]$resp.Headers['Location']
    $resp.Close()
    if ($loc -match '/tag/([0-9][0-9A-Za-z.\-]*)$') {
      $ver = $Matches[1]
      $url = "https://github.com/rustdesk/rustdesk/releases/download/$ver/rustdesk-$ver-x86_64.exe"
    }
  } catch { Write-Log "RustDesk latest lookup: $($_.Exception.Message)" }
  if (-not $url) {
    $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/rustdesk/rustdesk/releases/latest' -UseBasicParsing -Headers @{ 'User-Agent' = 'rdp-access-windows' }
    $asset = $rel.assets | Where-Object { $_.name -match '^rustdesk-[0-9.]+-x86_64\.exe$' } | Select-Object -First 1
    if ($asset) { $url = $asset.browser_download_url }
  }
  if (-not $url) { throw 'Could not find the RustDesk installer. Install it from https://rustdesk.com and run: rdp-access repair' }
  $exe = Join-Path $env:TEMP 'rustdesk-setup.exe'
  Invoke-WebRequest -Uri $url -OutFile $exe -UseBasicParsing
  $sig = Get-AuthenticodeSignature -FilePath $exe
  if ($sig.Status -ne 'Valid') {
    Remove-Item $exe -Force -ErrorAction SilentlyContinue
    throw 'The RustDesk installer did not pass its signature check, so it was not installed.'
  }
  Invoke-Timed $exe @('--silent-install') 180
  for ($i = 0; $i -lt 30 -and -not (Get-RustDeskExe); $i++) { Start-Sleep -Seconds 2 }
  Remove-Item $exe -Force -ErrorAction SilentlyContinue
  if (-not (Get-RustDeskExe)) { throw 'RustDesk could not be installed. Install it from https://rustdesk.com and run: rdp-access repair' }
}

function Start-RustDeskService {
  $exe = Get-RustDeskExe
  if (-not $exe) { return }
  if (-not (Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue)) {
    Invoke-Timed $exe @('--install-service') 60
  }
  # Right after an install the service can still be registering, so try for up to a minute.
  $lastError = ''
  for ($i = 0; $i -lt 20; $i++) {
    try {
      $svc = Get-Service -Name 'RustDesk' -ErrorAction Stop
      if ($svc.StartType -ne 'Automatic') { Set-Service -Name 'RustDesk' -StartupType Automatic -ErrorAction Stop }
      if ($svc.Status -ne 'Running') { Start-Service -Name 'RustDesk' -ErrorAction Stop }
      $svc.Refresh()
      if ((Get-Service -Name 'RustDesk').Status -eq 'Running') { return }
    } catch { $lastError = $_.Exception.Message }
    Start-Sleep -Seconds 3
  }
  throw "The RustDesk service did not start. $lastError"
}

function Get-RustDeskId {
  $exe = Get-RustDeskExe
  if (-not $exe) { return '' }
  try {
    $out = Join-Path $env:TEMP 'rdp-access-rustdesk-id.txt'
    Remove-Item $out -Force -ErrorAction SilentlyContinue
    $p = Start-Process -FilePath $exe -ArgumentList '--get-id' -PassThru -WindowStyle Hidden -RedirectStandardOutput $out
    if (-not $p.WaitForExit(20000)) { try { $p.Kill() } catch { } }
    $id = ''
    if (Test-Path $out) { $id = ((Get-Content $out -Raw) -replace '[^0-9]', '') }
    return $id
  } catch { return '' }
}

function Set-RustDesk([string]$Plain, [bool]$Interactive) {
  if ($Interactive) { Install-RustDesk }
  if (-not (Get-RustDeskExe)) { throw 'RustDesk is not installed yet. Run: rdp-access repair' }
  Start-RustDeskService
  # Same password as the one saved on the settings page; set again on every run so it cannot drift.
  Invoke-Timed (Get-RustDeskExe) @('--password', $Plain) 30
}

# ---------------------------------------------------------------- self-heal task and install

function Register-HealTask {
  $script = Join-Path $AppDir 'rdp-access.ps1'
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" heal"
  $t1 = New-ScheduledTaskTrigger -AtStartup
  $t2 = New-ScheduledTaskTrigger -Daily -At '09:00'
  $t3 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 1)
  $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2, $t3) -Principal $principal -Settings $settings -Force | Out-Null
}

function Install-App {
  # Copies the program out of the cloned folder so it keeps working even if that folder is deleted.
  New-Item -ItemType Directory -Path $AppDir -Force | Out-Null
  if ($PSScriptRoot -ine $AppDir) {
    Copy-Item -Path (Join-Path $PSScriptRoot '*') -Destination $AppDir -Recurse -Force
  }
  Lock-DataDir
  $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
  if (($machinePath -split ';') -notcontains $AppDir) {
    [Environment]::SetEnvironmentVariable('Path', ($machinePath.TrimEnd(';') + ';' + $AppDir), 'Machine')
  }
  Register-HealTask
}

# ---------------------------------------------------------------- apply / status

function Invoke-Apply($Cfg, [bool]$Interactive) {
  # Enforces everything in the saved settings. Returns a list of problems (empty when all is well).
  $problems = @()
  $plain = Unprotect-Text $Cfg.pwEnc
  try { Set-RdpUser $Cfg.user $plain ([bool]$Cfg.makeAdmin) } catch { $problems += "User: $($_.Exception.Message)" }
  try { Set-StayAwake } catch { $problems += "Power: $($_.Exception.Message)" }
  try { Set-PcName $Cfg.computerName } catch { $problems += "Laptop name: $($_.Exception.Message)" }
  if (Test-HomeEdition) {
    try { Set-RustDesk $plain $Interactive } catch { $problems += "RustDesk: $($_.Exception.Message)" }
  } else {
    try { Set-RdpOn } catch { $problems += "Remote Desktop: $($_.Exception.Message)" }
  }
  if ($Cfg.tailscale -and -not (Test-HomeEdition)) {
    try {
      if ($Interactive) { Install-Tailscale }
      Start-TailscaleService
    } catch { $problems += "Tailscale: $($_.Exception.Message)" }
  }
  return $problems
}

function Get-Status {
  $cfg = Get-Config
  $items = @()
  $isHome = Test-HomeEdition
  $ts = Get-ItemProperty -Path $TsKey
  $rdpOn = ($ts.fDenyTSConnections -eq 0)
  $svc = Get-Service -Name TermService -ErrorAction SilentlyContinue
  $fw = $false
  try { $fw = [bool](Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop | Where-Object { $_.Enabled -eq 'True' }) } catch { }
  $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

  $editionDetail = Get-EditionId
  $rustId = ''
  if ($isHome) {
    $editionDetail += ' - Home has no Remote Desktop host, so this laptop is reached with RustDesk'
    $rsvc = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
    $rustId = Get-RustDeskId
    $items += @{ name = 'Windows edition'; ok = $true; detail = $editionDetail }
    $items += @{ name = 'RustDesk installed'; ok = [bool](Get-RustDeskExe); detail = '' }
    $items += @{ name = 'RustDesk service running'; ok = [bool]($rsvc -and $rsvc.Status -eq 'Running'); detail = '' }
    $items += @{ name = 'RustDesk ID ready'; ok = [bool]$rustId; detail = $rustId }
  } else {
    $items += @{ name = 'Windows edition'; ok = $true; detail = $editionDetail }
    $items += @{ name = 'Remote Desktop switched on'; ok = $rdpOn; detail = '' }
    $items += @{ name = 'Remote Desktop service running'; ok = [bool]($svc -and $svc.Status -eq 'Running'); detail = '' }
    $items += @{ name = 'Firewall allows Remote Desktop'; ok = $fw; detail = '' }
  }

  if ($cfg) {
    $u = Get-LocalUser -Name $cfg.user -ErrorAction SilentlyContinue
    $userOk = ($u -and $u.Enabled)
    $pwOk = $false
    if ($userOk) { $pwOk = Test-Credential $cfg.user (Unprotect-Text $cfg.pwEnc) }
    $items += @{ name = "User '$($cfg.user)' exists and is enabled"; ok = [bool]$userOk; detail = '' }
    $items += @{ name = 'Saved password still works'; ok = $pwOk; detail = '' }
  } else {
    $items += @{ name = 'Name and password saved'; ok = $false; detail = 'Not set yet. Run: rdp-access gui' }
  }

  $pending = Test-PendingRename
  $nameDetail = "Now: $env:COMPUTERNAME"
  if ($pending) { $nameDetail += ". Becomes '$(Get-PendingName)' after a restart." }
  $items += @{ name = 'Laptop name'; ok = (-not $pending); detail = $nameDetail }
  $items += @{ name = 'Self-heal task installed'; ok = [bool]($task -and $task.State -ne 'Disabled'); detail = 'Runs at startup, every hour and daily at 09:00' }

  $t = Get-TailscaleState
  $wantTs = ($cfg -and $cfg.tailscale -and -not $isHome)
  if ($wantTs) {
    $items += @{ name = 'Tailscale installed'; ok = $t.installed; detail = '' }
    $tsDetail = $t.ip
    if ($t.state -ne 'Running') { $tsDetail = 'Sign-in needed. Run: rdp-access gui' }
    $items += @{ name = 'Tailscale signed in and connected'; ok = ($t.state -eq 'Running'); detail = $tsDetail }
  }

  $connect = @{ sameNetwork = $env:COMPUTERNAME; anywhere = ''; user = ''; rustdeskId = $rustId }
  if ($pending) { $connect.sameNetwork = Get-PendingName }
  if ($t.state -eq 'Running') { if ($t.dns) { $connect.anywhere = $t.dns } else { $connect.anywhere = $t.ip } }
  if ($cfg) { $connect.user = $cfg.user }

  return @{
    configured     = [bool]$cfg
    items          = $items
    rebootNeeded   = $pending
    tailscaleNeeded = [bool]$wantTs
    tailscaleState = $t.state
    isHome         = $isHome
    connect        = $connect
    config         = @{
      computerName = $(if ($cfg) { $cfg.computerName } else { $env:COMPUTERNAME })
      user         = $(if ($cfg) { $cfg.user } else { '' })
      makeAdmin    = $(if ($cfg) { [bool]$cfg.makeAdmin } else { $true })
      tailscale    = $(if ($cfg) { [bool]$cfg.tailscale } else { $true })
      hasPassword  = [bool]$cfg
    }
  }
}

function Show-Status {
  $s = Get-Status
  Write-Host ''
  Write-Host 'rdp-access-windows' -ForegroundColor Cyan
  Write-Host '------------------'
  foreach ($i in $s.items) {
    $mark = '[ OK ]'; $color = 'Green'
    if (-not $i.ok) { $mark = '[FIX ]'; $color = 'Yellow' }
    $line = "$mark $($i.name)"
    if ($i.detail) { $line += "  ($($i.detail))" }
    Write-Host $line -ForegroundColor $color
  }
  Write-Host ''
  Write-Host ("Restart needed:   {0}" -f $(if ($s.rebootNeeded) { 'YES - restart this laptop once' } else { 'no' }))
  Write-Host ("Tailscale needed: {0}" -f $(if ($s.tailscaleNeeded) { 'yes (to connect from another network)' } elseif ($s.isHome) { 'no (RustDesk connects from anywhere by itself)' } else { 'no (same Wi-Fi / office network only)' }))
  Write-Host ''
  if ($s.isHome) {
    Write-Host 'This is Windows Home. Connect with the RustDesk app (Mac, Windows, phone) from https://rustdesk.com :'
    Write-Host "  RustDesk ID           : $($s.connect.rustdeskId)"
    Write-Host '  Password              : the saved one (run "rdp-access gui" and press Show)'
    if ($s.connect.user) { Write-Host "  Windows sign-in       : $($s.connect.user), same password" }
  } else {
    Write-Host 'Connect with the Windows App (Mac) or Remote Desktop Connection (Windows):'
    Write-Host "  PC name, same network : $($s.connect.sameNetwork)"
    if ($s.connect.anywhere) { Write-Host "  PC name, anywhere     : $($s.connect.anywhere)   (the other device must be signed in to the same Tailscale account)" }
    if ($s.connect.user) { Write-Host "  User name             : $($s.connect.user)" }
    Write-Host '  Password              : run "rdp-access gui" and press Show'
  }
  Write-Host ''
  Write-Host 'Commands: rdp-access gui | status | repair | off | uninstall'
}

# ---------------------------------------------------------------- local settings page

function Send-Response($Ctx, [int]$Code, [string]$Type, [string]$Body) {
  $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
  $Ctx.Response.StatusCode = $Code
  $Ctx.Response.ContentType = $Type
  $Ctx.Response.Headers['Cache-Control'] = 'no-store'
  $Ctx.Response.ContentLength64 = $bytes.Length
  $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  $Ctx.Response.OutputStream.Close()
}

function Read-Body($Ctx) {
  $reader = New-Object IO.StreamReader($Ctx.Request.InputStream, [Text.Encoding]::UTF8)
  $text = $reader.ReadToEnd()
  $reader.Close()
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }
  return ($text | ConvertFrom-Json)
}

function Save-FromPage($Body) {
  $old = Get-Config
  $name = ([string]$Body.computerName).Trim()
  $user = ([string]$Body.user).Trim()
  $pass = [string]$Body.password
  if ($name -notmatch '^[A-Za-z0-9-]{1,15}$' -or $name -match '^[0-9]+$' -or $name.StartsWith('-') -or $name.EndsWith('-')) {
    return @{ ok = $false; error = 'Laptop name: 1 to 15 characters, letters, numbers and hyphens only (not only numbers).' }
  }
  if ($user -notmatch '^[A-Za-z0-9._ -]{1,20}$') {
    return @{ ok = $false; error = 'User name: 1 to 20 characters, letters, numbers, dot, underscore, hyphen or space.' }
  }
  if ([string]::IsNullOrEmpty($pass)) {
    if ($old -and $old.user -eq $user) { $pass = Unprotect-Text $old.pwEnc }
    else { return @{ ok = $false; error = 'Enter a password.' } }
  }
  if ($pass.Length -lt 8) { return @{ ok = $false; error = 'Password must be at least 8 characters.' } }

  $cfg = [pscustomobject]@{
    computerName = $name
    user         = $user
    pwEnc        = (Protect-Text $pass)
    makeAdmin    = [bool]$Body.makeAdmin
    tailscale    = [bool]$Body.tailscale
    savedAt      = (Get-Date -Format 's')
  }
  try { Set-RdpUser $user $pass ([bool]$Body.makeAdmin) } catch {
    return @{ ok = $false; error = "Windows did not accept this user or password: $($_.Exception.Message)" }
  }
  Save-Config $cfg
  $problems = @(Invoke-Apply $cfg $true)
  $loginUrl = ''
  if ($cfg.tailscale -and -not (Test-HomeEdition) -and (Get-TailscaleExe) -and ((Get-TailscaleState).state -ne 'Running')) {
    $loginUrl = Start-TailscaleLogin
  }
  Write-Log "Settings saved from the page. Problems: $($problems.Count)"
  return @{ ok = $true; problems = $problems; tailscaleLoginUrl = $loginUrl }
}

function Start-Gui {
  $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
  $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
  $token = [Guid]::NewGuid().ToString('N')
  # The three RDPACCESS_TEST_* settings exist only so the automated tests can drive this page.
  if ($env:RDPACCESS_TEST_PORT) { $port = [int]$env:RDPACCESS_TEST_PORT }
  if ($env:RDPACCESS_TEST_TOKEN) { $token = $env:RDPACCESS_TEST_TOKEN }
  $base = "http://127.0.0.1:$port/"
  $listener = New-Object Net.HttpListener
  $listener.Prefixes.Add($base)
  $listener.Start()
  $url = "$base$token/"
  Write-Host ''
  Write-Host "Settings page: $url"
  Write-Host 'It only works on this laptop. This window closes the page when you are done (or press Ctrl+C).'
  if ($env:RDPACCESS_TEST_NOBROWSER -ne '1') { Start-Process $url }
  $html = Get-Content -Path (Join-Path $PSScriptRoot 'gui.html') -Raw -Encoding UTF8
  $lastHit = Get-Date
  $done = $false
  try {
    while (-not $done) {
      $async = $listener.BeginGetContext($null, $null)
      while (-not $async.AsyncWaitHandle.WaitOne(1000)) {
        if (((Get-Date) - $lastHit).TotalMinutes -gt 30) { $done = $true; break }
      }
      if ($done) { break }
      $ctx = $listener.EndGetContext($async)
      $lastHit = Get-Date
      try {
        $path = $ctx.Request.Url.AbsolutePath
        $hostOk = ($ctx.Request.Headers['Host'] -eq "127.0.0.1:$port")
        if (-not $hostOk -or -not $path.StartsWith("/$token/")) { Send-Response $ctx 404 'text/plain' 'Not found'; continue }
        $route = $path.Substring($token.Length + 2)
        $method = $ctx.Request.HttpMethod
        if ($method -eq 'GET' -and $route -eq '') { Send-Response $ctx 200 'text/html; charset=utf-8' $html }
        elseif ($method -eq 'GET' -and $route -eq 'state') { Send-Response $ctx 200 'application/json' ((Get-Status) | ConvertTo-Json -Depth 6) }
        elseif ($method -eq 'POST' -and $route -eq 'reveal') {
          $c = Get-Config
          $pw = ''
          if ($c) { $pw = Unprotect-Text $c.pwEnc }
          Send-Response $ctx 200 'application/json' (@{ password = $pw } | ConvertTo-Json)
        }
        elseif ($method -eq 'POST' -and $route -eq 'save') {
          $result = Save-FromPage (Read-Body $ctx)
          Send-Response $ctx 200 'application/json' ($result | ConvertTo-Json -Depth 6)
        }
        elseif ($method -eq 'POST' -and $route -eq 'tailscale-login') {
          Send-Response $ctx 200 'application/json' (@{ url = (Start-TailscaleLogin) } | ConvertTo-Json)
        }
        elseif ($method -eq 'POST' -and $route -eq 'close') { Send-Response $ctx 200 'application/json' '{"ok":true}'; $done = $true }
        else { Send-Response $ctx 404 'text/plain' 'Not found' }
      } catch {
        try { Send-Response $ctx 500 'application/json' (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json) } catch { }
      }
    }
  } finally {
    $listener.Stop(); $listener.Close()
  }
}

# ---------------------------------------------------------------- commands

if ($Command -ne 'status' -and -not (Test-Admin)) {
  Write-Host 'This command needs administrator rights. Use "rdp-access" from the Start menu or a terminal; it asks for them by itself.' -ForegroundColor Yellow
  exit 1
}

switch ($Command.ToLower()) {
  'setup' {
    Write-Host 'Installing rdp-access-windows...'
    Install-App
    $cfg = Get-Config
    if ($cfg) {
      Write-Host 'Settings already saved on this laptop. Re-applying them (the settings page is not opened again).'
      $problems = @(Invoke-Apply $cfg $true)
      foreach ($p in $problems) { Write-Host "  ! $p" -ForegroundColor Yellow }
      Show-Status
    } else {
      Write-Host 'First run: opening the settings page for the laptop name, user name and password.'
      & (Join-Path $AppDir 'rdp-access.ps1') gui
      Show-Status
    }
  }
  'gui' { Start-Gui }
  'status' {
    if (Test-Admin) { Show-Status } else {
      Write-Host 'Run "rdp-access status" (it asks for administrator rights) to see the full status.' -ForegroundColor Yellow
    }
  }
  'repair' {
    Install-App
    $cfg = Get-Config
    if (-not $cfg) { Write-Host 'Nothing saved yet. Run: rdp-access gui' -ForegroundColor Yellow; break }
    $problems = @(Invoke-Apply $cfg $true)
    foreach ($p in $problems) { Write-Host "  ! $p" -ForegroundColor Yellow }
    Write-Log "Manual repair. Problems: $($problems.Count)"
    Show-Status
  }
  'heal' {
    # Run by the scheduled task as SYSTEM. Quiet; writes to heal.log.
    $cfg = Get-Config
    if (-not $cfg) { Write-Log 'Heal: nothing saved yet.'; break }
    $problems = @(Invoke-Apply $cfg $false)
    if ($problems.Count -eq 0) { Write-Log 'Heal: all good.' } else { foreach ($p in $problems) { Write-Log "Heal: $p" } }
  }
  'off' {
    Set-RdpOff
    Disable-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Out-Null
    Write-Log 'Turned off by command.'
    Write-Host 'Remote Desktop is off and self-heal is paused. Run "rdp-access repair" to turn it back on.'
  }
  'uninstall' {
    Set-RdpOff
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $newPath = (($machinePath -split ';') | Where-Object { $_ -and $_ -ine $AppDir }) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $newPath, 'Machine')
    Remove-Item -Path $ConfigFile -Force -ErrorAction SilentlyContinue
    Write-Host 'Removed: Remote Desktop off, self-heal task deleted, saved name and password deleted.'
    Write-Host "The Windows user, Tailscale and the folder $DataDir are left in place; remove them by hand if you want."
  }
  default {
    Write-Host 'Commands: rdp-access gui | status | repair | off | uninstall'
  }
}
