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
# Posture (2.0.0): after the facts, a second report to <address>posture when Prism's answer to the facts says one is due
# (about once a day) or with -Posture: the build, installed updates and when, pending updates from Windows Update's own
# search (search only, never a download or install), the reboot-pending signals, installed programs, SQL Server builds,
# every Java runtime (its folder and owning program), what listens, each TLS port's certificate and protocols, and the
# hygiene facts (Defender, firewall, SMBv1, RDP and NLA, time sync, free disk, SQL backups). The local Administrators'
# names only with ACCESS_ENABLED=1. Run as SYSTEM for the full picture; what needs more rights is left out.
#
# Not in this version: Users And Access (the Linux script's other report).
#
# Settings, from the environment or C:\ProgramData\PrismInfra\prism-infra.conf (KEY=value lines, read as text, never
# run; only Administrators and SYSTEM should be able to read it):
#   PRISM_INFRA_URL          Prism's report address (Connect Tel Hub -> Infra shows it), https only
#   PRISM_INFRA_KEY          this server's key (ivk_...), from Infra -> the server -> New Key
#   PRISM_INFRA_SSH_HOST     optional: the name or address people connect to, shown in Prism
#   EXTRA_SOFTWARE_PATTERNS  optional: installed-program name patterns to report, space separated, one row each
#                            (default "Mitel*"), e.g. "Mitel* Apache* Veeam*"
#   POSTURE_ENABLED          optional: 0 never sends the posture report (it's on otherwise)
#   ACCESS_ENABLED           optional: 1 puts the local Administrators' names in the posture report
#   PRISM_INFRA_UPDATE_REPO  optional: owner/repo of the public copy of this script. Set, the script updates itself when
#                            someone presses Update Script in Prism (2.1.0); unset, it never does
#
# Update Script (2.1.0): when Prism's answer to the facts offers a newer version ("update": version and sha256), and
# PRISM_INFRA_UPDATE_REPO is set, the script fetches that version's tag from the public copy on raw.githubusercontent.com
# (the repository named in this server's own settings, never an address from Prism), checks its sha256 against Prism's,
# its version line and that PowerShell can parse it, and only then writes it over itself (the file keeps its own
# permissions). It never downgrades, never runs the new file in this run, and changes nothing else.
#
# Usage: prism-infra-report.ps1 [-Print] [-PrintPosture] [-Posture] [-Config FILE] [-Version]
#   -Print         print the report (JSON) instead of sending it; needs no settings and sends nothing
#   -PrintPosture  print only what the posture report would send; needs no settings and sends nothing
#   -Posture       send the posture report on this run, whether or not Prism says it's due
# Quiet when it works; a message on stderr and exit code 1 when it doesn't.

[CmdletBinding()]
param(
  [switch]$Print,
  [switch]$PrintPosture,
  [switch]$Posture,
  [string]$Config = "$env:ProgramData\PrismInfra\prism-infra.conf",
  [switch]$Version
)

$ScriptVersion = "2.1.0"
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

# ------------------------------------------------------------------ posture (2.0.0)
#
# Read-only (docs/connecttel-hub-infra.md -> Patch And Security; the shape is amplify/shared/infra-posture.ts). The only
# outside contact is Windows Update's own search (IsInstalled=0), in a background job stopped after 180 seconds: nothing
# is downloaded or installed. Each step is quiet when it fails (its field null, never guessed). The search runs while the
# rest is collected, so the whole report takes about three minutes at most.

$PostureSeconds = 240
$SearchSeconds = 180
$JavaSeconds = 45
$TlsSeconds = 60
$MaxHotfixes = 400
$MaxPending = 300
$MaxPrograms = 1500
$MaxSql = 20
$MaxJava = 40
$MaxListeners = 400
$MaxTls = 40
$MaxDisks = 40
$MaxAccounts = 50

function Test-PostureEnabled { return ((Get-Setting "POSTURE_ENABLED") -ne "0") }
function Test-AccessEnabled { return ((Get-Setting "ACCESS_ENABLED") -eq "1") }

