#!/bin/sh
# OneView Prism: Connect Tel Hub → Infra report script (docs/connecttel-hub-infra.md, infra/agent/README.md).
#
# Runs on one of Connect Tel's servers (RHEL, Rocky, Mitel Standard Linux, Ubuntu, Debian, Amazon Linux), collects what
# the server knows about itself and posts it to Prism with this server's own key. Needs only sh and curl.
#
# It sends: hostname, IPv4 addresses, OS name and version (and its end of life, when os-release has SUPPORT_END), kernel,
# when the server last started, and the versions of OpenSSH, OpenSSL, Java, Tomcat, Apache httpd, Mitel Standard Linux,
# Mitel products (MiCollab) and any packages matching EXTRA_RPM_PATTERNS, each with a short note of where the version came
# from (the command or package). It never sends passwords, keys, tokens, users, paths, files or logs, and Prism refuses a
# report that tries.
#
# Posture (2.0.0): after the facts and before Users And Access, a report to <address>posture when Prism's answer to the
# facts says one is due (about once a day) or with --posture: every installed package, the running and installed kernels,
# whether a reboot is needed, the updates the package manager's own cache already lists, the enabled repositories' names,
# every Java runtime (its folder and owning package), what listens, each TLS port's certificate and protocols, and the
# hygiene facts (SSH root and password logins, fail2ban, time sync, free disk, the newest backup when BACKUP_GLOB is set).
# Read-only: dnf and yum only ever with -C (their own cache), so no repository is contacted and nothing is installed,
# updated or refreshed. UID 0 and wheel account names only with ACCESS_ENABLED=1.
#
# Users And Access (1.2.0), only with ACCESS_ENABLED=1: after the facts, a second report to <address>access with local
# accounts, their groups, sudo (none, some or all commands; never the commands), the SSH settings that matter, recent
# logins (account, time, ssh or console) and failed-login counts. Never a password hash, key, command, log line, address
# or a name someone typed that isn't an account. Off by default: until it's set, none of it runs.
#
# Settings, from the environment or /etc/prism-infra.conf (KEY=value lines, chmod 600, owned by the user running this):
#   PRISM_INFRA_URL        Prism's report address (Connect Tel Hub → Infra shows it), https only
#   PRISM_INFRA_KEY        this server's key (ivk_…), from Infra → the server → New Key
#   PRISM_INFRA_SSH_HOST   optional: the name or address people SSH to, shown in Prism
#   EXTRA_RPM_PATTERNS     optional: package name patterns to report as well, one row each, e.g. "mitel-* asterisk*" (rpm,
#                          else dpkg). Unset on a Mitel server, it reports one row per Mitel product instead.
#   ACCESS_ENABLED         optional: 1 sends Users And Access too (run as root for sudo, shadow, keys and failed logins)
#   ACCESS_IGNORE_USERS    optional: account names to leave out of Users And Access, e.g. "backup svc-monitor"
#   POSTURE_ENABLED        optional: 0 never sends the posture report (it's on otherwise)
#   BACKUP_GLOB            optional: where this server's backups are, e.g. "/var/backups/*.tgz"; the newest match's time
#                          (never its name) goes in the posture report
#   PRISM_INFRA_UPDATE_REPO optional: owner/repo of the public copy of this script. Set, the script updates itself when
#                          someone presses Update Script in Prism (2.1.0); unset, it never does
#
# Update Script (2.1.0): when Prism's answer to the facts offers a newer version ("update": version and sha256), and
# PRISM_INFRA_UPDATE_REPO is set, the script fetches that version's tag from the public copy on raw.githubusercontent.com
# (the repository named in this server's own settings, never an address from Prism), checks its sha256 against Prism's
# and its syntax, and only then puts it in place of itself, owned and moded as before. It never downgrades, never runs
# the new file in this run, and changes nothing else. Prism alone can't choose the code: it can only offer a version
# already published to the public copy, whose checksum must match the one built from Prism's own repository.
#
# Usage: prism-infra-report.sh [--print] [--print-access] [--print-posture] [--posture] [--config FILE]
#   --print          print the report (JSON) instead of sending it, and Users And Access on a second line when
#                    ACCESS_ENABLED=1; needs no settings and sends nothing
#   --print-access   print only what Users And Access would send, whatever ACCESS_ENABLED says; sends nothing
#   --print-posture  print only what the posture report would send; needs no settings and sends nothing
#   --posture        send the posture report on this run, whether or not Prism says it's due
# Quiet when it works; a message on stderr and a non-zero exit when it doesn't.

SCRIPT_VERSION="2.1.0"
CONF="/etc/prism-infra.conf"
PRINT=0
PRINT_ACCESS=0
PRINT_POSTURE=0
POSTURE_NOW=0
MAX_COMPONENTS=200
TAB=$(printf '\t')
# Where os-release and the release files are read from: /etc, except in the script's own tests.
ETC="${PRISM_INFRA_ETC:-/etc}"

# cron gives a short PATH: add the usual folders after it (ip, sysctl and rpm may be in sbin).
PATH="${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
umask 077

while [ $# -gt 0 ]; do
  case "$1" in
    --print) PRINT=1 ;;
    --print-access) PRINT_ACCESS=1 ;;
    --print-posture) PRINT_POSTURE=1 ;;
    --posture) POSTURE_NOW=1 ;;
    --config) shift; CONF="$1" ;;
    --version) echo "$SCRIPT_VERSION"; exit 0 ;;
    -h|--help) sed -n '2,44p' "$0"; exit 0 ;;
    *) echo "prism-infra-report: unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

fail() {
  echo "prism-infra-report: $*" >&2
  exit 1
}

have() { command -v "$1" >/dev/null 2>&1; }

# One setting: the environment first, else the config file (read as text, never run).
setting() {
  eval "_v=\${$1:-}"
  if [ -z "$_v" ] && [ -r "$CONF" ]; then
    _v=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | tail -n 1 | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
  fi
  printf '%s' "$_v"
}

