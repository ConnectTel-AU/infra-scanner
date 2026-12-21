# Prism Infra Report Script

`prism-infra-report.sh` keeps a server's entry in **Connect Tel Hub → Infra** up to date (`docs/connecttel-hub-infra.md`).
It runs on the server every hour and at boot, collects what the server knows about itself and posts it to Prism with that server's own key.
It needs only `sh` and `curl`, and runs on RHEL, Rocky, Mitel Standard Linux, Ubuntu, Debian and Amazon Linux.
For Windows Server, see Windows Server below.

## What It Sends

- Hostname, IPv4 addresses (not loopback), the OS name and version, the kernel, and when the server last started (UTC).
- The OS's end of life, when `/etc/os-release` has `SUPPORT_END` (Rocky Linux 8 and Amazon Linux 2023 do).
- The versions of OpenSSH, OpenSSL, Java (named OpenJDK when `java -version` says so), Apache Tomcat, Apache httpd and Mitel Standard Linux when they're there.
- On a Mitel server, one row per Mitel product: **MiCollab (MAS)** from the `mitel-masmgt` packages and **MiCollab Web Client** from `mitel-micollab-webclient`.
  A product's packages share one version, so it's reported once, with the packages named in its note.
  This happens only when `EXTRA_RPM_PATTERNS` isn't set; more products go in the list near the end of the script.
- Any packages whose names match `EXTRA_RPM_PATTERNS` (rpm, or dpkg on Debian and Ubuntu), one row each, instead.
- The SSH name in `PRISM_INFRA_SSH_HOST`, if you set one.

Each component has a short note saying where its version came from, for example `uname -r reports 4.18.0-553.el8_10.x86_64`, `ssh -V reports OpenSSH_8.0p1, OpenSSL 1.1.1k FIPS 25 Mar 2021; rpm openssh-clients-8.0p1-24.el8` or `e-smith-release says Mitel Networks server 12.2.5.0`.
A note names a command's output or a package, never a path.
At most 200 components are sent.

It never sends passwords, keys, tokens, users, paths, files or logs.
Prism refuses a whole report that has a field named like a secret (password, key, token, secret, credential, private) or a private key block in it.
See exactly what would be sent with `--print`, which sends nothing and needs no settings.

## Users And Access (Off Until You Turn It On)