function ConvertTo-IsoUtc($When) {
  if ($null -eq $When) { return "" }
  try { return ([DateTime]$When).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", $Invariant) } catch { return "" }
}

# Windows Update's search for updates not installed and not hidden, in its own process (a job). Search only: the
# job never creates a downloader or an installer.
function Start-UpdateSearch {
  try {
    return Start-Job -ScriptBlock {
      $ErrorActionPreference = "Stop"
      $session = New-Object -ComObject Microsoft.Update.Session
      $searcher = $session.CreateUpdateSearcher()
      $result = $searcher.Search("IsInstalled=0 and IsHidden=0")
      foreach ($u in $result.Updates) {
        $kb = ""
        foreach ($id in $u.KBArticleIDs) { $kb = "KB$id"; break }
        $cls = ""
        foreach ($c in $u.Categories) { if ([string]$c.Type -eq "UpdateClassification") { $cls = [string]$c.Name; break } }
        if (-not $cls) { foreach ($c in $u.Categories) { $cls = [string]$c.Name; break } }
        New-Object PSObject -Property @{ kb = $kb; title = [string]$u.Title; classification = $cls; severity = [string]$u.MsrcSeverity }
      }
    }
  } catch { return $null }
}

# The search's answer: @{ pending = list or $null; error = why not }.
function Receive-UpdateSearch($Job, [Diagnostics.Stopwatch]$Clock) {
  if (-not $Job) { return @{ pending = $null; error = "the Windows Update search couldn't be started" } }
  try {
    $left = [Math]::Max(1, $SearchSeconds - [int]$Clock.Elapsed.TotalSeconds)
    if (-not (Wait-Job -Job $Job -Timeout $left)) {
      Stop-Job -Job $Job -ErrorAction SilentlyContinue
      return @{ pending = $null; error = "the Windows Update search took longer than $SearchSeconds seconds" }
    }
    if ($Job.State -eq "Failed") {
      $why = "the Windows Update search failed"
      try { $why = "the Windows Update search failed: " + (Clean ([string]$Job.ChildJobs[0].JobStateInfo.Reason.Message) 150) } catch { }
      return @{ pending = $null; error = $why }
    }
    $list = New-Object System.Collections.ArrayList
    foreach ($u in @(Receive-Job -Job $Job -ErrorAction SilentlyContinue)) {
      if ($list.Count -ge $MaxPending) { break }
      [void]$list.Add([ordered]@{ kb = Clean ([string]$u.kb) 20; title = Clean ([string]$u.title) 300; classification = Clean ([string]$u.classification) 80; severity = Clean ([string]$u.severity) 20 })
    }
    return @{ pending = $list.ToArray(); error = "" }
  } catch {
    return @{ pending = $null; error = "the Windows Update search failed" }
  } finally {
    Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue
  }
}

# A program's output (stdout and stderr) within a time limit, or "" (a program that hangs is stopped).
function Invoke-Bounded([string]$Exe, [string]$Arguments, [int]$Milliseconds) {
  try {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [Diagnostics.Process]::Start($psi)
    $out = $proc.StandardOutput.ReadToEndAsync()
    $err = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($Milliseconds)) { try { $proc.Kill() } catch { }; return "" }
    return ([string]$out.Result + "`n" + [string]$err.Result)
  } catch { return "" }
}

