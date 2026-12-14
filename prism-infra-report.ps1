# OneView Prism: Connect Tel Hub -> Infra report script for Windows Server (docs/connecttel-hub-infra.md,
# infra/agent/README.md -> Windows Server).
#
# The Windows twin of prism-infra-report.sh. Runs on a Windows server, collects what the server knows about itself and
# posts it to Prism with this server's own key. Needs only Windows PowerShell 5.1 (built into Windows Server 2016 and
# later); nothing to install. Written and tried on Windows Server 2019 (PowerShell 5.1, not elevated).
#
# It sends: hostname, IPv4 addresses, OS name and version (and its end of life for Windows Server), the NT build, when
# the server last started, and the versions of OpenSSH, OpenSSL, Java, IIS, Apache Tomcat, Microsoft SQL Server and any
# installed programs matching EXTRA_SOFTWARE_PATTERNS (default "Mitel*"), each with a short note of where the version
# came from. It never sends passwords, keys, tokens, users, paths, files or logs, and Prism refuses a report that
# tries. It reads only; it changes nothing on the server and needs no administrator rights.
#
# Not in this version: Users And Access (the Linux script's second report).
#
# Settings, from the environment or C:\ProgramData\PrismInfra\prism-infra.conf (KEY=value lines, read as text, never
# run; only Administrators and SYSTEM should be able to read it):
#   PRISM_INFRA_URL          Prism's report address (Connect Tel Hub -> Infra shows it), https only
#   PRISM_INFRA_KEY          this server's key (ivk_...), from Infra -> the server -> New Key
#   PRISM_INFRA_SSH_HOST     optional: the name or address people connect to, shown in Prism
#   EXTRA_SOFTWARE_PATTERNS  optional: installed-program name patterns to report, space separated, one row each
#                            (default "Mitel*"), e.g. "Mitel* Apache* Veeam*"
#
# Usage: prism-infra-report.ps1 [-Print] [-Config FILE] [-Version]
#   -Print    print the report (JSON) instead of sending it; needs no settings and sends nothing
# Quiet when it works; a message on stderr and exit code 1 when it doesn't.

[CmdletBinding()]
param(
  [switch]$Print,
  [string]$Config = "$env:ProgramData\PrismInfra\prism-infra.conf",
  [switch]$Version
)

$ScriptVersion = "1.0.0"
if ($Version) { Write-Output $ScriptVersion; exit 0 }

$ErrorActionPreference = "Stop"
$MaxComponents = 200
$Invariant = [Globalization.CultureInfo]::InvariantCulture

function Fail([string]$Message) {
  [Console]::Error.WriteLine("prism-infra-report: $Message")
  exit 1
}

# One setting: the environment first, else the config file (read as text, never run).
function Get-Setting([string]$Name) {
  $v = [Environment]::GetEnvironmentVariable($Name)
  if ($v) { return $v.Trim() }
  if (Test-Path -LiteralPath $Config) {
    $found = ""
    foreach ($line in (Get-Content -LiteralPath $Config -ErrorAction SilentlyContinue)) {
      if ($line -match "^\s*$([regex]::Escape($Name))\s*=\s*(.*)$") {
        $found = $Matches[1].Trim()
        if ($found -match '^"(.*)"$' -or $found -match "^'(.*)'$") { $found = $Matches[1] }
      }
    }
    return $found
  }
  return ""
}

# A value cut for the report: control characters dropped (tabs and line breaks become spaces, runs of spaces one),
# trimmed, cut to $Max characters.
function Clean([string]$Text, [int]$Max) {
  if ($null -eq $Text) { return "" }
  $s = $Text -replace "[\t\r\n]", " "
  $s = $s -replace "[\x00-\x1F\x7F]", ""
  $s = ($s -replace " {2,}", " ").Trim()
  if ($s.Length -gt $Max) { $s = $s.Substring(0, $Max).Trim() }
  return $s
}

# A program's output, errors included, as lines of text. Native programs write their version to stderr (ssh -V, java
# -version), which PowerShell 5.1 turns into errors; here they're just text. Never throws, empty when it can't run.
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
  $ErrorActionPreference = "Continue"
  try {
    $cmd = Get-Command $Exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { return @() }
    $out = & $cmd.Source @Arguments 2>&1 | ForEach-Object { "$_" }
    return @($out)
  } catch {
    return @()
  }
}