# A JSON string: control characters dropped (tabs and line breaks become spaces, runs of spaces one), trimmed, cut to
# $2 characters, then backslashes and quotes escaped.
json_str() {
  _s=$(printf '%s' "$1" | tr '\t\n' '  ' | tr -d '\000-\010\013-\037\177' | tr -s ' ' | cut -c "1-${2:-200}")
  _s=$(printf '%s' "$_s" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/\\/\\\\/g' -e 's/"/\\"/g')
  printf '"%s"' "$_s"
}

COMPONENTS=""
NCOMP=0
# add_component NAME CURRENT [NOTES] [EOL]
# NOTES says where the version came from (a command's output or a package), never a path; EOL is YYYY-MM-DD or nothing.
add_component() {
  _n=$(json_str "$1" 80)
  [ "$_n" = '""' ] && return 0
  [ "$NCOMP" -lt "$MAX_COMPONENTS" ] || return 0
  _c="{\"name\":$_n,\"current\":$(json_str "$2" 120)"
  if [ -n "${3:-}" ]; then _c="$_c,\"notes\":$(json_str "$3" 300)"; fi
  if printf '%s' "${4:-}" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'; then _c="$_c,\"eol\":\"$4\""; fi
  _c="$_c}"
  if [ -n "$COMPONENTS" ]; then COMPONENTS="$COMPONENTS,$_c"; else COMPONENTS="$_c"; fi
  NCOMP=$((NCOMP + 1))
}

# The package that owns a file, as "rpm name-version-release" or "deb name version"; nothing when none does. Only the
# package is printed, never the file's path.
pkg_of() {
  [ -n "${1:-}" ] || return 0
  _f=$(readlink -f "$1" 2>/dev/null) || _f="$1"
  [ -n "$_f" ] || _f="$1"
  if have rpm; then
    _p=$(rpm -qf --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' "$_f" 2>/dev/null | head -n 1)
    # An unowned file answers "file … is not owned by any package": only a package name passes.
    if printf '%s' "$_p" | grep -Eq '^[A-Za-z0-9._+-]+$'; then printf 'rpm %s' "$_p"; return 0; fi
  fi
  if have dpkg-query; then
    _p=$(dpkg-query -S "$_f" 2>/dev/null | head -n 1 | cut -d: -f1)
    if printf '%s' "$_p" | grep -Eq '^[a-z0-9][a-z0-9.+-]*$'; then
      _v=$(dpkg-query -W -f='${Version}\n' "$_p" 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9.+~:-')
      printf 'deb %s %s' "$_p" "$_v"
    fi
  fi
}

# with_pkg TEXT FILE: "TEXT; rpm …" when a package owns FILE, else TEXT.
with_pkg() {
  _w=$(pkg_of "${2:-}")
  if [ -n "$_w" ]; then printf '%s; %s' "$1" "$_w"; else printf '%s' "$1"; fi
}

TMP=$(mktemp -d 2>/dev/null || mktemp -d -t prisminfra) || fail "can't make a temporary folder"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 1' INT TERM

# ------------------------------------------------------------------ users and access (ACCESS_ENABLED=1 only)
#
# Each step stands alone: quiet when it fails (its value is left out, never guessed), time-limited where `timeout`
# exists, in the C locale and UTC, and the whole collection stops asking per account after ACCESS_SECONDS. What is
# secret stays inside the awk that reads it: a password hash, a key, a sudo command, a log line, an address or a name
# someone typed. Only names of accounts this server has, enums, counts and times leave it.

# Where btmp, wtmp, secure and auth.log are: /var/log, except in the script's own tests.
LOGDIR="${PRISM_INFRA_LOG:-/var/log}"
ACCESS_SECONDS=120

access_on() { [ "$(setting ACCESS_ENABLED)" = 1 ]; }

# tm SECONDS COMMAND…: the command, stopped after SECONDS where `timeout` exists.
tm() {
  _secs=$1
  shift
  if have timeout; then timeout "$_secs" "$@"; else "$@"; fi
}

# Dates in awk with no extensions: days from 1970 to a date and back, month names, and "Mon Dec  1 10:00:00 2026"
# (last, lastb) or "Mon Dec  1 10:00:00 +0000 2026" (lastlog) starting at a field. safe() is a plain account or group name.
AWK_LIB='
function dfc(y, m, d,   era, yoe, mp, doy) {
  if (m <= 2) y -= 1
  era = int(y / 400); yoe = y - era * 400; mp = (m > 2) ? m - 3 : m + 9
  doy = int((153 * mp + 2) / 5) + d - 1
  return era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468
}
function cfd(z,   era, doe, yoe, y, doy, mp, d, m) {
  z += 719468; era = int(z / 146097); doe = z - era * 146097
  yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
  y = yoe + era * 400; doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
  mp = int((5 * doy + 2) / 153); d = doy - int((153 * mp + 2) / 5) + 1; m = (mp < 10) ? mp + 3 : mp - 9
  if (m <= 2) y += 1
  return sprintf("%04d-%02d-%02d", y, m, d)
}
function mon(s,   i) { if (length(s) != 3) return 0; i = index("JanFebMarAprMayJunJulAugSepOctNovDec", s); return (i % 3 == 1) ? (i + 2) / 3 : 0 }
function iso(t,   r) { r = t % 86400; return cfd(int(t / 86400)) "T" sprintf("%02d:%02d:%02dZ", int(r / 3600), int(r % 3600 / 60), r % 60) }
function hms(s,   p) { split(s, p, ":"); return p[1] * 3600 + p[2] * 60 + p[3] }
function dateAt(i) { return $i ~ /^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$/ && mon($(i + 1)) && $(i + 2) ~ /^[0-9][0-9]?$/ && $(i + 3) ~ /^[0-2][0-9]:[0-5][0-9]:[0-6][0-9]$/ && $(i + 4) ~ /^[12][0-9][0-9][0-9]$/ }
function epochAt(i) { return dfc($(i + 4) + 0, mon($(i + 1)), $(i + 2) + 0) * 86400 + hms($(i + 3)) }
function dateTzAt(i) { return $i ~ /^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$/ && mon($(i + 1)) && $(i + 2) ~ /^[0-9][0-9]?$/ && $(i + 3) ~ /^[0-2][0-9]:[0-5][0-9]:[0-6][0-9]$/ && $(i + 4) ~ /^[+-][0-9][0-9][0-9][0-9]$/ && $(i + 5) ~ /^[12][0-9][0-9][0-9]$/ }
function epochTzAt(i,   z, t) {
  z = $(i + 4); t = dfc($(i + 5) + 0, mon($(i + 1)), $(i + 2) + 0) * 86400 + hms($(i + 3))
  return t - (substr(z, 1, 1) == "-" ? -1 : 1) * (substr(z, 2, 2) * 3600 + substr(z, 4, 2) * 60)
}
function safe(s, max) { return length(s) <= max && s ~ /^[A-Za-z0-9_.][A-Za-z0-9_.@+-]*[$]?$/ }
'

# Failed logins: every account name on this server (to tell a real account from a made-up one), the window, and the
# count. A name that isn't an account is never printed or kept: it can be a password typed in the wrong box.
AWK_FAILED='
function known_names(   l, f) { while ((getline l < pw) > 0) { split(l, f, ":"); if (f[1] != "") known[f[1]] = 1 } close(pw) }
function rfc(s,   t, z) {
  t = dfc(substr(s, 1, 4) + 0, substr(s, 6, 2) + 0, substr(s, 9, 2) + 0) * 86400 + hms(substr(s, 12, 8))
  z = substr(s, 20); sub(/^[.][0-9]+/, "", z); gsub(/:/, "", z)
  if (z ~ /^[+-][0-9][0-9][0-9][0-9]$/) t -= (substr(z, 1, 1) == "-" ? -1 : 1) * (substr(z, 2, 2) * 3600 + substr(z, 4, 2) * 60)
  return t
}
function count(s,   r, rest, k, n) {
  r = 1
  if (match(s, /message repeated [0-9]+ times: \[ /)) r = substr(s, RSTART + 17) + 0
  if (s ~ /Failed (password|keyboard-interactive\/pam) for invalid user /) { bad += r; return }
  if (!match(s, /Failed (password|keyboard-interactive\/pam) for /)) return
  rest = substr(s, RSTART + RLENGTH); k = index(rest, " from "); n = k ? substr(rest, 1, k - 1) : ""
  if (n in known) good += r; else bad += r
}
function result() { printf "{\"total\":%d,\"validAccounts\":%d,\"invalid\":%d,\"countedFrom\":\"%s\"}", good + bad, good, bad, src }
'

# sudo -l -U ACCOUNT, reduced to its level (none, limited, all or unknown) and whether any rule skips the password.
AWK_SUDO='
/is not allowed to run sudo/ { no = 1 }
/^Matching Defaults entries/ { defs = 1 }
defs && !on && /!authenticate/ { noauth = 1 }
/may run the following commands/ { on = 1; next }
on && /^[ \t]+\(/ {
  rules++; s = $0
  if (s ~ /NOPASSWD:/) nopw = 1
  sub(/^[ \t]*\([^)]*\)[ \t]*/, "", s)
  n = split(s, c, ",")
  for (k = 1; k <= n; k++) { x = c[k]; while (match(x, /^[ \t]*[A-Z_]+:[ \t]*/)) x = substr(x, RLENGTH + 1); gsub(/^[ \t]+|[ \t]+$/, "", x); if (x == "ALL") all = 1 }
}
END { if (rules) print (all ? "all" : "limited"), ((nopw || noauth) ? 1 : 0); else if (no) print "none", 0; else print "unknown", "-" }
'

# access_keys ACCOUNT UID HOME: how many lines (not blank, not comments) its authorized_keys files have, never the keys.
# Read only where sshd would read it for that account: a regular file the account owns, or one root owns that anyone can
# read. A symlink or any other file makes the count unknown ("-"), so a person can't point their key file (or their .ssh
# folder) at one only root can read and have it counted.
access_keys() {
  _total=0
  _unknown=0
  set -f
  for _p in $AKF; do
    [ "$_p" = none ] && continue
    _f=$(awk -v p="$_p" -v h="$3" -v u="$1" -v n="$2" 'BEGIN {
      for (i = 1; i <= length(p); i++) {
        c = substr(p, i, 1)
        if (c == "%" && i < length(p)) { d = substr(p, ++i, 1); o = o (d == "h" ? h : d == "u" ? u : d == "U" ? n : d == "%" ? "%" : "%" d) }
        else o = o c
      }
      if (substr(o, 1, 1) != "/") o = (h == "-" ? "" : h "/" o)
      print o }')
    [ -n "$_f" ] || continue
    if [ -L "$_f" ]; then
      _unknown=1
    elif [ -f "$_f" ]; then
      # Its owner (ls -n: a number) and whether anyone can read it (the 8th character of its mode).
      _own=$(ls -ln "$_f" 2>/dev/null | awk -v u="$2" 'NR == 1 { print ($3 == u || ($3 == "0" && substr($1, 8, 1) == "r")) ? 1 : 0 }')
      if [ -r "$_f" ] && [ "$_own" = 1 ]; then
        _c=$(tm 5 awk 'NF && $1 !~ /^#/ { n++ } END { print n + 0 }' "$_f" < /dev/null 2>/dev/null)
        case "$_c" in ''|*[!0-9]*) _unknown=1 ;; *) _total=$((_total + _c)) ;; esac
      else
        _unknown=1
      fi
    fi
  done
  set +f
  if [ "$_unknown" = 1 ]; then printf '%s' "-"; else printf '%s' "$_total"; fi
}

# The access report (JSON) on stdout. Run in a subshell: its settings (UTC, C locale) stay in it.
access_report() {
  LOCAL_NOW=$(date '+%Y %m %d %H %M %S')
  TZ=UTC
  LC_ALL=C
  export TZ LC_ALL
  START=$(date +%s)
  DEADLINE=$((START + ACCESS_SECONDS))
  ROOT=0
  [ "$(id -u 2>/dev/null)" = 0 ] && ROOT=1
  IGNORE=$(setting ACCESS_IGNORE_USERS | tr -cs 'A-Za-z0-9_.@+$-' ' ')
  for _f in acc lastlog wtmp logins peracc sshd; do : > "$TMP/$_f"; done

  # Where people's accounts start.
  UID_MIN=$(awk '$1 == "UID_MIN" && $2 ~ /^[0-9]+$/ { v = $2 } END { print v }' "$ETC/login.defs" 2>/dev/null)
  case "$UID_MIN" in ''|*[!0-9]*) UID_MIN=1000 ;; esac

  # The SSH daemon's settings in effect (never sshd_config read by hand): nothing from it when it fails.
  tm 10 sshd -T < /dev/null > "$TMP/sshd" 2>/dev/null || : > "$TMP/sshd"
  S_ROOT=$(awk '$1 == "permitrootlogin" { print $2; exit }' "$TMP/sshd")
  S_PW=$(awk '$1 == "passwordauthentication" { print $2; exit }' "$TMP/sshd")
  S_EMPTY=$(awk '$1 == "permitemptypasswords" { print $2; exit }' "$TMP/sshd")
  S_PUB=$(awk '$1 == "pubkeyauthentication" { print $2; exit }' "$TMP/sshd")
  S_PORT=$(awk '$1 == "port" { print $2; exit }' "$TMP/sshd")
  AKF=$(awk '$1 == "authorizedkeysfile" { $1 = ""; sub(/^ +/, ""); print; exit }' "$TMP/sshd")
  [ -n "$AKF" ] || AKF=".ssh/authorized_keys .ssh/authorized_keys2"

  # People can also sign in from a directory (SSSD or nslcd running): the list is local accounts only.
  RD=""
  if have systemctl; then
    if tm 5 systemctl is-active --quiet sssd < /dev/null 2>/dev/null || tm 5 systemctl is-active --quiet nslcd < /dev/null 2>/dev/null; then RD=true; else RD=false; fi
  elif have pgrep; then
    if pgrep -x sssd >/dev/null 2>&1 || pgrep -x nslcd >/dev/null 2>&1; then RD=true; else RD=false; fi
  fi

  # Accounts from /etc/passwd (people from UID_MIN to 59999, and UID 0), with what /etc/shadow says about each (read
  # only here; its hash never leaves this awk) and their groups from /etc/group. Records: A (an account), X (extra UID 0
  # accounts), E (accounts with an empty password), G (members of wheel, sudo, admin).
  PASSWD=/dev/null
  SHADOW=/dev/null
  GROUP=/dev/null
  if [ -r "$ETC/passwd" ]; then PASSWD="$ETC/passwd"; fi
  if [ -r "$ETC/shadow" ]; then SHADOW="$ETC/shadow"; fi
  if [ -r "$ETC/group" ]; then GROUP="$ETC/group"; fi
  HAVE_SHADOW=0
  if [ "$SHADOW" != /dev/null ]; then HAVE_SHADOW=1; fi
  awk -F: -v uidmin="$UID_MIN" -v today=$((START / 86400)) -v ign=" $IGNORE " -v hs="$HAVE_SHADOW" "$AWK_LIB"'
    phase == 1 {
      if ($1 == "" || ($1 in uid) || $3 !~ /^[0-9]+$/) next
      uid[$1] = $3 + 0; gid[$1] = $4; home[$1] = $6; sh[$1] = $7; order[++np] = $1; next
    }
    phase == 2 {
      if ($1 == "") next
      if ($2 == "") empties++
      if (!($1 in uid) || ($1 in seen)) next
      seen[$1] = 1; c = substr($2, 1, 1)
      lk[$1] = (c == "!" || c == "*") ? 1 : 0
      ep[$1] = ($2 == "") ? 1 : 0
      ex[$1] = ($8 ~ /^[0-9]+$/ && $8 + 0 >= 1 && $8 + 0 <= today) ? 1 : 0
      pc[$1] = ($3 ~ /^[0-9]+$/ && $3 + 0 >= 1 && $3 + 0 <= today + 1) ? cfd($3 + 0) : "-"
      next
    }
    phase == 3 {
      if ($1 == "" || $3 !~ /^[0-9]+$/) next
      if (!($3 in gname)) gname[$3] = $1
      if (!($1 in gidn)) { gorder[++ng] = $1; gidn[$1] = $3; mem[$1] = $4 }
      next
    }
    function want(n) { return !index(ign, " " n " ") && safe(n, 64) }
    function account(n,   g, k, list, cnt, s, h, a, b, c, d) {
      list = ""; cnt = 0
      g = gname[gid[n]]
      if (g != "" && safe(g, 40)) { list = g; cnt = 1; had[n "," g] = 1 }
      for (k = 1; k <= ng && cnt < 20; k++) {
        g = gorder[k]
        if (index("," mem[g] ",", "," n ",") && !((n "," g) in had) && safe(g, 40)) { list = list (cnt++ ? "," : "") g; had[n "," g] = 1 }
      }
      s = (sh[n] ~ /\/(nologin|false|sync|shutdown|halt)$/) ? "nologin" : "login"
      h = home[n]
      if (h == "" || h ~ /\t/) h = "-"
      if (list == "") list = "-"
      # Not in /etc/shadow (or it is unreadable): its password facts are unknown, so left out.
      if (n in seen) { a = lk[n]; b = ep[n]; c = ex[n]; d = pc[n] } else { a = "-"; b = "-"; c = "-"; d = "-" }
      printf("A\t%s\t%.0f\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", n, uid[n], h, s, a, b, c, d, list)
    }
    END {
      for (k = 1; k <= np; k++) { n = order[k]; if (uid[n] == 0 && n != "root" && safe(n, 64) && nx < 10) xs = xs (nx++ ? "," : "") n }
      print "X\t" (xs == "" ? "-" : xs)
      print "E\t" (hs ? empties + 0 : "-")
      for (k = 1; k <= np && na < 200; k++) { n = order[k]; if (uid[n] == 0 && want(n)) { account(n); na++ } }
      for (k = 1; k <= np && na < 200; k++) {
        n = order[k]
        if (uid[n] >= uidmin && uid[n] < 60000 && n != "nobody" && want(n)) { account(n); na++ }
      }
      split("wheel sudo admin", sg, " ")
      for (j = 1; j <= 3; j++) {
        g = sg[j]
        if (!(g in gidn)) continue
        out = ""; cnt = 0; split("", got)
        m = split(mem[g], ms, ",")
        for (k = 1; k <= m && cnt < 20; k++) if (want(ms[k]) && !(ms[k] in got)) { got[ms[k]] = 1; out = out (cnt++ ? "," : "") ms[k] }
        for (k = 1; k <= np && cnt < 20; k++) { n = order[k]; if (gid[n] == gidn[g] && want(n) && !(n in got)) { got[n] = 1; out = out (cnt++ ? "," : "") n } }
        print "G\t" g "\t" (out == "" ? "-" : out)
      }
    }' phase=1 "$PASSWD" phase=2 "$SHADOW" phase=3 "$GROUP" > "$TMP/acc" 2>/dev/null

  # Each account's last login (lastlog): its time, or never. The port and address columns are never printed.
  if have lastlog; then
    tm 15 lastlog < /dev/null 2>/dev/null | awk -v now="$START" "$AWK_LIB"'
      NR == 1 { next }
      index($0, "**Never logged in**") { print $1 "\tnever"; next }
      { for (i = 2; i <= NF - 5; i++) if (dateTzAt(i)) { t = epochTzAt(i); if (t >= 946684800 && t <= now + 86400) print $1 "\t" iso(t); break } }' > "$TMP/lastlog"
  fi

  # Logins from wtmp (last): L, the newest 50 of the last 30 days, as account, time and how (ssh, console or other,
  # worked out here from the terminal and address, which are then dropped); F, each account's newest login of any age.
  # Picked by time, not by the order last prints them in, so a record out of order (a clock step) changes nothing.
  if have last; then
    if [ -e "$LOGDIR/wtmp" ]; then set -- -f "$LOGDIR/wtmp"; else set --; fi
    tm 15 last "$@" -F -w -i < /dev/null 2>/dev/null | awk -v now="$START" -v ign=" $IGNORE " -v out="$TMP/wtmp" "$AWK_LIB"'
      {
        d = 0
        for (i = 4; i <= NF - 4; i++) if (dateAt(i)) { d = i; break }
        if (d != 4) next
        n = $1
        if (n == "reboot" || n == "shutdown" || n == "runlevel" || !safe(n, 64) || index(ign, " " n " ")) next
        t = epochAt(4)
        if (t < 946684800 || t > now + 86400) next
        if (!(n in newest) || t > newest[n]) newest[n] = t
        if (t < now - 30 * 86400) next
        tty = $2; host = $3
        if (tty ~ /^ssh:/ || (tty ~ /^pts\// && host != "0.0.0.0" && host != "")) via = "ssh"
        else if (tty ~ /^(tty[0-9]+|console|ttyS[0-9]+|hvc[0-9]+|xvc[0-9]+|ttyAMA[0-9]+)$/) via = "console"
        else via = "other"
        printf "%.0f\t%s\t%s\t%s\n", t, n, iso(t), via
      }
      END { for (n in newest) print "F\t" n "\t" iso(newest[n]) > out }' > "$TMP/logins"
    sort -t "$TAB" -k1,1nr "$TMP/logins" | head -n 50 | awk -F "$TAB" '{ print "L\t" $2 "\t" $3 "\t" $4 }' >> "$TMP/wtmp"
  fi

  # Failed logins in the last 24 hours, counted only: from btmp (lastb) when it can be read, else the SSH lines of the
  # auth log, else the journal. A count is sent only when its source was read to the end (or well past the window).
  FAILED=""
  SINCE=$((START - 86400))
  if [ -r "$LOGDIR/btmp" ] && have lastb; then
    FAILED=$({ tm 20 lastb -f "$LOGDIR/btmp" -F -w -i < /dev/null 2>/dev/null; echo "PRISM-RC $?"; } |
      awk -v pw="$PASSWD" -v since="$SINCE" -v src=btmp "$AWK_LIB$AWK_FAILED"'
        BEGIN { known_names() }
        $1 == "PRISM-RC" && NF == 2 { rc = $2; next }
        {
          d = 0
          for (i = 1; i <= NF - 4; i++) if (dateAt(i)) { d = i; break }
          # "btmp begins …", or no date: not an attempt. A blank name (terminal and address only) is not an account.
          if (d < 3 || (d == 3 && $2 == "begins")) next
          # Newest first in a file written in order: a long run past the window means the rest is older too.
          if (epochAt(d) < since) { if (++old >= 1000) { done = 1; exit } next }
          old = 0
          n = ""
          for (k = 1; k <= d - 3; k++) n = (k > 1 ? n " " : "") $k
          if (n != "" && (n in known)) good++; else bad++
        }
        END { if (done || rc == "0") result() }')
  else
    LOG=""
    for _f in "$LOGDIR/secure" "$LOGDIR/auth.log"; do
      if [ -r "$_f" ]; then LOG=$_f; break; fi
    done
    if [ -n "$LOG" ]; then
      FAILED=$(tm 20 awk -v pw="$PASSWD" -v now="$START" -v lnow="$LOCAL_NOW" -v src=log "$AWK_LIB$AWK_FAILED"'
        BEGIN { known_names(); split(lnow, L, " "); ly = L[1] + 0; lm = L[2] + 0; le = dfc(ly, lm, L[3] + 0) * 86400 + L[4] * 3600 + L[5] * 60 + L[6] }
        $0 !~ /sshd(-session)?\[[0-9]+\]: / { next }
        $1 ~ /^[12][0-9][0-9][0-9]-[01][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-6][0-9]/ { t = rfc($1); if (t >= now - 86400 && t <= now + 3600) count($0); next }
        mon($1) && $2 ~ /^[0-9][0-9]?$/ && $3 ~ /^[0-2][0-9]:[0-5][0-9]:[0-6][0-9]$/ {
          m = mon($1); t = dfc(m > lm ? ly - 1 : ly, m, $2 + 0) * 86400 + hms($3)
          if (t >= le - 86400 && t <= le + 3600) count($0)
        }
        END { result() }' "$LOG" < /dev/null 2>/dev/null) || FAILED=""
    elif [ "$ROOT" = 1 ] && have journalctl; then
      FAILED=$({ tm 20 journalctl -q --no-pager -o cat --since=-24h -u sshd -u ssh < /dev/null 2>/dev/null; echo "PRISM-RC $?"; } |
        awk -v pw="$PASSWD" -v src=journal "$AWK_LIB$AWK_FAILED"'
          BEGIN { known_names() }
          $1 == "PRISM-RC" && NF == 2 { rc = $2; next }
          { count($0) }
          END { if (rc == "0") result() }')
    fi
  fi
  case "$FAILED" in '{"total":'*) ;; *) FAILED="" ;; esac

  # Per account, as root and within the time allowed: sudo's level and whether it asks for the password, and how many
  # authorized keys it has. Anything not found out is "-" (left out of the report).
  HAVE_SUDO=0
  if [ "$ROOT" = 1 ] && have sudo; then HAVE_SUDO=1; fi
  while IFS="$TAB" read -r kind name uid home rest; do
    [ "$kind" = A ] || continue
    level="-"
    nopw="-"
    keys="-"
    if [ "$(date +%s)" -lt "$DEADLINE" ]; then
      if [ "$HAVE_SUDO" = 1 ]; then
        # shellcheck disable=SC2046
        set -- $(tm 5 sudo -n -l -U "$name" < /dev/null 2>/dev/null | awk "$AWK_SUDO")
        level=${1:--}
        nopw=${2:--}
      fi
      if [ "$ROOT" = 1 ]; then keys=$(access_keys "$name" "$uid" "$home"); fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$name" "$level" "$nopw" "${keys:--}" >> "$TMP/peracc"
  done < "$TMP/acc"

  # The report: names are plain account and group names (safe() above), so they need no escaping.
  awk -F "$TAB" -v ver="$SCRIPT_VERSION" -v rl="$S_ROOT" -v pa="$S_PW" -v el="$S_EMPTY" -v pk="$S_PUB" -v port="$S_PORT" \
    -v uidmin="$UID_MIN" -v rd="$RD" -v failed="$FAILED" '
    function yn(v) { return v == "yes" ? "true" : "false" }
    function tf(v) { return v == "1" ? "true" : "false" }
    function arr(csv,   n, a, k, o) {
      if (csv == "-" || csv == "") return "[]"
      n = split(csv, a, ","); o = ""
      for (k = 1; k <= n; k++) o = o (k > 1 ? "," : "") "\"" a[k] "\""
      return "[" o "]"
    }
    phase == 1 && $1 == "A" { an[++na] = $2; u[$2] = $3; sh[$2] = $5; lk[$2] = $6; ep[$2] = $7; ex[$2] = $8; pc[$2] = $9; gr[$2] = $10; next }
    phase == 1 && $1 == "X" { xs = $2; next }
    phase == 1 && $1 == "E" { ec = $2; next }
    phase == 1 && $1 == "G" { gn[++ng] = $2; gm[ng] = $3; next }
    phase == 2 { if (!($1 in ll)) ll[$1] = $2; next }
    phase == 3 && $1 == "L" { lg[++nl] = "{\"account\":\"" $2 "\",\"at\":\"" $3 "\",\"via\":\"" $4 "\"}"; next }
    phase == 3 && $1 == "F" { if (!($2 in lf)) lf[$2] = $3; next }
    phase == 4 { sl[$1] = $2; np[$1] = $3; kc[$1] = $4; next }
    END {
      f = ""
      if (rl == "without-password") rl = "prohibit-password"
      if (rl == "yes" || rl == "no" || rl == "prohibit-password" || rl == "forced-commands-only") f = f ",\"rootLogin\":\"" rl "\""
      if (pa == "yes" || pa == "no") f = f ",\"authPw\":" yn(pa)
      if (el == "yes" || el == "no") f = f ",\"emptyLogin\":" yn(el)
      if (pk == "yes" || pk == "no") f = f ",\"pubAuth\":" yn(pk)
      if (port ~ /^[0-9]+$/ && port + 0 >= 1 && port + 0 <= 65535) f = f ",\"sshPort\":" port + 0
      f = f ",\"extraUid0\":" arr(xs)
      if (ec ~ /^[0-9]+$/) f = f ",\"emptyPwCount\":" ec
      if (rd == "true" || rd == "false") f = f ",\"remoteDirectory\":" rd
      if (uidmin + 0 >= 1 && uidmin + 0 <= 60000) f = f ",\"uidMin\":" uidmin + 0
      printf "{\"scriptVersion\":\"%s\",\"flags\":{%s},\"accounts\":[", ver, substr(f, 2)
      for (k = 1; k <= na; k++) {
        n = an[k]
        o = "{\"account\":\"" n "\",\"uid\":" u[n] ",\"shell\":\"" sh[n] "\""
        if (lk[n] == "0" || lk[n] == "1") o = o ",\"locked\":" tf(lk[n])
        if (ep[n] == "0" || ep[n] == "1") o = o ",\"emptyPw\":" tf(ep[n])
        if (ex[n] == "0" || ex[n] == "1") o = o ",\"expired\":" tf(ex[n])
        if (pc[n] ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) o = o ",\"pwdChanged\":\"" pc[n] "\""
        l = ll[n]
        if ((l == "" || l == "never") && (n in lf)) l = lf[n]
        o = o ",\"lastLogin\":\"" l "\",\"groups\":" arr(gr[n])
        s = sl[n]
        o = o ",\"sudoLevel\":\"" ((s == "none" || s == "limited" || s == "all") ? s : "unknown") "\""
        if (np[n] == "0" || np[n] == "1") o = o ",\"sudoNoPrompt\":" tf(np[n])
        if (kc[n] ~ /^[0-9]+$/) o = o ",\"authorizedCount\":" kc[n]
        printf "%s%s}", (k > 1 ? "," : ""), o
      }
      printf "],\"sudoGroups\":{"
      for (k = 1; k <= ng; k++) printf "%s\"%s\":%s", (k > 1 ? "," : ""), gn[k], arr(gm[k])
      printf "},\"logins\":["
      for (k = 1; k <= nl; k++) printf "%s%s", (k > 1 ? "," : ""), lg[k]
      printf "]"
      if (failed != "") printf ",\"failed24h\":%s", failed
      printf "}\n"
    }' phase=1 "$TMP/acc" phase=2 "$TMP/lastlog" phase=3 "$TMP/wtmp" phase=4 "$TMP/peracc"
}

if [ "$PRINT_ACCESS" = 1 ]; then
  ( access_report )
  exit $?
fi

# ------------------------------------------------------------------ posture (2.0.0)
#
# Strictly read-only (docs/connecttel-hub-infra.md → Patch And Security; the shape is amplify/shared/infra-posture.ts):
# dnf and yum only ever run with -C (their own cache, so no repository is contacted), nothing is installed, updated or
# refreshed, and the only address it talks to is Prism's. Each step is quiet when it fails (its field null, never
# guessed), time-limited where `timeout` exists, in the C locale and UTC; after POSTURE_SECONDS the steps not yet
# started (Java, then TLS) are left out.

POSTURE_SECONDS=240
TLS_SECONDS=90
MAX_PACKAGES=6000
MAX_KERNELS=20
MAX_AVAILABLE=2000
MAX_LISTENERS=400
MAX_TLS=40
MAX_JAVA=40
MAX_DISKS=40
MAX_ACCOUNTS=50
# Where the package cache and Java runtimes are looked for: /, except in the script's own tests.
ROOTFS="${PRISM_INFRA_ROOT:-}"

posture_on() { [ "$(setting POSTURE_ENABLED)" != 0 ]; }

# A file's modification time (seconds since 1970), or nothing.
mtime() {
  _m=$(stat -c %Y "$1" 2>/dev/null) || _m=$(stat -f %m "$1" 2>/dev/null)
  case "$_m" in ''|*[!0-9]*) ;; *) printf '%s' "$_m" ;; esac
}

# js(s, max): s cut to max characters as a JSON string (control characters are taken out before awk sees the text).
AWK_JSON='
function esc(s, c, r,   o, i) { o = ""; while ((i = index(s, c)) > 0) { o = o substr(s, 1, i - 1) r; s = substr(s, i + 1) } return o s }
function js(s, max) { if (max && length(s) > max) s = substr(s, 1, max); return "\"" esc(esc(s, "\\", "\\\\"), "\"", "\\\"") "\"" }
'

# Lines on stdin as a JSON array of strings (at most $1, each at most $2 characters).
json_lines() {
  tr -d '\000-\010\013-\037\177' | awk -v max="$1" -v len="${2:-200}" "$AWK_JSON"'
    $0 != "" && n < max { o = o (n++ ? "," : "") js($0, len) }
    END { print "[" o "]" }'
}

# Tab-separated package rows (name, epoch, version, release, arch, installtime) as a JSON array of arrays.
AWK_PKGS='
NF < 6 || $1 == "" || $1 == "gpg-pubkey" || n >= max { next }
{
  e = ($2 == "(none)") ? "" : $2; a = ($5 == "(none)") ? "" : $5; t = ($6 ~ /^[0-9]+$/) ? $6 + 0 : 0
  printf "%s[%s,%s,%s,%s,%s,%.0f]", (n++ ? "," : ""), js($1, 200), js(e, 10), js($3, 120), js($4, 120), js(a, 20), t
}
'

# Repository IDs that are on (enabled unless a section says enabled=0), from .repo files and yum.conf / dnf.conf.
AWK_REPOS='
function flush() { if (id != "" && tolower(id) != "main" && on && id ~ /^[A-Za-z0-9_.:-]+$/ && !(id in seen) && n < 200) { seen[id] = 1; ids[++n] = id } id = "" }
FNR == 1 { flush() }
/^[ \t]*\[.*\][ \t]*$/ { flush(); id = $0; sub(/^[ \t]*\[[ \t]*/, "", id); sub(/[ \t]*\][ \t]*$/, "", id); on = 1; next }
id != "" {
  l = tolower($0); gsub(/[ \t]/, "", l)
  if (l ~ /^enabled=(0|false|no|off)$/) on = 0
  else if (l ~ /^enabled=(1|true|yes|on)$/) on = 1
}
END { flush(); o = ""; for (k = 1; k <= n; k++) o = o (k > 1 ? "," : "") "\"" ids[k] "\""; print "[" o "]" }
'

# dnf/yum check-update (cache only) as [name, epoch:version-release, repo] rows; a name too long for its column wraps.
AWK_UPDATES='
/^(Obsoleting|Security:)/ { stop = 1 }
stop { next }
NF == 1 && $1 ~ /[.]/ { held = $1; next }
NF == 2 && held != "" { $0 = held " " $0 }
{ held = "" }
NF == 3 && $1 ~ /[.]/ && $2 ~ /^[0-9]/ && n < max {
  name = $1; sub(/[.][^.]*$/, "", name)
  printf "%s[%s,%s,%s]", (n++ ? "," : ""), js(name, 200), js($2, 120), js($3, 100)
}
'

# ss -tulpn as listeners (JSON on stdout) and, in tcpfile, the TCP ones for the TLS check: protocol, port, address
# (brackets and %interface dropped; * is every address), process name.
AWK_SS='
$1 != "tcp" && $1 != "udp" { next }
{
  p = $5; sub(/.*:/, "", p)
  a = substr($5, 1, length($5) - length(p) - 1)
  if (p !~ /^[0-9]+$/ || p + 0 < 1 || p + 0 > 65535) next
  sub(/^\[/, "", a); sub(/\]$/, "", a); sub(/%.*/, "", a)
  if (a == "*" || a == "") a = "0.0.0.0"
  proc = ""
  if (match($0, /users:\(\("[^"]*"/)) proc = substr($0, RSTART + 9, RLENGTH - 10)
  gsub(/[^A-Za-z0-9._+@:-]/, "", proc)
  k = $1 "|" p "|" a
  if ((k in seen) || n >= max) next
  seen[k] = 1
  printf "%s{\"proto\":\"%s\",\"port\":%d,\"bind\":%s,\"process\":%s}", (n++ ? "," : ""), $1, p, js(a, 64), js(proc, 64)
  if ($1 == "tcp") print p "\t" a "\t" proc > tcpfile
}
'

# trusted FILE…: each one there belongs to root (or to whoever runs this) and nobody else can write it, so running a
# program found on disk can't give anyone else a way in.
trusted() {
  for _t in "$@"; do
    [ -e "$_t" ] || continue
    ls -lnd "$_t" 2>/dev/null | awk -v me="$P_UID" 'NR == 1 { ok = ($3 == "0" || $3 == me) && substr($1, 6, 1) != "w" && substr($1, 9, 1) != "w" } END { exit ok ? 0 : 1 }' || return 1
  done
  return 0
}

# java_info ROOT JAVA: "version<TAB>vendor", from the runtime's release file, else java -version when it's safe to run.
java_info() {
  _jv=""
  _jn=""
  if [ -r "$1/release" ]; then
    _jv=$(sed -n 's/^JAVA_VERSION="\([^"]*\)".*/\1/p' "$1/release" | head -n 1)
    _jn=$(sed -n 's/^IMPLEMENTOR="\([^"]*\)".*/\1/p' "$1/release" | head -n 1)
  fi
  if [ -z "$_jv" ] && trusted "$2" "${2%/java}" "$1" "$1/lib"; then
    tm 10 "$2" -version < /dev/null > "$P/jver" 2>&1
    _jv=$(sed -n '1s/^[^"]*"\([^"]*\)".*/\1/p' "$P/jver")
    if [ -z "$_jn" ]; then
      _jn=$(head -n 3 "$P/jver" | awk '
        /Temurin/ { v = "Eclipse Adoptium" } /AdoptOpenJDK/ { v = "AdoptOpenJDK" } /Zulu/ { v = "Azul Zulu" }
        /Corretto/ { v = "Amazon Corretto" } /Red.Hat/ { v = "Red Hat" } /IBM/ { v = "IBM" }
        NR == 1 && /^openjdk/ { d = "OpenJDK" } NR == 1 && /^java version/ { d = "Oracle" }
        END { print (v != "" ? v : d) }')
    fi
  fi
  printf '%s\t%s' "$_jv" "$_jn"
}

# tls_try ADDRESS PORT [FLAG]: the protocol a handshake agreed on (nothing when none did), with the server's first
# certificate in $P/cert.pem. The old protocols are tried without the system's crypto policy and at security level 0,
# as Rocky's own policy refuses them before they're sent.
tls_try() {
  _ta="$1:$2"
  _tf=${3:-}
  rm -f "$P/tls.out" "$P/cert.pem"
  case "$_tf" in
    -tls1|-tls1_1) OPENSSL_CONF="$P/openssl.cnf" tm 4 openssl s_client -connect "$_ta" "$_tf" -cipher "$TLS_OLD" < /dev/null > "$P/tls.out" 2>&1 ;;
    '') tm 4 openssl s_client -connect "$_ta" < /dev/null > "$P/tls.out" 2>&1 ;;
    *) tm 4 openssl s_client -connect "$_ta" "$_tf" < /dev/null > "$P/tls.out" 2>&1 ;;
  esac
  awk -v cert="$P/cert.pem" '
    /-----BEGIN CERTIFICATE-----/ && !got { inc = 1 }
    inc { print > cert }
    /-----END CERTIFICATE-----/ && inc { inc = 0; got = 1 }
    /^New, / && $0 !~ /Cipher is \(NONE\)/ { ok = 1; n = $2; sub(/,$/, "", n) }
    /^[ \t]*Protocol[ \t]*:/ { p = $0; sub(/^[ \t]*Protocol[ \t]*:[ \t]*/, "", p) }
    /no protocols available/ { cant = 1 }
    END {
      # OpenSSL 1.1.1 and later name the protocol on the New line (a TLS 1.3 handshake often has no session block);
      # 1.0 says TLSv1/SSLv3 there, so its session block says which.
      if (n !~ /^TLSv1([.][0-3])?$/) n = p
      if (cant) print "cant"; else if (ok && n ~ /^TLSv1([.][0-3])?$/) print n
    }' "$P/tls.out"
}

# The TLS check (JSON array on stdout): each TCP port that answers a TLS handshake on this server itself, its
# certificate and the protocol versions it accepts when asked for each. Ports of services that never speak TLS
# straight away (SSH, PPTP, SMTP, DNS, databases) aren't knocked on, so their logs stay quiet.
tls_check() {
  : > "$P/openssl.cnf"
  TLS_OLD="DEFAULT"
  case "$(openssl version 2>/dev/null)" in
    "OpenSSL 1.0"*|"OpenSSL 0"*|LibreSSL*) ;;
    OpenSSL*) TLS_OLD="DEFAULT:@SECLEVEL=0" ;;
  esac
  _help=$(tm 5 openssl s_client -help < /dev/null 2>&1)
  _tls_end=$(($(date +%s) + TLS_SECONDS))
  [ "$_tls_end" -le "$P_END" ] || _tls_end=$P_END
  awk -F "$TAB" -v skipp=" sshd pptpd rpcbind master sendmail exim mysqld mariadbd postgres postmaster named dnsmasq smbd nmbd cupsd systemd-resolve chronyd ntpd " -v skipn=" 21 22 23 25 53 111 139 445 1723 3306 5432 " '
    index(skipp, " " $3 " ") || index(skipn, " " $1 " ") { skip[$1] = 1; next }
    $2 ~ /^fe80:/ { next }
    {
      a = $2
      if (a == "0.0.0.0" || a == "::") c = "127.0.0.1"; else if (a ~ /^::ffff:[0-9.]+$/) c = substr(a, 8); else if (a ~ /:/) c = "[" a "]"; else c = a
      if (!($1 in at) || c == "127.0.0.1") at[$1] = c
    }
    END { for (p in at) if (!(p in skip)) print p "\t" at[p] }' "$P/tcp" 2>/dev/null | sort -n > "$P/tlsports"
  _n=0
  _out=""
  while IFS="$TAB" read -r _port _addr; do
    [ "$_n" -lt "$MAX_TLS" ] && [ "$(date +%s)" -lt "$_tls_end" ] || break
    _first=$(tls_try "$_addr" "$_port")
    case "$_first" in TLSv1*) ;; *) continue ;; esac
    _subj=""
    _iss=""
    _end=""
    if [ -s "$P/cert.pem" ]; then
      tm 5 openssl x509 -noout -subject -issuer -enddate -nameopt RFC2253 -in "$P/cert.pem" < /dev/null > "$P/x509" 2>/dev/null
      _subj=$(sed -n 's/^subject= *//p' "$P/x509" | head -n 1)
      _iss=$(sed -n 's/^issuer= *//p' "$P/x509" | head -n 1)
      _end=$(sed -n 's/^notAfter= *//p' "$P/x509" | head -n 1 | awk "$AWK_LIB"'
        mon($1) && $2 ~ /^[0-9][0-9]?$/ && $3 ~ /^[0-2][0-9]:[0-5][0-9]:[0-6][0-9]$/ && $4 ~ /^[0-9][0-9][0-9][0-9]$/ { print iso(dfc($4 + 0, mon($1), $2 + 0) * 86400 + hms($3)) }')
    fi
    _protos=" $_first "
    _cant=""
    for _v in TLSv1:-tls1 TLSv1.1:-tls1_1 TLSv1.2:-tls1_2 TLSv1.3:-tls1_3; do
      _name=${_v%%:*}
      _flag=${_v#*:}
      case "$_protos" in *" $_name "*) continue ;; esac
      if ! printf '%s\n' "$_help" | grep -Eq "^[[:space:]]*$_flag([[:space:]]|$)"; then _cant="$_cant, $_name"; continue; fi
      [ "$(date +%s)" -lt "$_tls_end" ] || { _cant="$_cant, $_name"; continue; }
      _got=$(tls_try "$_addr" "$_port" "$_flag")
      if [ "$_got" = "$_name" ]; then _protos="$_protos$_name "; elif [ "$_got" = cant ]; then _cant="$_cant, $_name"; fi
    done
    _list=""
    for _name in TLSv1 TLSv1.1 TLSv1.2 TLSv1.3; do
      case "$_protos" in *" $_name "*) _list="$_list${_list:+,}\"$_name\"" ;; esac
    done
    _self=false
    [ -n "$_subj" ] && [ "$_subj" = "$_iss" ] && _self=true
    _err=""
    [ -n "$_cant" ] && _err="not tried (this server's openssl can't, or out of time): ${_cant#, }"
    [ -n "$_subj" ] || _err="no certificate could be read${_err:+; $_err}"
    _out="$_out${_out:+,}{\"port\":$_port,\"subject\":$(json_str "$_subj" 300),\"issuer\":$(json_str "$_iss" 300),\"notAfter\":\"$_end\",\"selfSigned\":$_self,\"protocols\":[$_list],\"error\":$(json_str "$_err" 200)}"
    _n=$((_n + 1))
  done < "$P/tlsports"
  printf '[%s]' "$_out"
}