# Each path belongs to SYSTEM, Administrators or TrustedInstaller, and no ordinary user can change it or add files
# beside it, so running a program found on disk gives nobody else a way in.
$TrustedOwners = @("S-1-5-18", "S-1-5-32-544", "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464")
$OpenSids = @("S-1-1-0", "S-1-5-11", "S-1-5-32-545", "S-1-5-4")
function Test-Trusted([string[]]$Paths) {
  foreach ($p in $Paths) {
    if (-not (Test-Path -LiteralPath $p)) { continue }
    try {
      $acl = Get-Acl -LiteralPath $p
      if ($TrustedOwners -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value) { return $false }
      foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ([string]$rule.AccessControlType -ne "Allow") { continue }
        if (($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        if ($OpenSids -notcontains $rule.IdentityReference.Value) { continue }
        # Write or append data (add files or folders), delete children, change permissions or owner, generic write or all.
        if (([long]$rule.FileSystemRights -band 0x500D0046) -ne 0) { return $false }
      }
    } catch { return $false }
  }
  return $true
}

# Every java.exe under the program folders (never C:\Users), folders at most $Depth deep, links never followed.
function Find-JavaExe([string[]]$Roots, [int]$Depth, [int]$Seconds) {
  $found = New-Object System.Collections.ArrayList
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $queue = New-Object System.Collections.Queue
  foreach ($r in $Roots) { if ($r -and (Test-Path -LiteralPath $r)) { $queue.Enqueue(@($r, 0)) } }
  while ($queue.Count -gt 0 -and $clock.Elapsed.TotalSeconds -lt $Seconds) {
    $item = $queue.Dequeue()
    $dir = [string]$item[0]
    if ($dir -match '^[A-Za-z]:\\Users(\\|$)') { continue }
    try {
      foreach ($f in [IO.Directory]::GetFiles($dir, "java.exe")) { [void]$found.Add($f) }
      if ([int]$item[1] -lt $Depth) {
        foreach ($d in [IO.Directory]::GetDirectories($dir)) {
          if (([IO.File]::GetAttributes($d) -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $queue.Enqueue(@($d, ([int]$item[1] + 1))) }
        }
      }
    } catch { }
  }
  return ,([object[]]$found.ToArray())
}

# Every Java runtime: its version and vendor (its release file, else java -version when it's safe to run, else the
# program's own file version), its folder relative to the drive, and the installed program that owns it.
function Get-JavaRuntimes($Programs) {
  $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData) | Where-Object { $_ } | Select-Object -Unique
  $exes = Find-JavaExe $roots 7 $JavaSeconds
  $lower = @($exes | ForEach-Object { $_.ToLowerInvariant() })
  $list = New-Object System.Collections.ArrayList
  foreach ($exe in $exes) {
    if ($list.Count -ge $MaxJava) { break }
    $bin = Split-Path -Parent $exe
    $root = Split-Path -Parent $bin
    # A JDK 8's own jre\bin\java.exe is the same runtime as its bin\java.exe.
    if ($root -match '\\jre$' -and ($lower -contains ((Split-Path -Parent $root) + "\bin\java.exe").ToLowerInvariant())) { continue }
    $ver = ""
    $vendor = ""
    $release = Join-Path $root "release"
    if (Test-Path -LiteralPath $release) {
      foreach ($line in (Get-Content -LiteralPath $release -ErrorAction SilentlyContinue)) {
        if ($line -match '^JAVA_VERSION="([^"]*)"') { $ver = $Matches[1] }
        if ($line -match '^IMPLEMENTOR="([^"]*)"') { $vendor = $Matches[1] }
      }
    }
    if (-not $ver -and (Test-Trusted @($exe, $bin, $root))) {
      $out = Invoke-Bounded $exe "-version" 10000
      if ($out -match '(?m)^\S*[^"\r\n]*"([^"]+)"') { $ver = $Matches[1] }
      if (-not $vendor) {
        if ($out -match "Temurin") { $vendor = "Eclipse Adoptium" }
        elseif ($out -match "AdoptOpenJDK") { $vendor = "AdoptOpenJDK" }
        elseif ($out -match "Zulu") { $vendor = "Azul Zulu" }
        elseif ($out -match "Corretto") { $vendor = "Amazon Corretto" }
        elseif ($out -match "(?m)^openjdk") { $vendor = "OpenJDK" }
        elseif ($out -match "(?m)^java version") { $vendor = "Oracle" }
      }
    }
    if (-not $ver) {
      try {
        $vi = (Get-Item -LiteralPath $exe -ErrorAction Stop).VersionInfo
        $ver = [string]$vi.ProductVersion
        if (-not $vendor) { $vendor = [string]$vi.CompanyName }
      } catch { }
    }
    $owner = ""
    $best = 0
    foreach ($p in $Programs) {
      $loc = ([string]$p.InstallLocation).Trim().TrimEnd("\")
      if ($loc.Length -gt 3 -and $loc.Length -gt $best -and ($root + "\").StartsWith($loc + "\", [StringComparison]::OrdinalIgnoreCase)) {
        $owner = [string]$p.DisplayName
        $best = $loc.Length
      }
    }
    if (-not $owner) {
      foreach ($base in $roots) {
        $b = $base.TrimEnd("\") + "\"
        if ($root.StartsWith($b, [StringComparison]::OrdinalIgnoreCase)) { $owner = ($root.Substring($b.Length) -split "\\")[0]; break }
      }
    }
    $rel = ($root -replace '^[A-Za-z]:\\', "") -replace "\\", "/"
    [void]$list.Add([ordered]@{ version = Clean $ver 80; vendor = Clean $vendor 60; root = Clean $rel 300; owner = Clean $owner 200 })
  }
  return ,([object[]]$list.ToArray())
}

# SQL Server instances: SERVERPROPERTY with the server's own sign-in (Integrated Security, 5 seconds), else the
# registry's patch level; and each instance's newest backup from msdb. @{ sql = list; backups = list; tried = n }.
function Get-SqlPosture {
  $sql = New-Object System.Collections.ArrayList
  $backups = New-Object System.Collections.ArrayList
  $asked = 0
  $sqlRoot = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server"
  try { $names = Get-ItemProperty "$sqlRoot\Instance Names\SQL" -ErrorAction Stop } catch { return @{ sql = @(); backups = @(); asked = 0; found = 0 } }
  $found = 0
  foreach ($prop in $names.PSObject.Properties) {
    if ($prop.Name -match "^PS(Path|ParentPath|ChildName|Drive|Provider)$") { continue }
    if ($sql.Count -ge $MaxSql) { break }
    $found++
    $item = [ordered]@{ instance = Clean $prop.Name 60; version = ""; level = ""; updateLevel = ""; edition = ""; source = "registry" }
    $source = "."
    if ($prop.Name -ne "MSSQLSERVER") { $source = ".\" + $prop.Name }
    $conn = $null
    try {
      $conn = New-Object System.Data.SqlClient.SqlConnection("Data Source=$source;Integrated Security=SSPI;Connect Timeout=5;Application Name=PrismInfraReport")
      $conn.Open()
      $cmd = $conn.CreateCommand()
      $cmd.CommandTimeout = 10
      $cmd.CommandText = "SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)), CAST(SERVERPROPERTY('ProductLevel') AS nvarchar(128)), CAST(SERVERPROPERTY('ProductUpdateLevel') AS nvarchar(128)), CAST(SERVERPROPERTY('Edition') AS nvarchar(128))"
      $reader = $cmd.ExecuteReader()
      if ($reader.Read()) {
        $cols = @(0, 1, 2, 3 | ForEach-Object { if ($reader.IsDBNull($_)) { "" } else { [string]$reader.GetValue($_) } })
        $item.version = Clean $cols[0] 40
        $item.level = Clean $cols[1] 20
        $item.updateLevel = Clean $cols[2] 20
        $item.edition = Clean $cols[3] 80
        $item.source = "query"
      }
      $reader.Close()
      try {
        $cmd.CommandText = "SELECT MAX(backup_finish_date) FROM msdb.dbo.backupset"
        $last = $cmd.ExecuteScalar()
        $asked++
        if ($last -is [DBNull] -or $null -eq $last) { [void]$backups.Add("") } else { [void]$backups.Add((ConvertTo-IsoUtc ([DateTime]::SpecifyKind([DateTime]$last, [DateTimeKind]::Local)))) }
      } catch { }
    } catch { } finally { if ($conn) { $conn.Dispose() } }
    if ($item.source -eq "registry") {
      $setup = Get-ItemProperty "$sqlRoot\$($prop.Value)\Setup" -ErrorAction SilentlyContinue
      if ($setup) {
        $patch = [string]$setup.PatchLevel
        if (-not $patch) { $patch = [string]$setup.Version }
        $item.version = Clean $patch 40
        $item.edition = Clean ([string]$setup.Edition) 80
      }
    }
    [void]$sql.Add($item)
  }
  return @{ sql = $sql.ToArray(); backups = $backups.ToArray(); asked = $asked; found = $found }
}

# What listens: TCP listeners and UDP endpoints with their process names. $null when the cmdlets can't be used.
function Get-Listeners {
  try {
    $names = @{}
    foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) { $names[[int]$p.Id] = [string]$p.ProcessName }
    $rows = New-Object System.Collections.ArrayList
    $seen = @{}
    $tcp = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | ForEach-Object { ,@("tcp", $_) })
    $udp = @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue | ForEach-Object { ,@("udp", $_) })
    foreach ($pair in ($tcp + $udp)) {
      if ($rows.Count -ge $MaxListeners) { break }
      $e = $pair[1]
      $bind = ([string]$e.LocalAddress) -replace "%.*$", ""
      $port = [int]$e.LocalPort
      if ($port -lt 1 -or $port -gt 65535) { continue }
      $sig = "$($pair[0])|$port|$bind"
      if ($seen.ContainsKey($sig)) { continue }
      $seen[$sig] = $true
      $proc = ""
      if ($names.ContainsKey([int]$e.OwningProcess)) { $proc = $names[[int]$e.OwningProcess] -replace "[^A-Za-z0-9._+@:-]", "" }
      [void]$rows.Add([ordered]@{ proto = $pair[0]; port = $port; bind = Clean $bind 64; process = Clean $proc 64 })
    }
    return ,([object[]]$rows.ToArray())
  } catch { return $null }
}

# One TLS handshake with this server itself, asking for one protocol: @{ protocol; cert } or $null.
function Test-TlsPort([string]$Address, [int]$Port, $Protocol) {
  $client = New-Object Net.Sockets.TcpClient
  try {
    $wait = $client.BeginConnect($Address, $Port, $null, $null)
    if (-not $wait.AsyncWaitHandle.WaitOne(3000)) { return $null }
    $client.EndConnect($wait)
    $client.ReceiveTimeout = 4000
    $client.SendTimeout = 4000
    # Any certificate is accepted: it's read, never trusted.
    $accept = [Net.Security.RemoteCertificateValidationCallback] { param($s, $c, $ch, $e) $true }
    $ssl = New-Object Net.Security.SslStream($client.GetStream(), $false, $accept)
    try {
      $ssl.AuthenticateAsClient("localhost", $null, $Protocol, $false)
      $cert = $null
      if ($ssl.RemoteCertificate) { $cert = New-Object Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate) }
      return @{ protocol = [string]$ssl.SslProtocol; cert = $cert }
    } finally { $ssl.Dispose() }
  } catch { return $null } finally { $client.Close() }
}

# The TLS check: each TCP port on this server that answers a TLS handshake, its certificate and the protocols it
# accepts. Ports that never speak TLS straight away (RPC, SMB, RDP, SQL Server, DNS, LDAP, WinRM over HTTP) aren't
# knocked on, nor Windows' own dynamic RPC ports.
function Get-TlsEndpoints($Listeners) {
  $skipPorts = @(53, 88, 135, 139, 389, 445, 464, 593, 1433, 3268, 3389, 5985, 47001)
  $rpcHosts = @("lsass", "wininit", "services", "spoolsv", "svchost")
  $ports = @{}
  foreach ($l in $Listeners) {
    if ($l.proto -ne "tcp" -or $skipPorts -contains $l.port) { continue }
    if ($l.port -ge 49152 -and $rpcHosts -contains $l.process) { continue }
    $addr = "127.0.0.1"
    if ($l.bind -ne "0.0.0.0" -and $l.bind -ne "::") { $addr = $l.bind }
    if (-not $ports.ContainsKey($l.port) -or $addr -eq "127.0.0.1") { $ports[$l.port] = $addr }
  }
  $protocols = [ordered]@{ "TLSv1" = "Tls"; "TLSv1.1" = "Tls11"; "TLSv1.2" = "Tls12"; "TLSv1.3" = "Tls13" }
  $known = [Enum]::GetNames([Security.Authentication.SslProtocols])
  # Protocols this Windows can't ask for: not in .NET, switched off for clients in SCHANNEL, or TLS 1.3 before Server 2022.
  $cant = @{}
  foreach ($name in $protocols.Keys) {
    if ($known -notcontains $protocols[$name]) { $cant[$name] = $true; continue }
    $key = "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\" + ($name -replace "^TLSv", "TLS ") + "\Client"
    if ($name -eq "TLSv1") { $key = "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\TLS 1.0\Client" }
    try { if ((Get-ItemProperty -LiteralPath $key -Name Enabled -ErrorAction Stop).Enabled -eq 0) { $cant[$name] = $true } } catch { }
  }
  if ([int]$os.BuildNumber -lt 20348) { $cant["TLSv1.3"] = $true }
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $list = New-Object System.Collections.ArrayList
  foreach ($port in ($ports.Keys | Sort-Object)) {
    if ($list.Count -ge $MaxTls -or $clock.Elapsed.TotalSeconds -ge $TlsSeconds) { break }
    $addr = $ports[$port]
    $accepted = @{}
    $cert = $null
    # TLS 1.2 first, then 1.0: a port that answers neither isn't TLS.
    foreach ($first in @("TLSv1.2", "TLSv1")) {
      if ($cant.ContainsKey($first)) { continue }
      $r = Test-TlsPort $addr $port ([Security.Authentication.SslProtocols]::($protocols[$first]))
      if ($r) { $accepted[$first] = $true; $cert = $r.cert; break }
    }
    if ($accepted.Count -eq 0) { continue }
    $notTried = @()
    foreach ($name in $protocols.Keys) {
      if ($accepted.ContainsKey($name)) { continue }
      if ($cant.ContainsKey($name) -or $clock.Elapsed.TotalSeconds -ge $TlsSeconds) { $notTried += $name; continue }
      $r = Test-TlsPort $addr $port ([Security.Authentication.SslProtocols]::($protocols[$name]))
      if ($r) { $accepted[$name] = $true; if (-not $cert) { $cert = $r.cert } }
    }
    $subject = ""
    $issuer = ""
    $notAfter = ""
    if ($cert) {
      $subject = [string]$cert.Subject
      $issuer = [string]$cert.Issuer
      $notAfter = ConvertTo-IsoUtc $cert.NotAfter
    }
    $err = ""
    if ($notTried.Count -gt 0) { $err = "not tried (this Windows can't, or out of time): " + ($notTried -join ", ") }
    if (-not $subject) { $err = ("no certificate could be read; " + $err).TrimEnd("; ".ToCharArray()) }
    [void]$list.Add([ordered]@{
        port = [int]$port; subject = Clean $subject 300; issuer = Clean $issuer 300; notAfter = $notAfter
        selfSigned = [bool]($subject -and $subject -eq $issuer)
        protocols = [string[]]@($protocols.Keys | Where-Object { $accepted.ContainsKey($_) })
        error = Clean $err 200
      })
  }
  return ,([object[]]$list.ToArray())
}

# A registry value, or $null.
function Get-RegValue([string]$Path, [string]$Name) {
  try { return (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name } catch { return $null }
}

# The hygiene facts (H02, H05, H08 to H11, H13, H15); $SqlBackups from Get-SqlPosture.
function Get-Hygiene($Sql) {
  $h = [ordered]@{}
  # H02: each SQL Server instance's newest backup; the oldest of those (an instance never backed up gives "").
  if ($Sql.found -gt 0) {
    if ($Sql.asked -gt 0) {
      $dates = @($Sql.backups)
      $last = ""
      if ($dates -notcontains "") { $last = ($dates | Sort-Object | Select-Object -First 1) }
      $h["backup"] = [ordered]@{ lastAt = [string]$last; source = "msdb" }
    } else { $h["backup"] = $null }
  }
  # H05: members of the local Administrators group (by its SID, whatever language Windows is in), only with
  # ACCESS_ENABLED=1, as they're staff account names.
  if (Test-AccessEnabled) {
    $admins = $null
    try {
      $admins = @(Get-LocalGroupMember -SID "S-1-5-32-544" -ErrorAction Stop | ForEach-Object { (Clean ([string]$_.Name) 100) })
    } catch {
      try {
        $group = (New-Object Security.Principal.SecurityIdentifier "S-1-5-32-544").Translate([Security.Principal.NTAccount]).Value.Split("\")[-1]
        $admins = @(([ADSI]"WinNT://./$group,group").Invoke("Members") | ForEach-Object {
            (Clean ((([string]$_.GetType().InvokeMember("ADsPath", "GetProperty", $null, $_, $null)) -replace "^WinNT://", "") -replace "/", "\") 100)
          })
      } catch { $admins = $null }
    }
    if ($null -ne $admins) { $admins = [string[]]@($admins | Where-Object { $_ } | Select-Object -First $MaxAccounts) }
    $h["admins"] = $admins
  }
  # H08: Defender.
  try {
    $mp = Get-MpComputerStatus -ErrorAction Stop
    $h["defender"] = [ordered]@{ realTime = [bool]$mp.RealTimeProtectionEnabled; signatureAgeDays = [int]$mp.AntivirusSignatureAge }
  } catch { $h["defender"] = $null }
  # H09: each firewall profile as it's in force (group policy included).
  try {
    $fw = @{}
    foreach ($p in (Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop)) { $fw[[string]$p.Name] = ([string]$p.Enabled -eq "True") }
    if ($fw.ContainsKey("Domain") -and $fw.ContainsKey("Private") -and $fw.ContainsKey("Public")) {
      $h["firewall"] = [ordered]@{ domain = $fw.Domain; private = $fw.Private; public = $fw.Public }
    } else { $h["firewall"] = $null }
  } catch { $h["firewall"] = $null }
  # H10: SMBv1 on the server side.
  try { $h["smb1"] = [bool](Get-SmbServerConfiguration -ErrorAction Stop).EnableSMB1Protocol } catch { $h["smb1"] = $null }
  # H11: RDP on, and Network Level Authentication required (group policy first, as it wins).
  $ts = "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server"
  $pol = "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"
  $deny = Get-RegValue $pol "fDenyTSConnections"
  if ($null -eq $deny) { $deny = Get-RegValue $ts "fDenyTSConnections" }
  $nla = Get-RegValue $pol "UserAuthentication"
  if ($null -eq $nla) { $nla = Get-RegValue "$ts\WinStations\RDP-Tcp" "UserAuthentication" }
  if ($null -ne $deny -and $null -ne $nla) { $h["rdp"] = [ordered]@{ enabled = ([int]$deny -eq 0); nla = ([int]$nla -eq 1) } } else { $h["rdp"] = $null }
  # H13: w32tm: synchronised (a leap indicator other than 3, a real source, a last sync) and the phase offset.
  $h["time"] = $null
  $w32 = @(Invoke-Native "w32tm.exe" @("/query", "/status", "/verbose"))
  $leap = $null
  $offset = $null
  $source = ""
  $lastSync = ""
  foreach ($line in $w32) {
    if ($line -match '^Leap Indicator:\s*(\d)') { $leap = [int]$Matches[1] }
    if ($line -match '^Phase Offset:\s*(-?[0-9]+(\.[0-9]+)?)s') { $offset = [double]::Parse($Matches[1], $Invariant) }
    if ($line -match '^Source:\s*(.*)$') { $source = $Matches[1] }
    if ($line -match '^Last Successful Sync Time:\s*(.*)$') { $lastSync = $Matches[1] }
  }
  if ($null -ne $leap -and $null -ne $offset) {
    $synced = ($leap -ne 3) -and ($source -notmatch "Local CMOS Clock|Free-running System Clock") -and ($lastSync -notmatch "unspecified")
    $h["time"] = [ordered]@{ synced = [bool]$synced; offsetSeconds = [Math]::Round($offset, 6) }
  }
  # H15: free space on each local disk.
  try {
    $disks = New-Object System.Collections.ArrayList
    foreach ($d in (Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop)) {
      if ($disks.Count -ge $MaxDisks -or -not $d.Size) { continue }
      [void]$disks.Add([ordered]@{ mount = Clean ([string]$d.DeviceID) 10; freePct = [Math]::Round(100.0 * $d.FreeSpace / $d.Size, 1); sizeGb = [Math]::Round($d.Size / 1GB, 1) })
    }
    $h["disks"] = [object[]]$disks.ToArray()
  } catch { $h["disks"] = $null }
  return $h
}

# The posture report (JSON), or "" when it couldn't be put together.
function Get-PostureJson {
  try {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $collectedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", $Invariant)
    $search = Start-UpdateSearch

    $hotfixes = New-Object System.Collections.ArrayList
    try {
      $rows = @(Get-HotFix -ErrorAction Stop | ForEach-Object {
          $on = $null
          try { $on = $_.InstalledOn } catch { }
          New-Object PSObject -Property @{ kb = [string]$_.HotFixID; on = $on }
        })
      foreach ($r in ($rows | Sort-Object @{ Expression = { if ($_.on) { [DateTime]$_.on } else { [DateTime]::MinValue } } } -Descending)) {
        if ($hotfixes.Count -ge $MaxHotfixes) { break }
        [void]$hotfixes.Add([ordered]@{ kb = Clean $r.kb 20; installedOn = ConvertTo-IsoUtc $r.on })
      }
    } catch { }
    $lastPatched = ""
    foreach ($hf in $hotfixes) { if ($hf.installedOn) { $lastPatched = $hf.installedOn; break } }

    $rebootPending = $null
    try {
      $sm = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -ErrorAction Stop
      $rebootPending = [ordered]@{
        cbs           = [bool](Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending")
        windowsUpdate = [bool](Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired")
        fileRename    = [bool](@($sm.PendingFileRenameOperations | Where-Object { $_ }).Count -gt 0)
      }
    } catch { }

    $allPrograms = @()
    $programs = New-Object System.Collections.ArrayList
    try {
      $allPrograms = @(Get-ItemProperty @(
          "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
          "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
        ) -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName })
      $seenProgram = @{}
      foreach ($p in ($allPrograms | Sort-Object DisplayName)) {
        if ($programs.Count -ge $MaxPrograms) { break }
        $item = [ordered]@{ name = Clean ([string]$p.DisplayName) 200; version = Clean ([string]$p.DisplayVersion) 80; publisher = Clean ([string]$p.Publisher) 120 }
        $sig = "$($item.name)|$($item.version)"
        if ($seenProgram.ContainsKey($sig)) { continue }
        $seenProgram[$sig] = $true
        [void]$programs.Add($item)
      }
    } catch { }

    $sql = Get-SqlPosture
    $listeners = Get-Listeners
    $tls = $null
    if ($null -ne $listeners -and $clock.Elapsed.TotalSeconds -lt $PostureSeconds) { $tls = Get-TlsEndpoints $listeners }
    $java = $null
    if ($clock.Elapsed.TotalSeconds -lt $PostureSeconds) { try { $java = Get-JavaRuntimes $allPrograms } catch { $java = $null } }
    $hygiene = Get-Hygiene $sql
    $updates = Receive-UpdateSearch $search $clock

    $posture = [ordered]@{
      scriptVersion = $ScriptVersion
      platform      = "windows"
      collectedAt   = $collectedAt
      windows       = [ordered]@{
        build         = Clean $ntVersion 40
        productName   = Clean $osName 80
        hotfixes      = [object[]]$hotfixes.ToArray()
        lastPatchedAt = $lastPatched
        pending       = $updates.pending
        pendingError  = Clean $updates.error 200
        rebootPending = $rebootPending
        programs      = [object[]]$programs.ToArray()
        sql           = [object[]]$sql.sql
      }
      java          = $java
      listeners     = $listeners
      tls           = $tls
      hygiene       = $hygiene
    }
    return (ConvertTo-Json -InputObject $posture -Depth 8 -Compress)
  } catch {
    return ""
  }
}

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

if ($PrintPosture) {
  $postureJson = Get-PostureJson
  if (-not $postureJson) { Fail "the posture report couldn't be put together on this server" }
  Write-Output $postureJson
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

$headers = @{ Authorization = "Bearer $key" }

# POST to <address><Path>: up to three tries, 5 seconds apart, only when Prism couldn't be reached or answered 5xx (never
# a refusal). @{ code; body }, code 0 when Prism couldn't be reached.
function Send-Report([string]$Path, [byte[]]$Bytes, [int]$Seconds) {
  $code = 0
  $body = ""
  for ($try = 1; $try -le 3; $try++) {
    $code = 0
    $body = ""
    try {
      $resp = Invoke-WebRequest -Uri "$url/$Path" -Method Post -Headers $headers -ContentType "application/json" `
        -Body $Bytes -UseBasicParsing -TimeoutSec $Seconds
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
  return @{ code = $code; body = $body }
}

function Get-Detail([string]$Text) {
  if ($Text.Length -gt 300) { return $Text.Substring(0, 300) }
  return $Text
}

$facts = Send-Report "report" ([Text.Encoding]::UTF8.GetBytes($json)) 30
$factsErr = ""
switch ([int]$facts.code) {
  200 { }
  # Another report from this server landed less than a minute ago (a restart and the hourly run together): nothing to do.
  # Any other 429 (AWS busy) is a failure, so it's never mistaken for a report that was saved.
  429 { if ($facts.body -notlike "*One report a minute*") { $factsErr = "Prism is busy (429); the report wasn't saved. It'll be sent again on the next run." } }
  0 { $factsErr = "couldn't reach Prism ($url)" }
  401 { $factsErr = "Prism refused the key (401): it may have been replaced or the server retired. Get a new key from Connect Tel Hub -> Infra." }
  default { $factsErr = "Prism answered $($facts.code): $(Get-Detail $facts.body)" }
}

# The posture report, after the facts and only when Prism's answer says one is due (or -Posture): its own address, 1 MB
# limit and minute, so nothing in it can stop the facts, already sent. Not tried when Prism couldn't be reached or refused
# the key. A Prism from before it answers 404: a warning, not a failure.
$postureErr = ""
$postureWarn = ""
if ($facts.code -ne 0 -and $facts.code -ne 401 -and ($Posture -or $facts.body -match '"postureDue"\s*:\s*true')) {
  if (-not (Test-PostureEnabled)) {
    if ($Posture) { $postureWarn = "POSTURE_ENABLED=0 in $Config, so the posture report wasn't sent" }
  } else {
    $postureJson = Get-PostureJson
    if (-not $postureJson) {
      $postureErr = "the posture report couldn't be put together on this server; run -PrintPosture to see why"
    } else {
      $postureBytes = [Text.Encoding]::UTF8.GetBytes($postureJson)
      if ($postureBytes.Length -gt 1048576) {
        $postureErr = "the posture report is over 1 MB ($($postureBytes.Length) bytes), so it wasn't sent"
      } else {
        $sent = Send-Report "posture" $postureBytes 90
        switch ([int]$sent.code) {
          200 { }
          429 { if ($sent.body -notlike "*One report a minute*") { $postureErr = "Prism is busy (429); the posture report wasn't saved. It'll be sent when Prism next asks for it." } }
          404 { $postureWarn = "warning: this Prism doesn't take the posture report yet (404); update Prism. The facts were sent." }
          413 { $postureErr = "Prism said the posture report is too large (413); it wasn't saved" }
          0 { $postureErr = "couldn't reach Prism ($url) for the posture report" }
          401 { $postureErr = "Prism refused the key (401) for the posture report" }
          default { $postureErr = "Prism answered $($sent.code) to the posture report: $(Get-Detail $sent.body)" }
        }
      }
    }
  }
}

# ------------------------------------------------------------------ Update Script (2.1.0)

# Whether dotted version $A is newer than $B (part by part, so 2.10.0 is newer than 2.9.0).
function Test-Newer([string]$A, [string]$B) {
  $x = $A.Split(".")
  $y = $B.Split(".")
  $n = [Math]::Max($x.Count, $y.Count)
  for ($i = 0; $i -lt $n; $i++) {
    $p = 0
    $q = 0
    if ($i -lt $x.Count) { $p = [int]$x[$i] }
    if ($i -lt $y.Count) { $q = [int]$y[$i] }
    if ($p -gt $q) { return $true }
    if ($p -lt $q) { return $false }
  }
  return $false
}

# Whether ordinary users (Everyone, Users, Authenticated Users) may change a file or folder.
function Test-OpenToChange([string]$Path) {
  try {
    $write = [Security.AccessControl.FileSystemRights]::WriteData -bor [Security.AccessControl.FileSystemRights]::AppendData
    $open = @((Get-Acl -LiteralPath $Path).Access | Where-Object {
        $_.AccessControlType -eq "Allow" -and
        $_.IdentityReference.Value -match "^(Everyone|BUILTIN\\Users|NT AUTHORITY\\Authenticated Users)$" -and
        ($_.FileSystemRights -band $write)
      })
    return ($open.Count -gt 0)
  } catch { return $true }
}

# Updates this script when Prism's answer offers a newer version. Returns why it didn't, or "" (updated, or nothing newer).
function Invoke-SelfUpdate([string]$Answer) {
  if ($Answer -notmatch '"update"\s*:\s*\{([^{}]*)\}') { return "" }
  $obj = $Matches[1]
  $ver = ""
  $want = ""
  if ($obj -match '"version"\s*:\s*"([^"]*)"') { $ver = $Matches[1] }
  if ($obj -match '"sha256"\s*:\s*"([^"]*)"') { $want = $Matches[1] }
  if ($ver -notmatch '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$') { return "Update Script: Prism's offer has no version this script can read; not updated" }
  if ($want -cnotmatch '^[0-9a-f]{64}$') { return "Update Script: Prism's offer has no checksum; not updated" }
  if (-not (Test-Newer $ver $ScriptVersion)) { return "" }
  $repo = Get-Setting "PRISM_INFRA_UPDATE_REPO"
  if (-not $repo) { return "Update Script: Prism offers $ver, but PRISM_INFRA_UPDATE_REPO isn't set in $Config, so this server only updates by hand" }
  if ($repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { return "Update Script: PRISM_INFRA_UPDATE_REPO must look like owner/repo; not updated" }
  # Where it comes from: GitHub's raw files over HTTPS. The script's own tests may point it at this computer only.
  $base = "https://raw.githubusercontent.com"
  $testBase = Get-Setting "PRISM_INFRA_UPDATE_BASE"
  if ($testBase) {
    if ($testBase -notmatch '^http://127\.0\.0\.1:[0-9]{1,5}$') { return "Update Script: PRISM_INFRA_UPDATE_BASE is only for the script's own tests; not updated" }
    $base = $testBase
  }
  $self = $PSCommandPath
  if (-not $self -or -not (Test-Path -LiteralPath $self -PathType Leaf)) { return "Update Script: can't find this script's own file; not updated" }
  $dir = Split-Path -Parent $self
  if ((Test-OpenToChange $self) -or (Test-OpenToChange $dir)) { return "Update Script: $self or its folder can be changed by ordinary users; not updated" }
  $tmp = Join-Path $dir (".prism-infra-report." + [Guid]::NewGuid().ToString("N") + ".tmp")
  try {
    # No redirects, at most 2 MB, within 60 seconds.
    Invoke-WebRequest -Uri "$base/$repo/v$ver/prism-infra-report.ps1" -UseBasicParsing -OutFile $tmp -TimeoutSec 60 -MaximumRedirection 0 | Out-Null
    if ((Get-Item -LiteralPath $tmp).Length -gt 2097152) { return "Update Script: $ver from $repo is over 2 MB; not updated" }
    $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash.ToLowerInvariant()
    if ($got -ne $want) { return "Update Script: $ver from $repo doesn't match Prism's checksum; not updated" }
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$null, [ref]$errors)
    $line = '$ScriptVersion = "' + $ver + '"'
    $named = @(Get-Content -LiteralPath $tmp | Where-Object { $_ -ceq $line }).Count -gt 0
    if (($errors -and $errors.Count -gt 0) -or -not $named) { return "Update Script: $ver isn't a whole script for that version; not updated" }
    # Written over the old file, so it keeps its own permissions; quiet when it works.
    [IO.File]::Copy($tmp, $self, $true)
    return ""
  } catch {
    return "Update Script: couldn't fetch or put $ver in place ($($_.Exception.Message)); trying again next run"
  } finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  }
}

# Last of all: only when Prism's answer to the facts offers a newer version. Any problem is a warning: the reports are
# already sent, and the next hourly run tries again.
$updateWarn = ""
if ([int]$facts.code -eq 200 -and $facts.body -match '"update"') { $updateWarn = Invoke-SelfUpdate ([string]$facts.body) }

if ($updateWarn) { [Console]::Error.WriteLine("prism-infra-report: $updateWarn") }
if ($postureWarn) { [Console]::Error.WriteLine("prism-infra-report: $postureWarn") }
if ($postureErr) { [Console]::Error.WriteLine("prism-infra-report: $postureErr") }
if ($factsErr) { Fail $factsErr }
if ($postureErr) { exit 1 }
exit 0