$Components = New-Object System.Collections.ArrayList
$Seen = @{}
# Name, current version, where it came from (a command's output or a registry value, never a path), end of life.
function Add-Component([string]$Name, [string]$Current, [string]$Notes = "", [string]$Eol = "") {
  $n = Clean $Name 80
  $c = Clean $Current 120
  if (-not $n -or -not $c) { return }
  if ($Components.Count -ge $MaxComponents) { return }
  $sig = "$($n.ToLowerInvariant())|$c"
  if ($Seen.ContainsKey($sig)) { return }
  $Seen[$sig] = $true
  $item = [ordered]@{ name = $n; current = $c }
  $note = Clean $Notes 300
  if ($note) { $item["notes"] = $note }
  if ($Eol -match '^\d{4}-\d{2}-\d{2}$') { $item["eol"] = $Eol }
  [void]$Components.Add($item)
}

# ------------------------------------------------------------------ the server

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$cs = Get-CimInstance -ClassName Win32_ComputerSystem

# The name: the server's full DNS name when it has one, else its short name. Letters, numbers, dots and dashes only.
$hostName = $env:COMPUTERNAME
try {
  $dns = [Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName
  if ($dns) { $hostName = $dns }
} catch { }
$hostName = (($hostName -replace "[^A-Za-z0-9._-]", "").ToLowerInvariant())
if (-not $hostName) { Fail "couldn't work out this server's name" }

$osName = Clean ($os.Caption -replace "^Microsoft\s+", "") 80
$osVersion = Clean ([string]$os.Version) 40

# The NT version with its update revision, e.g. 10.0.17763.8276 (the "kernel").
$ubr = $null
try { $ubr = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -ErrorAction Stop).UBR } catch { }
$ntVersion = $osVersion
if ($null -ne $ubr) { $ntVersion = "$osVersion.$ubr" }
$kernel = "Windows NT $ntVersion"

# When it last started, in UTC (never the server's local time).
$restarted = ""
if ($os.LastBootUpTime) {
  $restarted = $os.LastBootUpTime.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", $Invariant)
}

# IPv4 addresses (not loopback or link-local), at most 32.
$ips = @()
try {
  $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | ForEach-Object { $_.IPAddress })
} catch {
  $ips = @([Net.Dns]::GetHostAddresses($env:COMPUTERNAME) | Where-Object { $_.AddressFamily -eq "InterNetwork" } | ForEach-Object { $_.ToString() })
}
$ips = @($ips | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -notlike "127.*" -and $_ -notlike "169.254.*" } | Select-Object -Unique | Select-Object -First 32)

$sshHost = (Get-Setting "PRISM_INFRA_SSH_HOST") -replace "[^A-Za-z0-9._:-]", ""
if ($sshHost.Length -gt 253) { $sshHost = $sshHost.Substring(0, 253) }

# ------------------------------------------------------------------ components

# Windows Server's own end of support (Microsoft's lifecycle dates), by the release in the name or the build.
$osEol = ""
if ($osName -match "Server") {
  $eolByRelease = @{
    "2025" = "2034-10-10"; "2022" = "2031-10-14"; "2019" = "2029-01-09"; "2016" = "2027-01-12"
    "2012 R2" = "2023-10-10"; "2012" = "2023-10-10"; "2008 R2" = "2020-01-14"
  }
  foreach ($release in @("2012 R2", "2008 R2", "2025", "2022", "2019", "2016", "2012")) {
    if ($osName -match [regex]::Escape($release)) { $osEol = $eolByRelease[$release]; break }
  }
}
Add-Component $osName $osVersion "Win32_OperatingSystem reports build $($os.BuildNumber)" $osEol
Add-Component "Windows NT kernel" $ntVersion "Windows NT $ntVersion"

# OpenSSH (the Windows client; ssh -V writes to stderr): "OpenSSH_for_Windows_9.5p2, LibreSSL 3.8.2".
$line = (Invoke-Native "ssh.exe" @("-V") | Select-Object -First 1)
if ($line -match "OpenSSH_(?:for_Windows_)?([0-9][^ ,]*)") {
  Add-Component "OpenSSH" $Matches[1] "ssh -V reports $line"
}