# Every Java runtime under the system's program folders (never /home or /root), once each: JSON array on stdout.
java_check() {
  {
    for _d in "$ROOTFS/usr/lib/jvm:5" "$ROOTFS/usr/java:5" "$ROOTFS/opt:7" "$ROOTFS/usr/local:6"; do
      [ -d "${_d%:*}" ] || continue
      tm 30 find "${_d%:*}" -xdev -maxdepth "${_d##*:}" -type f -name java -path '*/bin/java' 2>/dev/null
    done
    # The java on PATH (often /usr/bin/java, a link into /usr/lib/jvm); not in the script's own tests.
    [ -z "$ROOTFS" ] && command -v java 2>/dev/null
  } | while IFS= read -r _j; do
    readlink -f "$_j" 2>/dev/null || printf '%s\n' "$_j"
  done | awk '!seen[$0]++' > "$P/javas"
  # The test root as its real path too (paths found are real paths).
  _rr=$ROOTFS
  [ -n "$ROOTFS" ] && _rr=$(cd "$ROOTFS" 2>/dev/null && pwd -P)
  _out=""
  _n=0
  while IFS= read -r _j; do
    [ "$_n" -lt "$MAX_JAVA" ] && [ "$(date +%s)" -lt "$P_END" ] || break
    _rel=${_j#"$_rr"}
    _rel=${_rel#"$ROOTFS"}
    case "$_rel" in /home/*|/root/*) continue ;; */bin/java) ;; *) continue ;; esac
    _root=${_j%/bin/java}
    # A JDK 8's own jre/bin/java is the same runtime as its bin/java.
    case "$_root" in */jre) grep -qxF "${_root%/jre}/bin/java" "$P/javas" && continue ;; esac
    _info=$(java_info "$_root" "$_j")
    _owner=$(pkg_of "$_j")
    _out="$_out${_out:+,}{\"version\":$(json_str "${_info%%"$TAB"*}" 80),\"vendor\":$(json_str "${_info#*"$TAB"}" 60),\"root\":$(json_str "${_rel%/bin/java}" 300),\"owner\":$(json_str "$_owner" 200)}"
    _n=$((_n + 1))
  done < "$P/javas"
  printf '[%s]' "$_out"
}