From 1.2.0 the script can also send a second, separate report: the server's local accounts, their groups, who has sudo, the SSH settings that matter, recent logins and failed-login counts (`docs/connecttel-hub-infra.md` → Users And Access).
It's off: with `ACCESS_ENABLED` unset the script sends exactly what 1.1.0 sent and runs none of it.
To turn it on, add `ACCESS_ENABLED=1` to `/etc/prism-infra.conf`, and run the script as root (it needs `/etc/shadow`, `sudo -l -U`, `sshd -T`, people's `authorized_keys` and `/var/log/btmp`; as another user those parts are left out, never guessed).
Update Prism before turning it on: an older Prism answers 404 and the script says so.

- **It sends**: from `sshd -T`, whether root can sign in, whether password logins and empty passwords are allowed, whether key logins are on, and the port; each account from `UID_MIN` to 59999 and with UID 0 (at most 200): its name, UID, login shell or not, groups, whether its password is locked, empty or expired, when it last changed, its last login, its sudo level (none, some, all) and whether sudo asks for the password, and how many lines its `authorized_keys` files have; who's in `wheel`, `sudo` and `admin`; other UID 0 accounts; how many accounts have an empty password; whether SSSD or nslcd runs; the newest 50 logins of the last 30 days (account, time in UTC, SSH or console); and how many logins failed in the last 24 hours, against real accounts and against names that aren't.
- **It never sends** a password or its hash, a key or its comment, a sudo command, a log line, any address, a shell's path, a home folder, or a name typed at a failed login (often a password typed in the wrong box): that's only counted.
- Only a key file the account owns (or root's, readable by anyone) is counted; a symlink or any other file makes that account's count unknown.
- `ACCESS_IGNORE_USERS="backup svc-monitor"` leaves those accounts out of the list and the logins (an extra UID 0 account is still named).
- `--print-access` prints only this report, whether or not it's on, and sends nothing; with it on, `--print` prints it on a second line.
- It goes to `<report address>access` after the facts, with the same key, its own 100 KB limit and its own one-a-minute rule, so it can never stop the facts report.
- Each step is time-limited where `timeout` exists, runs in the C locale and UTC, and is left out if it fails; after two minutes it stops asking about the remaining accounts' sudo and keys.
- `sudo -l -U` writes one line per account to the server's own auth log each run.
- Mitel Standard Linux hasn't been tried with it: the SSH settings come from `sshd -T`, never e-smith's own settings.

## Patch And Security (The Posture Report)

From 2.0.0 the script also sends a third report, the posture report, so Prism can tell whether the server is patched and whether it's a security risk (`docs/connecttel-hub-infra.md` → Patch And Security).
It goes to `<report address>posture` after the facts and before Users And Access, with the same key, when Prism's answer to the facts says one is due (about once a day), or straight away with `--posture`.
Prism decides when it's due, so the script keeps nothing on the server between runs.
`POSTURE_ENABLED=0` in `/etc/prism-infra.conf` turns it off.
`--print-posture` prints it and sends nothing; it needs no settings.

- **It sends**: every installed package (name, epoch, version, release, architecture and when it was installed, from `rpm`, else `dpkg` without install times; at most 6,000); the running kernel and every installed kernel; whether a reboot is needed (`dnf -C needs-restarting -r`, `needs-restarting -r` from yum-utils on servers without dnf, else the running kernel against the newest installed one); when anything was last installed; the updates the package manager's own cache already lists (`dnf -C check-update`, or `yum -C`) and how old that cache is; the names of the enabled repositories; every Java runtime under `/usr/lib/jvm`, `/usr/java`, `/opt` and `/usr/local` (its version, vendor, folder and owning package); what listens (`ss -tulpn`: protocol, port, address and process name); each TLS port's certificate (subject, issuer, expiry, self-signed) and the protocol versions it accepts; and the hygiene facts: SSH root and password logins (`sshd -T`), fail2ban's service, time sync (`chronyc tracking`, else `timedatectl`), free space on the server's own disks, and the newest backup's time when `BACKUP_GLOB` is set.
- **Only with `ACCESS_ENABLED=1`**: the names of accounts with UID 0 other than root, and of members of `wheel`, `sudo` and `admin`, as they're staff account names (Users And Access's own switch).
- **It never sends** a file's name or contents, a backup's name, a repository's address, a time server's or certificate's address, a password, a key or a log line.
- **It only reads**: `dnf` and `yum` only ever run with `-C` (their own cache), so no repository is contacted and nothing is installed, updated, refreshed or cleaned; the only address it talks to is Prism's.
  On a server whose cache is empty, the available updates are left out (null) rather than fetched.
- **TLS** is asked of the server itself (127.0.0.1, or the address a service is bound to) with `openssl s_client`, once for each protocol version; TLS 1.0 and 1.1 are tried without the system's crypto policy (Rocky's own refuses them before they're sent).
  Ports of services that don't speak TLS straight away (SSH, PPTP, SMTP, DNS, MySQL, PostgreSQL, Samba) aren't knocked on, so their logs stay quiet.
  A version this server's `openssl` can't try is named in that port's `error`.
- **Java** runtimes are read from their `release` file; a runtime without one is run (`java -version`) only when it and its folders belong to root (or whoever runs the script) and nobody else can write to them, so a program planted in `/opt` can't run as root; otherwise its version is left blank.
  Runtimes under `/home` and `/root` are never looked at.
- **Run it as root** for the full picture: as another user, `sshd -T`, process names and some caches can't be read, and those parts are left out, never guessed.
- **Time**: each step is time-limited (where `timeout` exists) and the report stops starting new steps after 4 minutes; Java and then TLS come last, so a slow server sends them as null.
  TLS gets at most 90 seconds and 40 ports.
- **`BACKUP_GLOB`** (optional): where this server's backups are, for example `BACKUP_GLOB=/var/lib/backup/*.tgz` (several patterns separated by spaces).
  Only the newest matching file's time is sent, never its name; with nothing matching it says so (no backup found).
  Mitel Standard Linux's backup location hasn't been confirmed yet.
- Ubuntu and Debian are best effort: packages and kernels from `dpkg`, no install times, no available updates.
- It has its own 1 MB limit and its own one-a-minute rule, so it can never stop the facts report, which has already been sent.

## Install

The quickest way is **Install Link** in Prism (Infra → the server → ⋯ → Install Link, also offered after Add Server): one command on the server does all the steps below, with the server's own key (`docs/connecttel-hub-infra.md` → Install Link).
The steps below are the same thing by hand.

You need the server's ID in Prism and a key for it: **Connect Tel Hub → Infra → the server → New Key**.
The key is shown once; Prism keeps only its hash.
Prism also shows the report address for the settings file below.

### 1. Get The Script

The script is published, by a workflow, to a separate public repository whenever it changes on `main` (`.github/workflows/infra-agent-publish.yml`).
That repository holds only `prism-infra-report.sh` and its checksum, `prism-infra-report.sh.sha256`.
Always fetch a **pinned** address, a commit or a tag, never a branch, and check the checksum before you install.
The run that published the version prints its pinned address and checksum in its summary (Actions → Publish Infra Script).

```sh
wget -O /tmp/prism-infra-report.sh 'https://raw.githubusercontent.com/<owner>/<repo>/<commit>/prism-infra-report.sh'
echo '<sha256 from the run summary>  /tmp/prism-infra-report.sh' | sha256sum -c - \
  && sudo install -m 755 /tmp/prism-infra-report.sh /usr/local/sbin/prism-infra-report
```

Never pipe it into a shell (`wget … | sh`) and never use a branch address: the file behind a branch can change under you, a commit's can't.
To update a server later, run the same two commands with the newer commit and checksum, then `--print` to check.
Or copy the file from a checkout with `scp`, which needs nothing public.

### Updating From Prism (2.1.0)

From 2.1.0 the script can update itself when someone presses **Update Script** (or **Update All Scripts**) in Prism (`docs/connecttel-hub-infra.md` → Update Script).
It's off unless the server's settings name this public copy: `PRISM_INFRA_UPDATE_REPO=<owner>/<repo>`.
On its next hourly run it fetches that version's tag from `raw.githubusercontent.com`, checks the sha256 Prism sends and the file's syntax, and only then replaces itself; any problem is a warning, and it tries again next run.
It never downgrades and never takes an address from Prism.
A server on an older script is updated by hand once, as above.

### 2. Write Its Settings

Readable only by root; the file is read as text, never run, and the script warns if anyone else can read it.

```sh
sudo sh -c 'umask 077; cat > /etc/prism-infra.conf' <<'EOF'
PRISM_INFRA_URL=https://<report address from Prism>.lambda-url.ap-southeast-2.on.aws/
PRISM_INFRA_KEY=ivk_<the key Prism showed once>
# PRISM_INFRA_SSH_HOST=server.example.net
# EXTRA_RPM_PATTERNS=mitel-*
# ACCESS_ENABLED=1                  (Users And Access; off unless set to 1)
# ACCESS_IGNORE_USERS=backup
# POSTURE_ENABLED=0                 (the posture report; on unless set to 0)
# BACKUP_GLOB=/var/lib/backup/*.tgz
# PRISM_INFRA_UPDATE_REPO=<owner>/<repo>   (Update Script from Prism; off unless set)
EOF
sudo chmod 600 /etc/prism-infra.conf
```

### 3. Check It

The server should show as **Fresh** in Prism straight away.

```sh
sudo /usr/local/sbin/prism-infra-report --print           # what it would send
sudo /usr/local/sbin/prism-infra-report --print-posture   # the posture report it would send
sudo /usr/local/sbin/prism-infra-report && echo sent
```

### 4. Run It Every Hour And At Boot

With cron (pick your own minute past the hour, so servers don't all report at once):

```sh
sudo tee /etc/cron.d/prism-infra >/dev/null <<'EOF'
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
17 * * * * root /usr/local/sbin/prism-infra-report
@reboot root sleep 120 && /usr/local/sbin/prism-infra-report
EOF
sudo chmod 644 /etc/cron.d/prism-infra
```

`17 * * * *` runs at 17 minutes past every hour.
Give each server its own minute (17, 22, 41 and so on).
Prism accepts one report a minute per server, so an hourly run is well inside the limit.
The paid vulnerability check doesn't run on every report: it runs when a server's software changes (at most once every 12 hours per server) and on the weekly sweep.

Or with a systemd timer instead of cron:

```ini
# /etc/systemd/system/prism-infra.service
[Unit]
Description=Report this server to OneView Prism
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/prism-infra-report
```

```ini
# /etc/systemd/system/prism-infra.timer
[Unit]
Description=Report this server to OneView Prism every hour and after boot

[Timer]
OnBootSec=2min
OnCalendar=hourly
RandomizedDelaySec=5min
Persistent=true

[Install]
WantedBy=timers.target
```

```sh
sudo systemctl daemon-reload && sudo systemctl enable --now prism-infra.timer
```

### Other Set-Ups

It can run as an ordinary user too, with its own settings file (`--config FILE`, chmod 600, owned by that user).
Behind a proxy, set `https_proxy` for it (in the cron file, or `Environment=` in the service).
It needs outbound HTTPS (443) to `*.lambda-url.ap-southeast-2.on.aws`.

## Windows Server

`prism-infra-report.ps1` is the Windows twin of the script above: the same report, to the same address, with the same key.
It needs only Windows PowerShell 5.1, which comes with Windows Server 2016 and later, and nothing installed.
It was tried on Windows Server 2019 Standard (PowerShell 5.1), as an ordinary account without administrator rights, because it only reads.
`prism-infra-report.bat` is a three-line launcher that runs it with PowerShell; Task Scheduler runs the launcher.

### What The Windows Script Sends

- Hostname (the full DNS name when it has one), IPv4 addresses (not loopback or link-local), the OS name and version, the NT build with its update number (as the kernel), and when the server last started (UTC).
- Windows Server's own end of support, from Microsoft's lifecycle dates (2016: 12 Jan 2027, 2019: 9 Jan 2029, 2022: 14 Oct 2031, 2025: 10 Oct 2034).
- The versions of OpenSSH, OpenSSL, Java (named OpenJDK when `java -version` says so), IIS and Microsoft SQL Server (the instance's patch level from the registry; the instance's name is never sent) when they're there.
- Installed programs whose names match `EXTRA_SOFTWARE_PATTERNS` (default `Mitel*`), one row each, and Apache Tomcat.
  The rest of the installed programs list is never sent.
- The SSH name in `PRISM_INFRA_SSH_HOST`, if you set one.
- Each component has a short note saying where its version came from, never a path.
  It never sends passwords, keys, tokens, users, paths, files or logs, and Prism refuses a whole report that has any.
- Users And Access isn't in the Windows script yet.

### The Windows Posture Report

From 2.0.0 the Windows script sends the posture report too, on the same terms as the Linux script (Patch And Security above): after the facts, when Prism says it's due or with `-Posture`, off with `POSTURE_ENABLED=0`, and `-PrintPosture` prints it without sending.

- **It sends**: the build with its update number (10.0.17763.9625) and the product name; installed updates (`Get-HotFix`, newest first) and when the newest went in; pending updates from **Windows Update's own search** (`IsInstalled=0 and IsHidden=0`: KB, title, classification and severity), the three reboot-pending signals (CBS, Windows Update, pending file renames); installed programs (name, version, publisher); each SQL Server instance's build, level, update level and edition (`SERVERPROPERTY`, signed in as the server itself, else the registry's patch level); every Java runtime under Program Files, Program Files (x86) and ProgramData (its version, vendor, folder and owning program); what listens (`Get-NetTCPConnection` and `Get-NetUDPEndpoint` with process names); each TLS port's certificate and accepted protocols; and the hygiene facts: Defender's real-time protection and signature age, each firewall profile, SMBv1, RDP and Network Level Authentication, time sync (`w32tm`), free space on each local disk, and each SQL Server instance's newest backup (msdb).
- **Only with `ACCESS_ENABLED=1`** in the settings file: the local Administrators' names.
- **Windows Update is searched, never used to download or install**: the search runs in its own background job and is stopped after 3 minutes; a server pointed at WSUS searches WSUS.
  It's the script's only contact with anything but Prism.
- A `java.exe` without a `release` file is run (`-version`) only when it and its folders belong to SYSTEM, Administrators or TrustedInstaller and no ordinary user can change them (ProgramData's folders usually let users add files, so those are read from the program's file version instead); `C:\Users` is never looked at.
- **Run it as SYSTEM** (the scheduled task in step 4 does) for the full picture: SMBv1, Defender, SQL Server and some process names need more rights than an ordinary account, and what can't be read is left out.
- The whole report takes about three minutes at most, as the Windows Update search runs while the rest is collected.

### 1. Get The Script

The Windows files are published with the Linux script, to the same public repository, each with a checksum file (the run's summary in Actions → Publish Infra Script prints their pinned addresses and checksums).
Fetch a **pinned** address (a commit or a tag, never a branch) and check each file's checksum before you use it.
Run this in PowerShell as Administrator, with the address and checksums from the run summary.

```powershell
$dir = 'C:\ProgramData\PrismInfra'
New-Item -ItemType Directory -Force $dir | Out-Null
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$base = 'https://raw.githubusercontent.com/<owner>/<repo>/<commit>'
foreach ($f in 'prism-infra-report.ps1', 'prism-infra-report.bat') { Invoke-WebRequest -UseBasicParsing "$base/$f" -OutFile "$dir\$f" }
Get-FileHash "$dir\prism-infra-report.ps1", "$dir\prism-infra-report.bat" -Algorithm SHA256 | Format-Table Hash, Path
```

Compare each hash with the run summary's `ps1 sha256` and `bat sha256` (case doesn't matter) and stop if either differs.
A file fetched with `Invoke-WebRequest` isn't marked as downloaded, so it runs without a prompt; if you copied it from a share instead, run `Unblock-File` on both first.
Or copy the two files from a checkout with `scp` or a share, which needs nothing public.
To update a server later, run the same commands with the newer commit and checksums, then `-Print` to check.
From 2.1.0, add `PRISM_INFRA_UPDATE_REPO=<owner>/<repo>` to the settings file and later versions come from **Update Script** in Prism instead (Updating From Prism, above); the folder must stay locked to SYSTEM and Administrators, or the script won't replace itself.

### 2. Write Its Settings

Run these in PowerShell as Administrator.
The folder is locked to SYSTEM and Administrators first, so the settings file made in it can't be read by other users (`*S-1-5-18` is SYSTEM and `*S-1-5-32-544` is Administrators, whatever language Windows is in).
The file is read as text, never run, and the script warns if other users can read it.

```powershell
icacls C:\ProgramData\PrismInfra /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
@'
PRISM_INFRA_URL=https://<report address from Prism>.lambda-url.ap-southeast-2.on.aws/
PRISM_INFRA_KEY=ivk_<the key Prism showed once>
# PRISM_INFRA_SSH_HOST=server.example.net
# EXTRA_SOFTWARE_PATTERNS=Mitel* Veeam*
# POSTURE_ENABLED=0
# ACCESS_ENABLED=1
'@ | Set-Content -Path C:\ProgramData\PrismInfra\prism-infra.conf -Encoding ASCII
```

### 3. Check It

Nothing here changes the server.
`-Print` shows the report and sends nothing; it needs no settings.

```powershell
C:\ProgramData\PrismInfra\prism-infra-report.bat -Print
C:\ProgramData\PrismInfra\prism-infra-report.bat -PrintPosture
C:\ProgramData\PrismInfra\prism-infra-report.bat; "exit code: $LASTEXITCODE"
```

The second command is quiet when it works and prints `exit code: 0`; the server should show as **Fresh** in Prism straight away.

### 4. Run It Every Hour And At Boot

Task Scheduler is the Windows cron: built in, runs as SYSTEM with nobody signed in, and keeps a history.
Run these as Administrator, using your own minute instead of 17 so servers don't all report at once.

```powershell
schtasks /Create /F /TN "Prism Infra Report" /SC HOURLY /ST 00:17 /RU SYSTEM /RL HIGHEST /TR C:\ProgramData\PrismInfra\prism-infra-report.bat
schtasks /Create /F /TN "Prism Infra Report (Boot)" /SC ONSTART /DELAY 0002:00 /RU SYSTEM /RL HIGHEST /TR C:\ProgramData\PrismInfra\prism-infra-report.bat
```

Test the task itself, which runs it as SYSTEM, the way it will run for real:

```powershell
schtasks /Run /TN "Prism Infra Report"
Start-Sleep 10
schtasks /Query /TN "Prism Infra Report" /V /FO LIST | Select-String "Last Run Time|Last Result"
```

`Last Result: 0` means it worked.
Any other number means it didn't: run the `.bat` by hand (step 3) to see the one-line reason.
Prism accepts one report a minute per server, so the hourly run and a restart close together are fine.

### Updating, Replacing The Key, Retiring

- **Update:** fetch the new pinned `.ps1` and `.bat` over the old ones (step 1), check their hashes and run `-Print`; the next scheduled run uses them.
- **Replace the key:** press **New Key** in Prism, put it in `PRISM_INFRA_KEY` in `C:\ProgramData\PrismInfra\prism-infra.conf` and run the `.bat` once; the old key stops the moment the new one is made.
- **Retire:** `schtasks /Delete /F /TN "Prism Infra Report"`, the same for `"Prism Infra Report (Boot)"`, then delete `C:\ProgramData\PrismInfra`.
  **Retire** in Prism stops the key at once.

### When The Windows Script Fails

It prints one line to stderr and exits with 1 (Task Scheduler shows that as the last result); the lines are the ones in When It Fails below.
It needs outbound HTTPS (443) to `*.lambda-url.ap-southeast-2.on.aws`, and uses TLS 1.2.
A proxy hasn't been tried with it.

## Replacing The Key

Press **New Key** on the server in Prism, put the new key in `PRISM_INFRA_KEY` in `/etc/prism-infra.conf`, and run the script once.
The old key stops working the moment the new one is made, so do both together.
Replace a key whenever someone who had it leaves, or if it may have been seen.

## Retiring A Server

**Retire** in Prism keeps the server's record and stops its key at once.
On the server, remove `/etc/cron.d/prism-infra` (or disable the timer), `/etc/prism-infra.conf` and `/usr/local/sbin/prism-infra-report`.
**Restore** brings the record back; it needs a new key.

## When It Fails

It's quiet when it works, and otherwise prints one line to stderr and exits non-zero (cron emails it to root).

- `Prism refused the key (401)`: the key was replaced or the server retired; get a new key.
- `Prism answered 400: …`: the report broke a rule, and the reason follows (an unexpected field, a value too long); run `--print` to see the report.
- `Prism answered 413`: the report is over 100 KB; narrow `EXTRA_RPM_PATTERNS`.
- `Prism is busy (429)`: AWS turned the request away; the next run sends it again.
- `couldn't reach Prism`: no outbound HTTPS, or a proxy is needed.
- `… the posture report …`: the facts were still sent.
  `warning: this Prism doesn't take the posture report yet (404)` means Prism hasn't been updated for it (the run still counts as worked); `413` means it's over 1 MB; a `400` gives the reason (run `--print-posture`).
- `… Users And Access …`: only with `ACCESS_ENABLED=1`; the facts were still sent.
  A `404` means Prism hasn't been updated for it yet; a `400` gives the reason (run `--print-access`); over 100 KB, leave accounts out with `ACCESS_IGNORE_USERS`.

It tries three times, 5 seconds apart, when Prism can't be reached or answers with a server error, and never resends a report Prism refused.

A second report within a minute (a restart close to the hourly run) is skipped by Prism and isn't an error.

## Versions

- **2.0.0** (21 Dec 2026): the posture report (Patch And Security, above), `--print-posture` and `--posture` (`-PrintPosture` and `-Posture` on Windows), and the settings `POSTURE_ENABLED` and `BACKUP_GLOB`; the Windows script goes from 1.0.0 to 2.0.0 to match.
  The facts report is exactly 1.2.0's apart from `scriptVersion` (`tests/infra/collect-send.test.mjs` checks it byte for byte).
  **Update Prism before the servers**: a Prism from before it never asks for the posture report, and answers 404 to `--posture`, which the script reports as a warning.
- **1.2.0** (12 Dec 2026): Users And Access, off unless `ACCESS_ENABLED=1` (above), and `--print-access`.
  With it off, the facts report is exactly 1.1.0's apart from `scriptVersion`, and nothing new runs, so it can go on any server before Prism is updated.
  Checked on macOS (sh and dash), and as root in Rocky Linux 8, Ubuntu 24.04 (dash, mawk) and Amazon Linux 2023 containers with real accounts, `/etc/shadow`, `sudo`, `sshd -T` and `wtmp` and `btmp` records; not on Mitel Standard Linux.
- **1.1.0** (12 Dec 2026): a note on every component saying where its version came from (never a path), the OS's end of life from `SUPPORT_END`, OpenJDK named as such, Tomcat as Apache Tomcat, Apache httpd, and one row per Mitel product when `EXTRA_RPM_PATTERNS` isn't set.
  It needs Prism's report check from 12 Dec 2026 (it sends `eol`), so update Prism before the servers.
  The renamed and new components make each server's first 1.1.0 report count as changed software, so each starts one vulnerability check.
- **1.0.0** (11 Dec 2026): the first version.

`PRISM_INFRA_ETC` (environment only) reads `os-release`, the release files, and for Users And Access `passwd`, `shadow`, `group` and `login.defs`, from another folder than `/etc`; `PRISM_INFRA_LOG` reads `btmp`, `wtmp`, `secure` and `auth.log` from another folder than `/var/log`.
Both are for the script's own tests.