# OpenSSL, when it's installed: "OpenSSL 3.0.13 30 Jan 2024".
$line = (Invoke-Native "openssl.exe" @("version") | Select-Object -First 1)
if ($line -match "^(\S+)\s+(\S+)") { Add-Component $Matches[1] $Matches[2] "openssl version reports $line" }

# Java: "OpenJDK" when java -version says so (its end of life can then be looked up), else "Java".
$line = (Invoke-Native "java.exe" @("-version") | Select-Object -First 1)
if ($line -match '^[^"]*"([^"]*)"') {
  $javaVersion = $Matches[1]
  $javaName = "Java"
  if ($line -match "^openjdk") { $javaName = "OpenJDK" }
  Add-Component $javaName $javaVersion "java -version reports $line"
}

# IIS: when its service exists, the version of the web server's own program (10.0 on Windows Server 2016 to 2025).
if (Get-Service -Name W3SVC -ErrorAction SilentlyContinue) {
  try {
    $w3wp = Join-Path $env:windir "System32\inetsrv\w3wp.exe"
    $pv = (Get-Item -LiteralPath $w3wp -ErrorAction Stop).VersionInfo.ProductVersion
    if ($pv -match "^(\d+\.\d+)") { Add-Component "Microsoft IIS" $Matches[1] "w3wp.exe reports $pv" }
  } catch { }
}

# Microsoft SQL Server, one row per instance version: the instance's own patch level from the registry (the installed
# programs list only has the installer's first version). The instance's name is never sent.
try {
  $sqlRoot = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server"
  $instances = Get-ItemProperty "$sqlRoot\Instance Names\SQL" -ErrorAction Stop
  $yearByMajor = @{ "17" = "2025"; "16" = "2022"; "15" = "2019"; "14" = "2017"; "13" = "2016"; "12" = "2014"; "11" = "2012"; "10" = "2008" }
  foreach ($prop in $instances.PSObject.Properties) {
    if ($prop.Name -match "^PS(Path|ParentPath|ChildName|Drive|Provider)$") { continue }
    $setup = Get-ItemProperty "$sqlRoot\$($prop.Value)\Setup" -ErrorAction SilentlyContinue
    if (-not $setup) { continue }
    $patch = [string]$setup.PatchLevel
    if (-not $patch) { $patch = [string]$setup.Version }
    if (-not ($patch -match "^(\d+)\.")) { continue }
    $year = $yearByMajor[$Matches[1]]
    $sqlName = "Microsoft SQL Server"
    if ($year) { $sqlName = "Microsoft SQL Server $year" }
    $edition = Clean ([string]$setup.Edition) 60
    $note = "registry reports patch level $patch"
    if ($edition) { $note = "$note, $edition" }
    Add-Component $sqlName $patch $note
  }
} catch { }

# Apache Tomcat from its Windows service's installed program, and any other installed programs the settings ask for.
$patterns = @((Get-Setting "EXTRA_SOFTWARE_PATTERNS") -split "\s+" | Where-Object { $_ })
if ($patterns.Count -eq 0) { $patterns = @("Mitel*") }
if ($patterns -notcontains "Apache Tomcat*") { $patterns += "Apache Tomcat*" }
try {
  $uninstall = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
  )
  $programs = @(Get-ItemProperty $uninstall -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -and $_.DisplayVersion })
  foreach ($p in ($programs | Sort-Object DisplayName)) {
    foreach ($pattern in $patterns) {
      if ($p.DisplayName -like $pattern) {
        $pname = [string]$p.DisplayName
        $pver = [string]$p.DisplayVersion
        # "Mitel CloudLink Daemon version 1.5.0.0" and "1.5.0.0": the version is already in the name, so it's dropped.
        $pname = ($pname -replace "\s+version\s+$([regex]::Escape($pver))\s*$", "")
        Add-Component $pname $pver "installed programs list says $pname $pver"
        break
      }
    }
  }
} catch { }

# ------------------------------------------------------------------ the report