# The hygiene facts (the inside of the JSON object on stdout).
hygiene_check() {
  _h=""
  # H01: the newest file matching BACKUP_GLOB (its time only, never its name).
  _bg=$(setting BACKUP_GLOB)
  if [ -n "$_bg" ]; then
    # shellcheck disable=SC2086
    _new=$(ls -dt -- $_bg 2>/dev/null | head -n 5000 | while IFS= read -r _f; do
      if [ -f "$_f" ]; then mtime "$_f"; break; fi
    done)
    _at=""
    [ -n "$_new" ] && _at=$(awk -v t="$_new" "$AWK_LIB"'BEGIN { print iso(t) }')
    _h="$_h,\"backup\":{\"lastAt\":\"$_at\",\"source\":\"BACKUP_GLOB\"}"
  fi
  # H03: what the SSH service actually uses.
  _ssh=null
  if have sshd && tm 10 sshd -T < /dev/null > "$P/sshd" 2>/dev/null; then
    _ssh=$(awk '$1 == "permitrootlogin" && r == "" { r = $2 } $1 == "passwordauthentication" && p == "" { p = $2 }
      END {
        if (r == "without-password") r = "prohibit-password"
        if (r ~ /^(yes|no|prohibit-password|forced-commands-only)$/ && (p == "yes" || p == "no")) printf "{\"permitRootLogin\":\"%s\",\"passwordAuthentication\":%s}", r, (p == "yes" ? "true" : "false")
        else print "null"
      }' "$P/sshd")
  fi
  _h="$_h,\"ssh\":$_ssh"
  # H04: account names, only when Users And Access is on (they're staff account names too).
  if access_on; then
    _u0=null
    _wh=null
    if [ -r "$ETC/passwd" ]; then
      _ign=$(setting ACCESS_IGNORE_USERS | tr -cs 'A-Za-z0-9_.@+$-' ' ')
      _grp=/dev/null
      [ -r "$ETC/group" ] && _grp="$ETC/group"
      awk -F: -v max="$MAX_ACCOUNTS" -v ign=" $_ign " -v hg="$_grp" "$AWK_LIB"'
        function add(n) { if (n != "" && safe(n, 64) && !index(ign, " " n " ") && !(n in got) && nw < max) { got[n] = 1; w = w (nw++ ? "," : "") "\"" n "\"" } }
        phase == 1 { if ($3 ~ /^[0-9]+$/) { if ($3 + 0 == 0 && $1 != "root" && safe($1, 64) && !($1 in z) && nz < max) { z[$1] = 1; u = u (nz++ ? "," : "") "\"" $1 "\"" } pg[++np] = $1; gid[$1] = $4 } next }
        phase == 2 { if ($1 == "wheel" || $1 == "sudo" || $1 == "admin") { m = split($4, ms, ","); for (k = 1; k <= m; k++) add(ms[k]); g[$3] = 1 } next }
        END {
          for (k = 1; k <= np; k++) if (gid[pg[k]] in g) add(pg[k])
          print "[" u "]"
          print (hg == "/dev/null") ? "null" : "[" w "]"
        }' phase=1 "$ETC/passwd" phase=2 "$_grp" > "$P/acc" 2>/dev/null
      _u0=$(sed -n 1p "$P/acc")
      _wh=$(sed -n 2p "$P/acc")
      [ -n "$_u0" ] || _u0=null
      [ -n "$_wh" ] || _wh=null
    fi
    _h="$_h,\"uid0\":$_u0,\"wheel\":$_wh"
  fi
  # H12: fail2ban's service (absent when there's no such unit).
  _f2b=null
  if have systemctl; then
    case "$(tm 5 systemctl show -p LoadState fail2ban.service < /dev/null 2>/dev/null)" in
      LoadState=not-found) _f2b='"absent"' ;;
      LoadState=?*)
        if [ "$(tm 5 systemctl is-active fail2ban.service < /dev/null 2>/dev/null)" = active ]; then _f2b='"active"'; else _f2b='"inactive"'; fi ;;
    esac
  fi
  _h="$_h,\"fail2ban\":$_f2b"
  # H13: chrony's own view, else systemd's (synchronised, and its offset where it says).
  _time=null
  if have chronyc && tm 5 chronyc tracking < /dev/null > "$P/chrony" 2>/dev/null; then
    _time=$(awk '
      /^Leap status/ { s = $0; sub(/^[^:]*:[ \t]*/, "", s); y = (s == "Normal") ? "true" : "false" }
      /^System time/ { s = $0; sub(/^[^:]*:[ \t]*/, "", s); split(s, w, " "); if (w[1] ~ /^[0-9]+([.][0-9]+)?$/ && w[2] == "seconds") o = sprintf("%.6f", (w[3] == "slow" ? -1 : 1) * w[1]) }
      END { if (y != "" && o != "") printf "{\"synced\":%s,\"offsetSeconds\":%s}", y, o; else print "null" }' "$P/chrony")
  elif have timedatectl; then
    _sync=$(tm 5 timedatectl show -p NTPSynchronized --value < /dev/null 2>/dev/null)
    [ -n "$_sync" ] || _sync=$(tm 5 timedatectl status < /dev/null 2>/dev/null | sed -n -e 's/^ *NTP synchronized: *//p' -e 's/^ *System clock synchronized: *//p' | head -n 1)
    _off=$(tm 5 timedatectl timesync-status < /dev/null 2>/dev/null | awk '$1 == "Offset:" { v = $2; m = 1; if (v ~ /us$/) m = 0.000001; else if (v ~ /ms$/) m = 0.001; else if (v ~ /min$/) m = 60; sub(/[a-z]+$/, "", v); sub(/^[+]/, "", v); if (v ~ /^-?[0-9]+([.][0-9]+)?$/) printf "%.6f", v * m }')
    case "$_sync" in
      yes) [ -n "$_off" ] && _time="{\"synced\":true,\"offsetSeconds\":$_off}" ;;
      no) _time="{\"synced\":false,\"offsetSeconds\":${_off:-0}}" ;;
    esac
  fi
  _h="$_h,\"time\":$_time"
  # H15: free space on the server's own disks (devices under /dev; no tmpfs, overlay, squashfs or network shares).
  tm 10 df -P -l < /dev/null > "$P/df" 2>/dev/null
  [ "$(wc -l < "$P/df" | tr -d ' ')" -gt 1 ] || tm 10 df -P < /dev/null > "$P/df" 2>/dev/null
  _disks=$(tr -d '\000-\010\013-\037\177' < "$P/df" | awk -v max="$MAX_DISKS" "$AWK_JSON"'
    NR == 1 || $1 !~ /^\/dev\// || $1 ~ /^\/dev\/loop/ || NF < 6 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[0-9]+$/ { next }
    {
      m = $6; for (i = 7; i <= NF; i++) m = m " " $i
      if ((m in seen) || n >= max) next
      seen[m] = 1; t = $3 + $4
      o = o sprintf("%s{\"mount\":%s,\"freePct\":%.1f,\"sizeGb\":%.1f}", (n++ ? "," : ""), js(m, 200), (t > 0 ? $4 * 100 / t : 0), $2 / 1048576)
    }
    END { if (NR > 1) print "[" o "]"; else print "null" }')
  _h="$_h,\"disks\":${_disks:-null}"
  printf '%s' "${_h#,}"
}

# The posture report (JSON) on stdout. Run in a subshell: its settings (UTC, C locale) stay in it.
posture_report() {
  TZ=UTC
  LC_ALL=C
  export TZ LC_ALL
  set +f
  P_START=$(date +%s)
  P_END=$((P_START + POSTURE_SECONDS))
  P_UID=$(id -u 2>/dev/null)
  P="$TMP/posture"
  rm -rf "$P"
  mkdir -p "$P" || return 1
  left() { [ "$(date +%s)" -lt "$P_END" ]; }

  OSR_ID=""
  OSR_VER=""
  OSR_PLAT=""
  if [ -r "$ETC/os-release" ]; then
    OSR_ID=$(sed -n 's/^ID=//p' "$ETC/os-release" | head -n 1 | tr -d '"'"'")
    OSR_VER=$(sed -n 's/^VERSION_ID=//p' "$ETC/os-release" | head -n 1 | tr -d '"'"'")
    OSR_PLAT=$(sed -n 's/^PLATFORM_ID=//p' "$ETC/os-release" | head -n 1 | tr -d '"'"'")
  fi
  KREL=$(uname -r 2>/dev/null)

  # Every installed package, with when it was installed (rpm), else from dpkg (no install times).
  PKG=""
  : > "$P/rows"
  if have rpm && tm 60 rpm -qa --qf '%{NAME}\t%{EPOCH}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\t%{INSTALLTIME}\n' < /dev/null 2>/dev/null |
    tr -d '\000-\010\013-\037\177' | sort -t "$TAB" -k1,1 -k3,3 > "$P/rows" && [ -s "$P/rows" ]; then
    PKG=rpm
  elif have dpkg-query && tm 60 dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\t${Status}\n' < /dev/null 2>/dev/null |
    tr -d '\000-\010\013-\037\177' | awk -F "$TAB" '$4 ~ / installed$/ { print $1 "\t\t" $2 "\t\t" $3 "\t0" }' | sort -t "$TAB" -k1,1 > "$P/rows" && [ -s "$P/rows" ]; then
    PKG=dpkg
  fi
  if [ -n "$PKG" ]; then
    { printf '{"manager":"%s","list":[' "$PKG"; awk -F "$TAB" -v max="$MAX_PACKAGES" "$AWK_JSON$AWK_PKGS" "$P/rows"; printf ']}'; } > "$P/packages"
  else
    printf 'null' > "$P/packages"
  fi

  # Installed kernels, oldest first; the newest installed one, and when anything was last installed.
  : > "$P/kernels"
  LASTP=""
  if [ "$PKG" = rpm ]; then
    awk -F "$TAB" '($1 == "kernel" || $1 == "kernel-core") && $3 != "" { print (($6 ~ /^[0-9]+$/) ? $6 : 0) "\t" $3 "-" $4 "." $5 }' "$P/rows" |
      sort -t "$TAB" -k1,1n -k2,2 | awk -F "$TAB" '!seen[$2]++ { print $2 }' | tail -n "$MAX_KERNELS" > "$P/kernels"
    LASTP=$(awk -F "$TAB" "$AWK_LIB"'$6 ~ /^[0-9]+$/ && $6 + 0 > t { t = $6 + 0 } END { if (t >= 946684800) print iso(t) }' "$P/rows")
  elif [ "$PKG" = dpkg ]; then
    awk -F "$TAB" '$1 ~ /^linux-image-/ { k = $1; sub(/^linux-image-(unsigned-)?/, "", k); if (k ~ /^[0-9]/) print k }' "$P/rows" > "$P/k0"
    sort -V "$P/k0" > "$P/k1" 2>/dev/null || sort "$P/k0" > "$P/k1"
    awk '!seen[$0]++' "$P/k1" | tail -n "$MAX_KERNELS" > "$P/kernels"
  fi
  NEWEST=$(tail -n 1 "$P/kernels")

  # A reboot needed: dnf's needs-restarting (cache only), yum-utils' on older servers, else the running kernel against
  # the newest installed one (only when the running one is among them).
  REBOOT=null
  RSRC=""
  if left; then
    _nr=""
    if have dnf; then
      tm 60 dnf -C --disableplugin=subscription-manager,product-id,amazon-id,rhnplugin,spacewalk needs-restarting -r < /dev/null > "$P/nr" 2>&1
      _nr=$?
    elif have yum && have needs-restarting; then
      tm 60 needs-restarting -r < /dev/null > "$P/nr" 2>&1
      _nr=$?
    fi
    if [ "$_nr" = 1 ] && grep -q "Reboot is required" "$P/nr"; then REBOOT=true; RSRC=needs-restarting
    elif [ "$_nr" = 0 ] && grep -Eq "not (be )?necessary" "$P/nr"; then REBOOT=false; RSRC=needs-restarting
    fi
  fi
  if [ "$REBOOT" = null ] && [ -n "$NEWEST" ] && [ -n "$KREL" ] && grep -qxF "$KREL" "$P/kernels"; then
    RSRC=kernel
    if [ "$KREL" = "$NEWEST" ]; then REBOOT=false; else REBOOT=true; fi
  fi

  # Updates the package manager's own cache already lists (-C: no repository is contacted), and how old that cache is.
  printf 'null' > "$P/available"
  if left && [ "$PKG" = rpm ]; then
    _pm=""
    if have dnf; then _pm=dnf; elif have yum; then _pm=yum; fi
    if [ -n "$_pm" ]; then
      tm 60 "$_pm" -C -q --disableplugin='*' check-update < /dev/null > "$P/cu" 2>/dev/null
      _rc=$?
      _new=""
      for _r in $(find "$ROOTFS/var/cache/dnf" "$ROOTFS/var/cache/yum" -maxdepth 6 -type f -name repomd.xml 2>/dev/null | head -n 200); do
        _m=$(mtime "$_r")
        if [ -n "$_m" ] && { [ -z "$_new" ] || [ "$_m" -gt "$_new" ]; }; then _new=$_m; fi
      done
      if [ -n "$_new" ] && { [ "$_rc" = 0 ] || [ "$_rc" = 100 ]; }; then
        _age=$(( ($(date +%s) - _new) / 86400 ))
        [ "$_age" -ge 0 ] || _age=0
        { printf '{"list":['; tr -d '\000-\010\013-\037\177' < "$P/cu" | awk -v max="$MAX_AVAILABLE" "$AWK_JSON$AWK_UPDATES"; printf '],"cacheAgeDays":%s}' "$_age"; } > "$P/available"
      fi
    fi
  fi

  # Enabled repository IDs (names only), from the folders yum.conf / dnf.conf name, else /etc/yum.repos.d.
  set --
  for _f in "$ETC/yum.conf" "$ETC/dnf/dnf.conf"; do [ -r "$_f" ] && set -- "$@" "$_f"; done
  _dirs=""
  [ $# -gt 0 ] && _dirs=$(awk -F= '{ k = $1; gsub(/[ \t]/, "", k) } k == "reposdir" { v = $2 } END { print v }' "$@" 2>/dev/null | tr ',' ' ')
  [ -n "$_dirs" ] || _dirs=/etc/yum.repos.d
  for _d in $_dirs; do
    case "$_d" in /etc/*) _d="$ETC/${_d#/etc/}" ;; esac
    for _f in "$_d"/*.repo; do [ -r "$_f" ] && set -- "$@" "$_f"; done
  done
  REPOS="[]"
  [ $# -gt 0 ] && REPOS=$(awk "$AWK_REPOS" "$@" 2>/dev/null)
  [ -n "$REPOS" ] || REPOS="[]"

  # What listens (ss), and the TCP ones for the TLS check.
  LISTEN=null
  : > "$P/tcp"
  if have ss; then
    tm 10 ss -tulpnH < /dev/null > "$P/ss" 2>/dev/null || tm 10 ss -tulpn < /dev/null > "$P/ss" 2>/dev/null || : > "$P/ss"
    if [ -s "$P/ss" ]; then
      LISTEN="[$(tr -d '\000-\010\013-\037\177' < "$P/ss" | awk -v max="$MAX_LISTENERS" -v tcpfile="$P/tcp" "$AWK_JSON$AWK_SS")]"
    fi
  fi

  HYGIENE=$(hygiene_check)

  JAVA=null
  if left; then JAVA=$(java_check); fi
  TLS=null
  if [ "$LISTEN" != null ] && have openssl && left; then TLS=$(tls_check); fi

  printf '{"scriptVersion":"%s","platform":"linux","collectedAt":"%s"' "$SCRIPT_VERSION" "$(awk -v t="$P_START" "$AWK_LIB"'BEGIN { print iso(t) }')"
  printf ',"linux":{"osRelease":{"id":%s,"versionId":%s,"platformId":%s}' "$(json_str "$OSR_ID" 40)" "$(json_str "$OSR_VER" 40)" "$(json_str "$OSR_PLAT" 60)"
  printf ',"packages":'
  cat "$P/packages"
  printf ',"kernel":{"running":%s,"installed":%s}' "$(json_str "$KREL" 120)" "$(json_lines "$MAX_KERNELS" 120 < "$P/kernels")"
  printf ',"rebootRequired":%s,"rebootSource":"%s","lastPatchedAt":"%s"' "$REBOOT" "$RSRC" "$LASTP"
  printf ',"available":'
  cat "$P/available"
  printf ',"repos":%s}' "$REPOS"
  printf ',"java":%s,"listeners":%s,"tls":%s,"hygiene":{%s}}\n' "$JAVA" "$LISTEN" "$TLS" "$HYGIENE"
}

if [ "$PRINT_POSTURE" = 1 ]; then
  ( posture_report )
  exit $?
fi

# ------------------------------------------------------------------ what the server is

HOST=$(hostname 2>/dev/null || uname -n)
HOST=$(printf '%s' "$HOST" | tr -cd 'A-Za-z0-9._-' | cut -c 1-253)
[ -n "$HOST" ] || HOST="unknown"
KERNEL=$(uname -r 2>/dev/null)

OS_NAME=""
OS_VERSION=""
OS_NOTE=""
OS_EOL=""
# One os-release value, unquoted.
osr() { sed -n "s/^$1=//p" "$ETC/os-release" | head -n 1 | tr -d '"'"'"; }
if [ -r "$ETC/os-release" ]; then
  OS_NAME=$(osr NAME)
  OS_VERSION=$(osr VERSION_ID)
  OS_NOTE="os-release says $(osr PRETTY_NAME)"
  # The distribution's own end of support for this release, when it says (systemd's SUPPORT_END).
  OS_EOL=$(osr SUPPORT_END | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')
elif [ -r "$ETC/redhat-release" ]; then
  OS_NAME=$(sed -n 's/ release.*//p' "$ETC/redhat-release" | head -n 1)
  OS_VERSION=$(sed -n 's/.* release \([0-9][0-9.]*\).*/\1/p' "$ETC/redhat-release" | head -n 1)
  OS_NOTE="redhat-release says $(head -n 1 "$ETC/redhat-release")"
elif have sw_vers; then
  OS_NAME=$(sw_vers -productName 2>/dev/null)
  OS_VERSION=$(sw_vers -productVersion 2>/dev/null)
  OS_NOTE="sw_vers reports $OS_NAME $OS_VERSION"
fi
[ -n "$OS_NAME" ] || OS_NAME=$(uname -s 2>/dev/null)

# When it last started, in UTC (never the server's local time).
NOW=$(date +%s)
BOOT=""
if [ -r /proc/uptime ]; then
  UP=$(awk '{ print int($1) }' /proc/uptime)
  [ -n "$UP" ] && BOOT=$((NOW - UP))
elif have sysctl; then
  BOOT=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/^[{] *sec = \([0-9][0-9]*\).*/\1/p')
fi
RESTARTED=""
if [ -n "$BOOT" ]; then
  RESTARTED=$(date -u -d "@$BOOT" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$BOOT" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
fi

# IPv4 addresses (not loopback), at most 32.
{
  if have ip; then
    ip -4 -o addr show 2>/dev/null | awk '{ print $4 }' | cut -d/ -f1
  elif have hostname && hostname -I >/dev/null 2>&1; then
    hostname -I | tr ' ' '\n'
  elif have ifconfig; then
    ifconfig 2>/dev/null | awk '$1 == "inet" { sub("addr:", "", $2); print $2 }'
  fi
} | grep -E '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' | grep -v '^127\.' | awk '!seen[$0]++' | head -n 32 > "$TMP/ips"
IPS=""
while IFS= read -r ip; do
  if [ -n "$IPS" ]; then IPS="$IPS,\"$ip\""; else IPS="\"$ip\""; fi
done < "$TMP/ips"

# ------------------------------------------------------------------ components

[ -n "$OS_NAME" ] && add_component "$OS_NAME" "$OS_VERSION" "$OS_NOTE" "$OS_EOL"
# "Linux kernel" on a server; named for what it is elsewhere (a --print test run on a Mac).
[ -n "$KERNEL" ] && add_component "$(uname -s 2>/dev/null || echo Linux) kernel" "$KERNEL" "uname -r reports $KERNEL"

if [ -r "$ETC/e-smith-release" ]; then
  MSL=$(head -n 1 "$ETC/e-smith-release" | tr -d '\r')
  # "Mitel Networks server 12.2.5.0" or "Mitel Standard Linux release 11.0.92.0": the first dotted number.
  MSL_VERSION=$(printf '%s' "$MSL" | sed -n 's/^[^0-9]*\([0-9][0-9]*\(\.[0-9][0-9]*\)\{1,\}\).*/\1/p')
  add_component "Mitel Standard Linux" "${MSL_VERSION:-$MSL}" "e-smith-release says $MSL"
fi

if have ssh; then
  V=$(ssh -V 2>&1 | head -n 1)
  SSH_VERSION=$(printf '%s' "$V" | sed -n 's/^OpenSSH_\([^ ,]*\).*/\1/p')
  [ -n "$SSH_VERSION" ] && add_component "OpenSSH" "$SSH_VERSION" "$(with_pkg "ssh -V reports $V" "$(command -v ssh)")"
fi

if have openssl; then
  V=$(openssl version 2>/dev/null | head -n 1)
  SSL_NAME=$(printf '%s' "$V" | awk '{ print $1 }')
  SSL_VERSION=$(printf '%s' "$V" | awk '{ print $2 }')
  [ -n "$SSL_NAME" ] && add_component "$SSL_NAME" "$SSL_VERSION" "$(with_pkg "openssl version reports $V" "$(command -v openssl)")"
fi

# Java: "OpenJDK" when java -version says so (its end of life can then be looked up), else "Java".
if have java; then
  V=$(java -version 2>&1 | head -n 1)
  JAVA_VERSION=$(printf '%s' "$V" | sed -n 's/^[^"]*"\([^"]*\)".*/\1/p')
  case "$(printf '%s' "$V" | awk '{ print $1 }')" in
    openjdk) JAVA_NAME="OpenJDK" ;;
    *) JAVA_NAME="Java" ;;
  esac
  [ -n "$JAVA_VERSION" ] && add_component "$JAVA_NAME" "$JAVA_VERSION" "$(with_pkg "java -version reports $V" "$(command -v java)")"
fi

# Tomcat: from an install's RELEASE-NOTES (the note names the package that installed it, never the folder), else the
# tomcat package.
for d in "${CATALINA_HOME:-}" /usr/share/tomcat* /opt/tomcat* /opt/apache-tomcat* /usr/local/tomcat* /var/lib/tomcat*; do
  [ -n "$d" ] && [ -r "$d/RELEASE-NOTES" ] || continue
  V=$(sed -n 's/.*Apache Tomcat Version \([0-9][0-9.]*\).*/\1/p' "$d/RELEASE-NOTES" | head -n 1)
  [ -n "$V" ] && add_component "Apache Tomcat" "$V" "$(with_pkg "RELEASE-NOTES says Apache Tomcat Version $V" "$d/RELEASE-NOTES")"
done
if have rpm; then
  V=$(rpm -q --qf '%{VERSION}-%{RELEASE}' tomcat 2>/dev/null) && add_component "Apache Tomcat" "$V" "rpm tomcat-$V"
elif have dpkg-query; then
  for p in tomcat10 tomcat9 tomcat8; do
    V=$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null) && [ -n "$V" ] && add_component "Apache Tomcat" "$V" "deb $p $V"
  done
fi

# Apache httpd (Mitel Standard Linux's web server, among others).
for b in httpd apache2; do
  have "$b" || continue
  V=$("$b" -v 2>/dev/null | head -n 1 | sed 's/^Server version: *//')
  HTTPD_VERSION=$(printf '%s' "$V" | sed -n 's/.*Apache\/\([0-9][0-9.]*\).*/\1/p')
  [ -n "$HTTPD_VERSION" ] && add_component "Apache HTTP Server" "$HTTPD_VERSION" "$(with_pkg "$b -v reports $V" "$(command -v "$b")")"
  break
done

EXTRA=$(setting EXTRA_RPM_PATTERNS)
if [ -n "$EXTRA" ]; then
  # Extra packages by name pattern (e.g. "mitel-*"), one row each.
  set -f
  if have rpm; then
    # shellcheck disable=SC2086
    rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\n' $EXTRA 2>/dev/null | sort > "$TMP/pkgs"
  elif have dpkg-query; then
    # shellcheck disable=SC2086
    dpkg-query -W -f='${Package}\t${Version}\n' $EXTRA 2>/dev/null | sort > "$TMP/pkgs"
  fi
  set +f
  if [ -r "$TMP/pkgs" ]; then
    KIND="rpm"
    have rpm || KIND="deb"
    while IFS="$TAB" read -r name version; do
      # dpkg also lists packages it knows of but has removed (no version): skip them.
      [ -n "$version" ] && add_component "$name" "$version" "$KIND package"
    done < "$TMP/pkgs"
  fi
elif have rpm; then
  # No EXTRA_RPM_PATTERNS: on a Mitel server, one row per Mitel product. A product's packages share its version, so it's
  # reported once with the packages named in the note (one row per version if they ever differ).
  rpm -qa --qf '%{NAME}\t%{VERSION}\n' 'mitel-*' 2>/dev/null | sort -u > "$TMP/mitel"
  if [ -s "$TMP/mitel" ]; then
    # package-name prefix | product name
    while IFS='|' read -r prefix product; do
      [ -n "$prefix" ] || continue
      awk -F "$TAB" -v p="$prefix" '$1 == p || index($1, p "-") == 1 { print $2 "\t" $1 }' "$TMP/mitel" |
        awk -F "$TAB" '{ n[$1]++; if (n[$1] <= 4) l[$1] = (l[$1] == "" ? "" : l[$1] ", ") $2 }
          END { for (v in n) print v "\t" l[v] (n[v] > 4 ? " (+" (n[v] - 4) " more)" : "") }' | sort > "$TMP/mitel-one"
      while IFS="$TAB" read -r version pkgs; do
        [ -n "$version" ] && add_component "$product" "$version" "rpm $pkgs"
      done < "$TMP/mitel-one"
    done <<'PRODUCTS'
mitel-masmgt|MiCollab (MAS)
mitel-micollab-webclient|MiCollab Web Client
PRODUCTS
  fi
fi

SSH_HOST=$(setting PRISM_INFRA_SSH_HOST | tr -cd 'A-Za-z0-9._:-' | cut -c 1-253)

# ------------------------------------------------------------------ the report

{
  printf '{"scriptVersion":"%s"' "$SCRIPT_VERSION"
  printf ',"hostname":%s' "$(json_str "$HOST" 253)"
  printf ',"ips":[%s]' "$IPS"
  [ -n "$SSH_HOST" ] && printf ',"sshHost":%s' "$(json_str "$SSH_HOST" 253)"
  printf ',"osName":%s' "$(json_str "$OS_NAME" 80)"
  printf ',"osVersion":%s' "$(json_str "$OS_VERSION" 40)"
  printf ',"kernel":%s' "$(json_str "$KERNEL" 120)"
  [ -n "$RESTARTED" ] && printf ',"restarted":"%s"' "$RESTARTED"
  printf ',"components":[%s]}\n' "$COMPONENTS"
} > "$TMP/report.json"

if [ "$PRINT" = 1 ]; then
  cat "$TMP/report.json"
  # Users And Access on a second line, only when it's on.
  if access_on; then ( access_report ); fi
  exit 0
fi

# ------------------------------------------------------------------ Update Script (2.1.0)

# 0 when dotted version $1 is newer than $2 (numbers compared part by part; 2.10.0 is newer than 2.9.0).
version_newer() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    n = split(a, x, "."); m = split(b, y, "."); k = (n > m) ? n : m
    for (i = 1; i <= k; i++) { p = x[i] + 0; q = y[i] + 0; if (p > q) exit 0; if (p < q) exit 1 }
    exit 1 }'
}