$report = [ordered]@{
  scriptVersion = $ScriptVersion
  hostname      = $hostName
  ips           = [string[]]$ips
}
if ($sshHost) { $report["sshHost"] = $sshHost }
$report["osName"] = $osName
$report["osVersion"] = $osVersion
$report["kernel"] = Clean $kernel 120
if ($restarted) { $report["restarted"] = $restarted }
$report["components"] = $Components.ToArray()

# -InputObject, so a one-item list stays a list (piping would flatten it).
$json = ConvertTo-Json -InputObject $report -Depth 5 -Compress

if ($Print) {
  Write-Output $json
  exit 0
}

# ------------------------------------------------------------------ send it

$url = Get-Setting "PRISM_INFRA_URL"
$key = Get-Setting "PRISM_INFRA_KEY"
if (-not $url) { Fail "PRISM_INFRA_URL isn't set (environment or $Config)" }
if (-not $key) { Fail "PRISM_INFRA_KEY isn't set (environment or $Config)" }
if ($key -notlike "ivk_*") { Fail "PRISM_INFRA_KEY doesn't look like a Prism server key (ivk_...)" }
if ($key -notmatch '^ivk_[A-Za-z0-9_-]+$') { Fail "PRISM_INFRA_KEY has characters a key can't have" }
# The key only ever goes over HTTPS (plain http only to this computer, for testing).
if (($url -notlike "https://*") -and ($url -notmatch '^http://(127\.0\.0\.1|localhost):')) {
  Fail "PRISM_INFRA_URL must start with https://"
}

# Warn when the settings file can be read by everyone (the key is in it).
if (Test-Path -LiteralPath $Config) {
  try {
    $open = @((Get-Acl -LiteralPath $Config).Access | Where-Object {
        $_.AccessControlType -eq "Allow" -and
        $_.IdentityReference.Value -match "^(Everyone|BUILTIN\\Users|NT AUTHORITY\\Authenticated Users)$" -and
        ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData)
      })
    if ($open.Count -gt 0) {
      [Console]::Error.WriteLine("prism-infra-report: warning: $Config can be read by other users; see the README (Windows Server, step 2)")
    }
  } catch { }
}

$url = $url.TrimEnd("/")
if ($url -like "*/report") { $url = $url.Substring(0, $url.Length - 7) }

# Windows PowerShell 5.1 may not use TLS 1.2 by itself on an older server.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

$bytes = [Text.Encoding]::UTF8.GetBytes($json)
$headers = @{ Authorization = "Bearer $key" }
$code = 0
$body = ""
# Up to three tries, 5 seconds apart, only when Prism couldn't be reached or answered 5xx (never a refusal).
for ($try = 1; $try -le 3; $try++) {
  $code = 0
  $body = ""
  try {
    $resp = Invoke-WebRequest -Uri "$url/report" -Method Post -Headers $headers -ContentType "application/json" `
      -Body $bytes -UseBasicParsing -TimeoutSec 30
    $code = [int]$resp.StatusCode
    $body = [string]$resp.Content
  } catch {
    $webResponse = $_.Exception.Response
    if ($webResponse) {
      $code = [int]$webResponse.StatusCode
      try {
        $reader = New-Object IO.StreamReader($webResponse.GetResponseStream())
        $body = $reader.ReadToEnd()
        $reader.Close()
      } catch { }
    }
  }
  if (($code -eq 0 -or $code -ge 500) -and $try -lt 3) { Start-Sleep -Seconds 5; continue }
  break
}

switch -Regex ($code) {
  "^200$" { exit 0 }
  # Another report from this server landed less than a minute ago (a restart and the hourly run together): nothing to do.
  # Any other 429 (AWS busy) is a failure, so it's never mistaken for a report that was saved.
  "^429$" {
    if ($body -like "*One report a minute*") { exit 0 }
    Fail "Prism is busy (429); the report wasn't saved. It'll be sent again on the next run."
  }
  "^0$" { Fail "couldn't reach Prism ($url)" }
  "^401$" { Fail "Prism refused the key (401): it may have been replaced or the server retired. Get a new key from Connect Tel Hub -> Infra." }
  default {
    $detail = $body
    if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
    Fail "Prism answered ${code}: $detail"
  }
}