# The sha256 of a file, in lower case, or nothing.
sha256_of() {
  if have sha256sum; then sha256sum "$1" | cut -d' ' -f1
  elif have openssl; then openssl dgst -sha256 -r "$1" | cut -d' ' -f1
  fi
}

# self_update ANSWER_FILE: prints why when it doesn't update (stdout, one line); prints nothing when it did, or when the
# offer isn't for a newer version.
self_update() {
  _ans=$(tr -d '\n\r' < "$1")
  _obj=$(printf '%s' "$_ans" | sed -n 's/.*"update"[[:space:]]*:[[:space:]]*{\([^{}]*\)}.*/\1/p')
  _ver=$(printf '%s' "$_obj" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  _want=$(printf '%s' "$_obj" | sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  printf '%s' "$_ver" | grep -Eq '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$' || { echo "Update Script: Prism's offer has no version this script can read; not updated"; return 1; }
  printf '%s' "$_want" | grep -Eq '^[0-9a-f]{64}$' || { echo "Update Script: Prism's offer has no checksum; not updated"; return 1; }
  version_newer "$_ver" "$SCRIPT_VERSION" || return 0
  _repo=$(setting PRISM_INFRA_UPDATE_REPO)
  if [ -z "$_repo" ]; then
    echo "Update Script: Prism offers $_ver, but PRISM_INFRA_UPDATE_REPO isn't set in $CONF, so this server only updates by hand"
    return 1
  fi
  printf '%s' "$_repo" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' || { echo "Update Script: PRISM_INFRA_UPDATE_REPO must look like owner/repo; not updated"; return 1; }
  # Where it comes from: GitHub's raw files over HTTPS. The script's own tests may point it at this computer only.
  _base="https://raw.githubusercontent.com"
  _proto="=https"
  _test_base=$(setting PRISM_INFRA_UPDATE_BASE)
  case "$_test_base" in
    "") ;;
    http://127.0.0.1:*)
      printf '%s' "$_test_base" | grep -Eq '^http://127\.0\.0\.1:[0-9]{1,5}$' || { echo "Update Script: PRISM_INFRA_UPDATE_BASE isn't this computer; not updated"; return 1; }
      _base=$_test_base
      _proto="=http" ;;
    *) echo "Update Script: PRISM_INFRA_UPDATE_BASE is only for the script's own tests; not updated"; return 1 ;;
  esac
  # Itself: run by its full path, a plain file (not a link) owned by whoever runs it, in a folder nobody else can change.
  _self=$0
  case "$_self" in /*) ;; *) echo "Update Script: run by a relative path ($_self), so it can't find itself; not updated"; return 1 ;; esac
  if [ ! -f "$_self" ] || [ -L "$_self" ]; then echo "Update Script: $_self isn't a plain file; not updated"; return 1; fi
  _dir=$(dirname "$_self")
  _me=$(id -u)
  _dir_owner=$(stat -c %u "$_dir" 2>/dev/null)
  if [ "$(stat -c %u "$_self" 2>/dev/null)" != "$_me" ] || { [ "$_dir_owner" != "$_me" ] && [ "$_dir_owner" != 0 ]; }; then
    echo "Update Script: $_self or its folder isn't owned by the account running it; not updated"
    return 1
  fi
  if [ -n "$(find "$_self" "$_dir" -maxdepth 0 -perm -002 2>/dev/null)" ]; then echo "Update Script: $_self or its folder can be changed by anyone; not updated"; return 1; fi
  if [ -n "$(find "$_self" -maxdepth 0 -perm -020 2>/dev/null)" ]; then echo "Update Script: $_self can be changed by its group; not updated"; return 1; fi
  _mode=$(stat -c %a "$_self" 2>/dev/null) || _mode=755
  _new=$(mktemp "$_dir/.prism-infra-report.XXXXXX") || { echo "Update Script: couldn't make a file beside $_self; not updated"; return 1; }
  # No redirects (no -L), HTTPS only (plain HTTP only to this computer, for the tests), at most 2 MB, within 60 seconds.
  _code=$(curl -s --proto "$_proto" --max-filesize 2097152 --connect-timeout 10 --max-time 60 -o "$_new" -w '%{http_code}' \
    "$_base/$_repo/v$_ver/prism-infra-report.sh") || _code=000
  if [ "$_code" != 200 ]; then rm -f "$_new"; echo "Update Script: couldn't fetch $_ver from $_repo ($_code); trying again next run"; return 1; fi
  _got=$(sha256_of "$_new")
  if [ -z "$_got" ] || [ "$_got" != "$_want" ]; then rm -f "$_new"; echo "Update Script: $_ver from $_repo doesn't match Prism's checksum; not updated"; return 1; fi
  if ! sh -n "$_new" 2>/dev/null || ! grep -qx "SCRIPT_VERSION=\"$_ver\"" "$_new"; then rm -f "$_new"; echo "Update Script: $_ver isn't a whole script for that version; not updated"; return 1; fi
  chmod "$_mode" "$_new" && mv -f "$_new" "$_self" || { rm -f "$_new"; echo "Update Script: couldn't put $_ver in place of $_self; not updated"; return 1; }
  # Quiet when it works: Prism sees the new version on the next run.
  return 0
}

# ------------------------------------------------------------------ send it

have curl || fail "curl isn't installed"
URL=$(setting PRISM_INFRA_URL)
KEY=$(setting PRISM_INFRA_KEY)
[ -n "$URL" ] || fail "PRISM_INFRA_URL isn't set (environment or $CONF)"
[ -n "$KEY" ] || fail "PRISM_INFRA_KEY isn't set (environment or $CONF)"
case "$KEY" in
  ivk_*) ;;
  *) fail "PRISM_INFRA_KEY doesn't look like a Prism server key (ivk_…)" ;;
esac
printf '%s' "$KEY" | grep -Eq '^ivk_[A-Za-z0-9_-]+$' || fail "PRISM_INFRA_KEY has characters a key can't have"
# The key only ever goes over HTTPS (plain http only to this computer, for testing).
case "$URL" in
  https://*) ;;
  http://127.0.0.1:*|http://localhost:*) ;;
  *) fail "PRISM_INFRA_URL must start with https://" ;;
esac
if [ -f "$CONF" ] && [ -n "$(find "$CONF" -perm -004 2>/dev/null)" ]; then
  echo "prism-infra-report: warning: $CONF can be read by anyone; run chmod 600 $CONF" >&2
fi
URL=${URL%/}
URL=${URL%/report}

# The key goes to curl on stdin (-K -), so it never shows in the process list. send FILE PATH [SECONDS]
send() {
  printf 'header = "Authorization: Bearer %s"\n' "$KEY" |
    curl -s -K - -H 'Content-Type: application/json' --data-binary "@$1" \
      --connect-timeout 10 --max-time "${3:-30}" -o "$TMP/response" -w '%{http_code}' "$URL/$2"
}

# post FILE PATH [SECONDS], answer in CODE: up to three tries, 5 seconds apart, only when Prism couldn't be reached or
# answered 5xx (never a refusal).
post() {
  TRY=1
  while :; do
    rm -f "$TMP/response"
    CODE=$(send "$1" "$2" "${3:-30}") || CODE="000"
    case "$CODE" in
      000|5??) if [ "$TRY" -lt 3 ]; then TRY=$((TRY + 1)); sleep 5; continue; fi ;;
    esac
    break
  done
}

post "$TMP/report.json" report
FACTS_CODE=$CODE
FACTS_ERR=""
cp "$TMP/response" "$TMP/facts-response" 2>/dev/null || : > "$TMP/facts-response"
case "$CODE" in
  200) ;;
  # Another report from this server landed less than a minute ago (a restart and the daily run together): nothing to
  # do. Any other 429 (AWS busy) is a failure, so it's never mistaken for a report that was saved.
  429) grep -q "One report a minute" "$TMP/response" 2>/dev/null ||
    FACTS_ERR="Prism is busy (429); the report wasn't saved. It'll be sent again on the next run." ;;
  000) FACTS_ERR="couldn't reach Prism ($URL)" ;;
  401) FACTS_ERR="Prism refused the key (401): it may have been replaced or the server retired. Get a new key from Connect Tel Hub → Infra." ;;
  *) FACTS_ERR="Prism answered $CODE: $(head -c 300 "$TMP/response" 2>/dev/null)" ;;
esac

# The posture report, after the facts and only when Prism's answer says one is due (or --posture): its own address, 1 MB
# limit and minute, so nothing in it can stop the facts, already sent. Not tried when Prism couldn't be reached or refused
# the key. A Prism from before it answers 404: a warning, not a failure.
POSTURE_ERR=""
POSTURE_WARN=""
if [ "$FACTS_CODE" != 000 ] && [ "$FACTS_CODE" != 401 ] &&
  { [ "$POSTURE_NOW" = 1 ] || grep -Eq '"postureDue"[[:space:]]*:[[:space:]]*true' "$TMP/facts-response" 2>/dev/null; }; then
  if ! posture_on; then
    [ "$POSTURE_NOW" = 1 ] && POSTURE_WARN="POSTURE_ENABLED=0 in $CONF, so the posture report wasn't sent"
  else
    ( posture_report ) > "$TMP/posture.json" 2>/dev/null
    SIZE=$(wc -c < "$TMP/posture.json" | tr -d ' ')
    if ! grep -q '^{"scriptVersion"' "$TMP/posture.json"; then
      POSTURE_ERR="the posture report couldn't be collected on this server; run --print-posture to see why"
    elif [ "$SIZE" -gt 1048576 ]; then
      POSTURE_ERR="the posture report is over 1 MB ($SIZE bytes), so it wasn't sent"
    else
      post "$TMP/posture.json" posture 90
      case "$CODE" in
        200) ;;
        429) grep -q "One report a minute" "$TMP/response" 2>/dev/null ||
          POSTURE_ERR="Prism is busy (429); the posture report wasn't saved. It'll be sent when Prism next asks for it." ;;
        404) POSTURE_WARN="warning: this Prism doesn't take the posture report yet (404); update Prism. The facts were sent." ;;
        413) POSTURE_ERR="Prism said the posture report is too large (413); it wasn't saved" ;;
        000) POSTURE_ERR="couldn't reach Prism ($URL) for the posture report" ;;
        401) POSTURE_ERR="Prism refused the key (401) for the posture report" ;;
        *) POSTURE_ERR="Prism answered $CODE to the posture report: $(head -c 300 "$TMP/response" 2>/dev/null)" ;;
      esac
    fi
  fi
fi

# Users And Access, after the facts and only when it's on: its own address, size limit and minute, so nothing in it can
# stop the facts. Not tried when Prism couldn't be reached or refused the key.
ACCESS_ERR=""
if access_on && [ "$FACTS_CODE" != 000 ] && [ "$FACTS_CODE" != 401 ]; then
  ( access_report ) > "$TMP/access.json" 2>/dev/null
  SIZE=$(wc -c < "$TMP/access.json" | tr -d ' ')
  if ! grep -q '^{"scriptVersion"' "$TMP/access.json"; then
    ACCESS_ERR="Users And Access couldn't be collected on this server; run --print-access to see why"
  elif [ "$SIZE" -gt 102400 ]; then
    ACCESS_ERR="Users And Access is over 100 KB ($SIZE bytes), so it wasn't sent; leave accounts out with ACCESS_IGNORE_USERS"
  else
    post "$TMP/access.json" access
    case "$CODE" in
      200) ;;
      429) grep -q "One report a minute" "$TMP/response" 2>/dev/null ||
        ACCESS_ERR="Prism is busy (429); Users And Access wasn't saved. It'll be sent again on the next run." ;;
      404) ACCESS_ERR="this Prism doesn't take Users And Access yet (404): update Prism before turning ACCESS_ENABLED on" ;;
      000) ACCESS_ERR="couldn't reach Prism ($URL) for Users And Access" ;;
      401) ACCESS_ERR="Prism refused the key (401) for Users And Access" ;;
      *) ACCESS_ERR="Prism answered $CODE to Users And Access: $(head -c 300 "$TMP/response" 2>/dev/null)" ;;
    esac
  fi
fi

# Update Script, last of all: only when Prism's answer to the facts offers a newer version and this server's settings name
# the public copy. Any problem is a warning: the reports are already sent, and the next hourly run tries again.
UPDATE_WARN=""
if [ "$FACTS_CODE" = 200 ] && grep -q '"update"' "$TMP/facts-response" 2>/dev/null; then
  UPDATE_WARN=$(self_update "$TMP/facts-response" 2>&1) || :
fi

if [ -n "$UPDATE_WARN" ]; then echo "prism-infra-report: $UPDATE_WARN" >&2; fi
if [ -n "$POSTURE_WARN" ]; then echo "prism-infra-report: $POSTURE_WARN" >&2; fi
if [ -n "$POSTURE_ERR" ]; then echo "prism-infra-report: $POSTURE_ERR" >&2; fi
if [ -n "$ACCESS_ERR" ]; then echo "prism-infra-report: $ACCESS_ERR" >&2; fi
if [ -n "$FACTS_ERR" ]; then fail "$FACTS_ERR"; fi
if [ -n "$POSTURE_ERR" ] || [ -n "$ACCESS_ERR" ]; then exit 1; fi
exit 0
