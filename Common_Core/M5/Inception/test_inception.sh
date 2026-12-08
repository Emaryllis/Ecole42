#!/usr/bin/env bash
#
# Inception tester
#
# Checks a 42 Inception project against the subject and the evaluation sheet:
# repository layout, documentation, git hygiene, the compose file, the
# Dockerfiles and scripts. It then builds and starts the stack with the
# project's own Makefile and tests it from the outside: containers, network,
# ports, volumes, TLS, HTTPS, WordPress, MariaDB, restart after a crash,
# persistence across a full stop, and a second make.
#
# Nothing in here is specific to one project. Services come from the compose
# file the Makefile uses, each service's role (NGINX, WordPress, MariaDB) from
# what its Dockerfile installs, and the login from the *.42.fr domain or
# --login.
#
# Usage: ./test_inception.sh [options] [project_dir]

set -o pipefail

SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")

# ---------------------------------------------------------------- constants

# Defaults of --make-timeout and --wait-timeout, in seconds
MAKE_TIMEOUT_DEFAULT=1800
WAIT_TIMEOUT_DEFAULT=300

# Runtime tests, in seconds
RESTART_WINDOW=15  # no container may restart or stop this long after the stack is up
STOP_GRACE=10      # docker compose stop -t: time PID 1 gets after SIGTERM before SIGKILL
CRASH_STOP_WAIT=20 # time a container's main process gets to stop after kill -TERM 1
HEALTH_POLL=2      # pause between two looks at the containers' state
HTTP_TIMEOUT=20    # curl --max-time for requests to the site
TLS_TIMEOUT=15     # time allowed for one openssl handshake
MAKE_N_TIMEOUT=60  # time allowed for make -n, which reads the Makefile

# The penultimate stable Debian and Alpine are looked up here
RELEASE_TIMEOUT=15
DEBIAN_OLDSTABLE_URL=https://deb.debian.org/debian/dists/oldstable/Release
DEBIAN_STABLE_URL=https://deb.debian.org/debian/dists/stable/Release
ALPINE_RELEASES_URL=https://alpinelinux.org/releases.json
# and assumed to be these when offline
OFFLINE_DEB_CODE=bookworm OFFLINE_DEB_VER=12 OFFLINE_DEB_LATEST=trixie

# The persistence test writes a file .MARKER in the WordPress files and a
# MARKER row in the options table, and removes both afterwards
MARKER=inception_test_marker
# A MariaDB user name that does not exist, to find out if anonymous logins work
NO_SUCH_DB_USER=inception_no_such_user

# Output
DETAIL_LINES=15   # lines shown under a result, and of a container's log
MAKE_LOG_LINES=20 # last lines of make shown when it fails
SPIN_BAR_W=20     # width of the progress bar
SPIN_DELAY=0.3    # before the spinner shows, so the lines before it print first
SPIN_TICK=0.1     # between two spinner frames

# Patterns
# Commands that keep a container alive artificially (forbidden by the subject)
RX_LOOP="(^|[^[:alnum:]_])(while[[:space:]]+(true|:|1|\[+[[:space:]]*1[[:space:]]*\]+)([[:space:];]|$)|until[[:space:]]+false([[:space:];]|$)|for[[:space:]]*\(\([[:space:]]*;[[:space:]]*;[[:space:]]*\)\)|sleep[[:space:]]+infinity|tail[[:space:]]+(-[[:alnum:]]*[fF]|--follow))"
# A single & that sends a command to the background (not &&, 2>&1, &> or |&)
RX_BG='(^|[^&>|<])&([[:space:]]|$)'
# Variable names that hold a secret
RX_SECRET_NAME='(PASS|PWD|SECRET|TOKEN|PRIVATE|CREDENTIAL)'
# Package installs in a RUN line, and the packages that give a service its role
RX_INSTALL='(apk[[:space:]]+add|apt-get[[:space:]]+(-[^[:space:]]+[[:space:]]+)*install|apt[[:space:]]+(-[^[:space:]]+[[:space:]]+)*install|dnf[[:space:]]+install|yum[[:space:]]+install)'
PKG_NGINX='(^|[[:space:]])nginx([[:space:]]|$|=)'
PKG_PHPFPM='php[0-9.]*-fpm|php-fpm'
PKG_DB='mariadb-server|mysql-server|(^|[[:space:]])mariadb([[:space:]]|$|=)'

usage() {
	cat <<EOF
Usage: $(basename "$0") [options] [project_dir]

project_dir defaults to the directory this script is in.

Options:
  -l, --login LOGIN     42 login (default: from the *.42.fr domain in the env
                        file, then the README first line, then \$USER)
  -s, --static          only run the checks that need no containers
      --fresh           empty the data directories under /home/LOGIN/data
                        first, to test a first install (asks to confirm)
  -y, --yes             do not ask for confirmation
      --down            stop the stack at the end (default: leave it running)
      --no-crash        skip the crash and restart test
      --no-persistence  skip the stop and start persistence test
      --make-timeout S  seconds allowed for each make (default $MAKE_TIMEOUT_DEFAULT)
      --wait-timeout S  seconds allowed for the stack to get healthy (default $WAIT_TIMEOUT_DEFAULT)
  -h, --help            show this help

Before building, the project's own containers, images and network are
removed so it starts like an evaluation. Nothing else in Docker is touched,
and the data under /home/LOGIN/data is kept unless --fresh is given.

The report and the full output of every command it runs are saved to
inception-DD-MM-YYYY-HH:MM:SS.log next to this script.

Exit status: 0 when nothing failed, 1 when a check failed, 2 on bad usage.
EOF
}

# ---------------------------------------------------------------- options

PROJECT="" LOGIN="" STATIC=0 FRESH=0 YES=0 DOWN=0 NO_CRASH=0 NO_PERSIST=0
MAKE_TIMEOUT=$MAKE_TIMEOUT_DEFAULT WAIT_TIMEOUT=$WAIT_TIMEOUT_DEFAULT
while [ $# -gt 0 ]; do
	case $1 in
	-l | --login) LOGIN=${2:-}; shift ;;
	-s | --static) STATIC=1 ;;
	--fresh) FRESH=1 ;;
	-y | --yes) YES=1 ;;
	--down) DOWN=1 ;;
	--no-crash) NO_CRASH=1 ;;
	--no-persistence) NO_PERSIST=1 ;;
	--make-timeout) MAKE_TIMEOUT=${2:-}; shift ;;
	--wait-timeout) WAIT_TIMEOUT=${2:-}; shift ;;
	-h | --help) usage; exit 0 ;;
	-*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
	*) PROJECT=$1 ;;
	esac
	shift
done
case $MAKE_TIMEOUT$WAIT_TIMEOUT in *[!0-9]* | "") echo "timeouts must be numbers" >&2; exit 2 ;; esac

ROOT=$(cd "${PROJECT:-$(dirname "$SELF")}" 2>/dev/null && pwd) || { echo "no such directory: $PROJECT" >&2; exit 2; }
# One log file next to this script: the report as printed, then the full
# output of every command it ran. Scratch files go to a temporary directory.
LOG="$(dirname "$SELF")/inception-$(date +%d-%m-%Y-%H:%M:%S).log"
: >"$LOG" 2>/dev/null || { echo "cannot write the log file $LOG" >&2; exit 2; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/inception-test.XXXXXX") || exit 2
SUBLOGS=()
sublog() { # name: sets SUBLOG to the file for that command output, in first-use order
	SUBLOG="$WORK/$1.log"
	[ -e "$SUBLOG" ] || { : >"$SUBLOG"; SUBLOGS+=("$1"); }
}

# ---------------------------------------------------------------- reporting

if [ -t 1 ]; then
	C_R=$'\033[31m' C_G=$'\033[32m' C_Y=$'\033[33m' C_B=$'\033[1m' C_D=$'\033[2m' C_0=$'\033[0m'
else
	C_R="" C_G="" C_Y="" C_B="" C_D="" C_0=""
fi
# A spinner for the slow steps, on a terminal only
SPIN_ON=0 SPIN_PID=""
if [ -t 1 ]; then
	SPIN_ON=1
	case ${LC_ALL:-${LC_CTYPE:-${LANG:-}}} in
	*[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*)
		SPIN_FRAMES=(⣾ ⣽ ⣻ ⢿ ⡿ ⣟ ⣯ ⣷) SPIN_FULL=█ SPIN_EMPTY=░ ;;
	*)
		SPIN_FRAMES=('|' '/' '-' '\') SPIN_FULL='#' SPIN_EMPTY=. ;;
	esac
	printf -v SPIN_BAR_FULL '%*s' "$SPIN_BAR_W" ''
	printf -v SPIN_BAR_EMPTY '%*s' "$SPIN_BAR_W" ''
	SPIN_BAR_FULL=${SPIN_BAR_FULL// /"$SPIN_FULL"} SPIN_BAR_EMPTY=${SPIN_BAR_EMPTY// /"$SPIN_EMPTY"}
fi

# Everything printed from here on also goes to the log, without colours. The
# pipe ignores Ctrl-C so the end of the report still reaches the log.
exec 3>&1 4>&2
exec > >(trap '' INT TERM; tee /dev/fd/3 | sed $'s/\033\\[[0-9;]*m//g' >>"$LOG") 2>&1
TEE_PID=$!

# Set while the persistence test has a marker in the data; removed on exit
MARK="" MARK_FILE=0 MARK_DB=0
finish() {
	local rc=$? n
	trap - EXIT INT TERM
	spin_stop
	[ $MARK_FILE = 1 ] || [ $MARK_DB = 1 ] && remove_markers
	exec 1>&3 2>&4 3>&- 4>&-
	wait "$TEE_PID" 2>/dev/null
	for n in "${SUBLOGS[@]}"; do
		[ -s "$WORK/$n.log" ] || continue
		printf '\n========== output of: %s ==========\n' "$n"
		cat "$WORK/$n.log"
	done >>"$LOG"
	rm -rf "$WORK"
	exit $rc
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
NPASS=0 NFAIL=0 NWARN=0 NSKIP=0 SECTION=""
FAILS=() WARNS=() SKIPS=()

section() { SECTION=$1; printf '\n%s== %s ==%s\n' "$C_B" "$1" "$C_0"; }
pass() { NPASS=$((NPASS + 1)); printf '  %sPASS%s %s\n' "$C_G" "$C_0" "$1"; }
fail() { NFAIL=$((NFAIL + 1)); FAILS+=("[$SECTION] $1"); printf '  %sFAIL%s %s\n' "$C_R" "$C_0" "$1"; }
warn() { NWARN=$((NWARN + 1)); WARNS+=("[$SECTION] $1"); printf '  %sWARN%s %s\n' "$C_Y" "$C_0" "$1"; }
skip() { NSKIP=$((NSKIP + 1)); SKIPS+=("[$SECTION] $1"); printf '  %sSKIP%s %s\n' "$C_D" "$C_0" "$1"; }
info() { printf '  %s....%s %s\n' "$C_D" "$C_0" "$1"; }
# Sets NOW to the time since boot in hundredths of a second. Timers use this,
# not $SECONDS or the date: the wall clock can jump (WSL2 resyncs it with
# Windows by several seconds at a time), the time since boot does not.
now() {
	local up
	if read -r up _ 2>/dev/null </proc/uptime; then NOW=$((10#${up/./})); else NOW=$((SECONDS * 100)); fi
}
# The spinner writes straight to the terminal (fd 3), so it never reaches the log
spin() { # label [seconds]: spinner and time elapsed; with seconds, also a progress bar
	[ $SPIN_ON = 1 ] || return 0
	spin_stop
	(
		trap 'exit 0' TERM
		local label=$1 total=${2:-} i=0 t0 el f cols tail
		now; t0=$NOW
		# The line must fit the terminal: a wrapped line cannot be redrawn with \r
		cols=$(stty size <&3 2>/dev/null | cut -d' ' -f2)
		[ "${cols:-0}" -gt 0 ] 2>/dev/null || cols=${COLUMNS:-80}
		sleep "$SPIN_DELAY"
		while :; do
			now; el=$(((NOW - t0) / 100))
			if [ -n "$total" ]; then
				if [ $el -gt $total ]; then el=$total; fi
				f=$((el * SPIN_BAR_W / total))
				tail=" ${SPIN_BAR_FULL:0:f}${SPIN_BAR_EMPTY:0:SPIN_BAR_W-f} $el/${total}s"
			else
				tail=" ${el}s"
			fi
			# 4 for the indent and the spinner
			if [ $((4 + ${#label} + ${#tail})) -ge "$cols" ]; then
				f=$((cols - 8 - ${#tail})); [ $f -lt 0 ] && f=0
				label="${label:0:f}..."
			fi
			printf '\r  %s %s%s%s%s\033[K' "${SPIN_FRAMES[i++ % ${#SPIN_FRAMES[@]}]}" "$label" "$C_D" "$tail" "$C_0" >&3
			sleep "$SPIN_TICK"
		done
	) &
	SPIN_PID=$!
}
spin_stop() {
	[ -n "$SPIN_PID" ] || return 0
	kill "$SPIN_PID" 2>/dev/null
	wait "$SPIN_PID" 2>/dev/null
	SPIN_PID=""
	printf '\r\033[K' >&3
}
# Indents stdin under the previous result line
detail() { sed -e 's/^/         /' | head -n "${1:-$DETAIL_LINES}"; }

# ---------------------------------------------------------------- helpers

# Flattens the normalized YAML printed by `docker compose config` into
# "path<TAB>value" lines, e.g. "services.nginx.ports[0].published<TAB>443".
flatten_yaml() {
	awk '
	function strip(v) {
		sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
		if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
		return v
	}
	function emit(p, v) { print p "\t" v; last = p }
	BEGIN { KEY = "^(\"[^\"]*\"|\047[^\047]*\047|[^ \"\047][^:]*):( |$)" }
	{
		if ($0 ~ /^[ \t]*$/ || $0 ~ /^[ \t]*#/) next
		match($0, /^ */); ind = RLENGTH; s = substr($0, ind + 1)
		isitem = (s ~ /^- / || s == "-"); iskey = (s ~ KEY)
		if (!isitem && !iskey) { next }
		while (top > 0 && sind[top] >= ind) top--
		parent = (top > 0) ? sname[top] : ""
		if (isitem) {
			n = cnt[parent]++; parent = parent "[" n "]"
			top++; sind[top] = ind; sname[top] = parent
			s = (s == "-") ? "" : substr(s, 3); ind += 2
			if (s !~ KEY) { if (s != "") emit(parent, strip(s)); next }
		}
		k = s; sub(/:( .*|)$/, "", k); k = strip(k)
		v = s; sub(/^("[^"]*"|\047[^\047]*\047|[^:]*):/, "", v); v = strip(v)
		p = (parent == "") ? k : parent "." k
		if (v == "" || v ~ /^[|>][-+]?$/) { top++; sind[top] = ind; sname[top] = p }
		else emit(p, v)
	}'
}

CFG=""
cfg() { printf '%s\n' "$CFG" | awk -F'\t' -v k="$1" '$1 == k { print $2; exit }'; }
cfg_has() { printf '%s\n' "$CFG" | awk -F'\t' -v p="$1" 'index($1, p) == 1 { f = 1; exit } END { exit !f }'; }
# Map keys directly under a path
cfg_keys() {
	printf '%s\n' "$CFG" | awk -F'\t' -v p="$1." 'index($1, p) == 1 {
		r = substr($1, length(p) + 1); sub(/[.[].*/, "", r)
		if (!(r in s)) { s[r]; print r } }'
}
# List indexes under a path
cfg_idx() {
	printf '%s\n' "$CFG" | awk -F'\t' -v p="$1[" 'index($1, p) == 1 {
		r = substr($1, length(p) + 1); sub(/\].*/, "", r)
		if (!(r in s)) { s[r]; print r } }'
}
# Joins a list (or a single string) into one line
cfg_join() {
	local i out="" v
	v=$(cfg "$1")
	if [ -n "$v" ]; then printf '%s' "$v"; return; fi
	for i in $(cfg_idx "$1"); do out="$out $(cfg "$1[$i]")"; done
	printf '%s' "${out# }"
}

# Dockerfile instructions, one per line: continuations joined, comments dropped
df_instructions() {
	awk '
		{ sub(/\r$/, "") }
		/^[[:space:]]*#/ { next }
		{ buf = cont ? buf " " $0 : $0 }
		/\\[[:space:]]*$/ { sub(/\\[[:space:]]*$/, "", buf); cont = 1; next }
		{ cont = 0; if (buf !~ /^[[:space:]]*$/) print buf; buf = "" }
		END { if (cont && buf !~ /^[[:space:]]*$/) print buf }' "$1"
}

# "lineno:text" for every non-comment line of a script
code_lines() { awk '{ sub(/\r$/, "") } /^[[:space:]]*#/ { next } { print FNR ":" $0 }' "$1"; }

# Turns ["a", "b"] into a b
unjson() {
	local s=$1
	case $s in \[*) s=${s#[}; s=${s%]}; s=$(printf '%s' "$s" | sed -E 's/"[[:space:]]*,[[:space:]]*"/ /g; s/^[[:space:]]*"//; s/"[[:space:]]*$//') ;; esac
	printf '%s' "$s"
}

rel() { printf '%s' "${1#"$ROOT"/}"; }
trim() { sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }
# A Markdown file with its inline HTML written as Markdown, so the checks see
# what a reader sees: <hN> starts a "## " heading, <em>/<i> become _, <a href>
# and <img src> become ](target), comments and other known tags go. Only real
# tag names are touched, so a placeholder like <login> stays. A heading whose
# text is on the lines after <hN> is joined back together. Fenced code is
# left as is but indented, so a "# comment" in it is not taken for a heading.
md_text() {
	tr -d '\r' <"$1" | awk '
		/^[[:space:]]*(```|~~~)/ { fence = !fence; print; next }
		fence { print "\001" $0; next }
		{
			out = ""
			while (1) {
				if (incomment) {
					i = index($0, "-->")
					if (!i) { $0 = ""; break }
					$0 = substr($0, i + 3); incomment = 0
				}
				i = index($0, "<!--")
				if (!i) break
				out = out substr($0, 1, i - 1); $0 = substr($0, i + 4); incomment = 1
			}
			print out $0
		}' | sed -E '/^\x01/!{
		s#<h[1-6]([[:space:]][^>]*)?>#\n\#\# #Ig
		s#</?(p|div|li|ul|ol|br|tr|table|pre|blockquote|section|header|footer|article|main|nav|hr|center|details|summary|h[1-6])([[:space:]][^>]*)?/?>#\n#Ig
		s#</?(em|i)([[:space:]][^>]*)?>#_#Ig
		s#<a[[:space:]][^>]*href[[:space:]]*=[[:space:]]*["'"'"']([^"'"'"']*)["'"'"'][^>]*>#[](\1)#Ig
		s#<img[[:space:]][^>]*src[[:space:]]*=[[:space:]]*["'"'"']([^"'"'"']*)["'"'"'][^>]*>#[](\1)#Ig
		s#</?(a|b|strong|u|s|del|ins|mark|span|font|code|kbd|samp|var|sub|sup|small|big|abbr|cite|q|picture|source|img|figure|figcaption|thead|tbody|tfoot|td|th)([[:space:]][^>]*)?/?>##Ig
		s#&nbsp;# #g; s#&lt;#<#g; s#&gt;#>#g; s#&quot;#"#g; s#&\#39;#'"'"'#g; s#&amp;#\&#g
	}' | sed -E 's/^\x01/    /; t; s/^ {1,3}//; s/[[:space:]]+$//' |
		awk '/^##$/ { head = "## "; next }
			NF { print head $0; head = ""; blank = 0; seen = 1; next }
			seen && !blank { print ""; blank = 1 }'
}

# Is the value one of the secret values? Prints where it came from.
secret_hit() {
	local i
	for i in "${!SECRET_VALS[@]}"; do
		if grep -qF -- "${SECRET_VALS[$i]}" <<<"$1"; then printf '%s' "${SECRET_SRC[$i]}"; return 0; fi
	done
	return 1
}

# ---------------------------------------------------------------- base images

DEB_CODE="" DEB_VER="" ALP_VER="" DEB_LATEST="" ALP_LATEST="" REL_NOTE=""
fetch_releases() {
	local rel
	rel=$(curl -fsS --max-time "$RELEASE_TIMEOUT" "$DEBIAN_OLDSTABLE_URL" 2>/dev/null | sed -n '1,30p')
	DEB_CODE=$(sed -n 's/^Codename: //p' <<<"$rel")
	DEB_VER=$(sed -n 's/^Version: \([0-9]*\).*/\1/p' <<<"$rel")
	rel=$(curl -fsS --max-time "$RELEASE_TIMEOUT" "$DEBIAN_STABLE_URL" 2>/dev/null | sed -n '1,30p')
	DEB_LATEST=$(sed -n 's/^Codename: //p' <<<"$rel")
	ALP_LATEST=$(curl -fsS --max-time "$RELEASE_TIMEOUT" "$ALPINE_RELEASES_URL" 2>/dev/null |
		grep -oE '"latest_stable"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+"' | grep -oE '[0-9]+\.[0-9]+$')
	if [ -n "$ALP_LATEST" ] && [ "${ALP_LATEST#*.}" -gt 0 ]; then
		ALP_VER=${ALP_LATEST%%.*}.$((${ALP_LATEST#*.} - 1))
	fi
	if [ -z "$DEB_CODE" ] || [ -z "$DEB_VER" ]; then
		DEB_CODE=$OFFLINE_DEB_CODE DEB_VER=$OFFLINE_DEB_VER DEB_LATEST=$OFFLINE_DEB_LATEST
		REL_NOTE="offline: Debian penultimate assumed to be $DEB_CODE ($DEB_VER); Alpine not verified"
	fi
}

# Checks one FROM image. Sets BASE_WHY; returns 0 ok, 1 wrong, 2 unverifiable.
check_base() {
	local ref=$1 name tag
	ref=${ref#docker.io/}; ref=${ref#library/}; ref=${ref%%@*}
	name=${ref%%:*}; tag=""
	[[ $ref == *:* ]] && tag=${ref#*:}
	BASE_WHY=""
	case $name in
	debian | alpine) ;;
	*) BASE_WHY="$1 is not Alpine or Debian"; return 1 ;;
	esac
	case $tag in
	"") BASE_WHY="$1 has no tag, which means latest"; return 1 ;;
	latest) BASE_WHY="$1 uses the latest tag"; return 1 ;;
	stable | testing | unstable | sid | edge) BASE_WHY="$1 uses a moving tag, not the penultimate stable version"; return 1 ;;
	oldstable | oldstable-slim) BASE_WHY="$1 is the penultimate stable today, but the tag moves with every release"; return 2 ;;
	esac
	if [ "$name" = debian ]; then
		if [[ $tag =~ ^(${DEB_CODE}|${DEB_VER}(\.[0-9]+)*)(-[[:alnum:].-]+)?$ ]]; then return 0; fi
		BASE_WHY="$1 is not the penultimate stable Debian ($DEB_CODE / $DEB_VER)"
		return 1
	fi
	if [ -z "$ALP_VER" ]; then BASE_WHY="could not look up the current Alpine release to check $1"; return 2; fi
	if [[ $tag =~ ^${ALP_VER//./\\.}(\.[0-9]+)?$ ]]; then return 0; fi
	BASE_WHY="$1 is not the penultimate stable Alpine ($ALP_VER; latest is $ALP_LATEST)"
	return 1
}

# ================================================================ discovery

printf '%sInception tester%s\n' "$C_B" "$C_0"
printf '  project: %s\n' "$ROOT"

HAVE_DOCKER=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then HAVE_DOCKER=1; fi
DC=()
if [ $HAVE_DOCKER = 1 ]; then
	if docker compose version >/dev/null 2>&1; then DC=(docker compose)
	elif command -v docker-compose >/dev/null 2>&1; then DC=(docker-compose); fi
fi

# What make would run: the compose file, env file and project name it uses
CF="" ENVF="" PNAME=""
MAKE_N=""
[ -f "$ROOT/Makefile" ] && MAKE_N=$(cd "$ROOT" && timeout "$MAKE_N_TIMEOUT" make -n 2>/dev/null)
abs() { case $2 in /*) printf '%s' "$2" ;; *) printf '%s/%s' "$1" "$2" ;; esac; }
while IFS= read -r line; do
	case $line in *compose*) ;; *) continue ;; esac
	read -r -a w <<<"$line"
	cdir=$ROOT in_dc=0
	for ((i = 0; i < ${#w[@]}; i++)); do
		t=${w[i]//[\"\']/} n=${w[i + 1]:-}
		n=${n//[\"\']/}
		case $t in
		cd) cdir=$(abs "$ROOT" "$n") ;;
		compose | docker-compose | */docker-compose) in_dc=1 ;;
		"&&" | ";" | "|" | "||") in_dc=0 ;;
		esac
		[ $in_dc = 1 ] || continue
		case $t in
		-f | --file) [ -z "$CF" ] && CF=$(abs "$cdir" "$n") ;;
		--file=*) [ -z "$CF" ] && CF=$(abs "$cdir" "${t#--file=}") ;;
		--env-file) [ -z "$ENVF" ] && ENVF=$(abs "$cdir" "$n") ;;
		--env-file=*) [ -z "$ENVF" ] && ENVF=$(abs "$cdir" "${t#--env-file=}") ;;
		-p | --project-name) [ -z "$PNAME" ] && PNAME=$n ;;
		--project-name=*) [ -z "$PNAME" ] && PNAME=${t#--project-name=} ;;
		esac
	done
done <<<"$MAKE_N"
[ -n "$CF" ] && [ -f "$CF" ] && CF=$(cd "$(dirname "$CF")" && pwd)/$(basename "$CF")
if [ -z "$CF" ] || [ ! -f "$CF" ]; then
	CF=$(find "$ROOT/srcs" -maxdepth 2 -type f \( -name docker-compose.yml -o -name docker-compose.yaml \
		-o -name compose.yml -o -name compose.yaml \) 2>/dev/null | sort | head -n 1)
fi
[ -z "$ENVF" ] && [ -n "$CF" ] && [ -f "$(dirname "$CF")/.env" ] && ENVF=$(dirname "$CF")/.env

DCB=() DCF=()
CFG_OK=0
if [ -n "$CF" ] && [ ${#DC[@]} -gt 0 ]; then
	DCB=("${DC[@]}" -f "$CF")
	[ -n "$ENVF" ] && DCB+=(--env-file "$ENVF")
	sublog "docker compose config"
	if CFG_RAW=$("${DCB[@]}" ${PNAME:+-p "$PNAME"} config 2>"$SUBLOG"); then
		CFG=$(printf '%s\n' "$CFG_RAW" | flatten_yaml)
		CFG_OK=1
		[ -z "$PNAME" ] && PNAME=$(cfg name)
	fi
	unset CFG_RAW
	DCF=("${DCB[@]}" -p "$PNAME")
fi
SERVICES=$(cfg_keys services | sort)

# The login: --login, a *.42.fr domain in the env file or config, the README
LOGIN_FROM="--login"
if [ -z "$LOGIN" ]; then
	LOGIN=$({ [ -n "$ENVF" ] && grep -ohE '[A-Za-z0-9-]+\.42\.fr' "$ENVF"; printf '%s\n' "$CFG" | grep -oE '[A-Za-z0-9-]+\.42\.fr'; } 2>/dev/null |
		head -n 1 | sed 's/\.42\.fr$//')
	LOGIN_FROM="the *.42.fr domain in the configuration"
fi
# The docs may hold inline HTML, so the checks read them through md_text
DOCS=$WORK/docs
mkdir -p "$DOCS"
for f in README.md USER_DOC.md DEV_DOC.md; do
	[ -f "$ROOT/$f" ] && md_text "$ROOT/$f" >"$DOCS/$f"
done
if [ -z "$LOGIN" ] && [ -f "$DOCS/README.md" ]; then
	LOGIN=$(head -n 1 "$DOCS/README.md" | sed -n -E 's/.*curriculum by ([A-Za-z0-9-]+).*/\1/p')
	LOGIN_FROM="the README first line"
fi
[ -z "$LOGIN" ] && LOGIN=${USER:-$(id -un)} LOGIN_FROM="\$USER"
LOGIN=$(printf '%s' "$LOGIN" | tr '[:upper:]' '[:lower:]')
DOMAIN="$LOGIN.42.fr"
DATA="/home/$LOGIN/data"

printf '  login:   %s (from %s)\n' "$LOGIN" "$LOGIN_FROM"
printf '  domain:  %s\n' "$DOMAIN"
printf '  compose: %s\n' "${CF:-not found}"
[ -n "$ENVF" ] && printf '  env:     %s\n' "$ENVF"
[ -n "$PNAME" ] && printf '  project: %s\n' "$PNAME"
printf '  log:     %s\n' "$LOG"

spin "looking up the current Debian and Alpine releases"
fetch_releases
spin_stop

# Secret values (never printed): Docker secret files and password-like
# variables of the env file. Used to look for leaks.
SECRET_VALS=() SECRET_SRC=() SECRET_FILES=()
for s in $(cfg_keys secrets); do
	f=$(cfg "secrets.$s.file")
	[ -n "$f" ] || continue
	SECRET_FILES+=("$f")
	[ -f "$f" ] || continue
	v=$(tr -d '\r' <"$f" | sed -e 's/[[:space:]]*$//' | head -n 1)
	[ ${#v} -ge 4 ] && SECRET_VALS+=("$v") SECRET_SRC+=("secret $s")
done
if [ -n "$ENVF" ] && [ -f "$ENVF" ]; then
	while IFS= read -r line; do
		k=${line%%=*} v=${line#*=}
		v=$(printf '%s' "$v" | sed -E "s/^[\"']//; s/[\"']$//")
		if [[ ${k^^} =~ $RX_SECRET_NAME ]] && [ ${#v} -ge 4 ]; then SECRET_VALS+=("$v") SECRET_SRC+=("env $k"); fi
	done < <(grep -E '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$ENVF" | sed -E 's/^[[:space:]]*(export[[:space:]]+)?//')
fi

# Dockerfile and role of every service
declare -A DF ROLE CTX
SVC_NGINX="" SVC_WP="" SVC_DB=""
installs() { df_instructions "$1" 2>/dev/null | grep -iE '^[[:space:]]*RUN[[:space:]]' | grep -E "$RX_INSTALL" | grep -qE "$2"; }
for s in $SERVICES; do
	ctx=$(cfg "services.$s.build.context") df=$(cfg "services.$s.build.dockerfile")
	CTX[$s]=$ctx
	if [ -n "$ctx" ]; then
		case $df in /*) DF[$s]=$df ;; "") DF[$s]=$ctx/Dockerfile ;; *) DF[$s]=$ctx/$df ;; esac
	fi
done
for s in $SERVICES; do
	case $s in nginx) SVC_NGINX=$s ;; wordpress) SVC_WP=$s ;; mariadb) SVC_DB=$s ;; esac
done
for s in $SERVICES; do
	f=${DF[$s]:-}
	[ -n "$f" ] && [ -f "$f" ] || continue
	if [ -z "$SVC_NGINX" ] && installs "$f" "$PKG_NGINX"; then SVC_NGINX=$s; continue; fi
	if [ -z "$SVC_DB" ] && installs "$f" "$PKG_DB"; then SVC_DB=$s; continue; fi
	if [ -z "$SVC_WP" ] && installs "$f" "$PKG_PHPFPM" && grep -rqiE 'wordpress|wp-cli|wp core' "${CTX[$s]}" 2>/dev/null; then SVC_WP=$s; fi
done
[ -n "$SVC_NGINX" ] && ROLE[$SVC_NGINX]=nginx
[ -n "$SVC_WP" ] && ROLE[$SVC_WP]=wordpress
[ -n "$SVC_DB" ] && ROLE[$SVC_DB]=mariadb

# Named volumes used by the WordPress and MariaDB services
declare -A VOL_OF
named_volumes() {
	local i out=""
	for i in $(cfg_idx "services.$1.volumes"); do
		[ "$(cfg "services.$1.volumes[$i].type")" = volume ] && out="$out $(cfg "services.$1.volumes[$i].source")"
	done
	printf '%s' "${out# }"
}
for s in $SVC_WP $SVC_DB; do VOL_OF[$s]=$(named_volumes "$s"); done
DATA_DIRS=()
BIND_BACKED=1
for v in $(cfg_keys volumes); do
	d=$(cfg "volumes.$v.driver_opts.device")
	if [ -n "$d" ]; then DATA_DIRS+=("$d"); else BIND_BACKED=0; fi
done

# ================================================================ static checks

section "Repository layout"
if [ -f "$ROOT/Makefile" ]; then pass "Makefile at the root"; else fail "no Makefile at the root of the project"; fi
if [ -d "$ROOT/srcs" ]; then pass "srcs folder at the root"; else fail "no srcs folder at the root of the project"; fi
if [ -z "$CF" ]; then
	fail "no compose file found (looked at what make runs, then srcs/)"
elif [[ $CF == "$ROOT/srcs/"* ]]; then
	pass "compose file is inside srcs: $(rel "$CF")"
else
	fail "compose file is outside srcs: $CF"
fi
if grep -qE '(docker[[:space:]]+compose|docker-compose)' <<<"$MAKE_N"; then
	pass "make runs docker compose"
else
	fail "make -n shows no docker compose command; the Makefile must build the images with docker compose"
fi
if [ ${#DC[@]} -eq 0 ]; then
	skip "compose file not parsed: docker compose is not available"
elif [ $CFG_OK = 1 ]; then
	pass "compose file is valid"
else
	fail "docker compose config rejects the compose file"
	detail <"$WORK/docker compose config.log"
fi
if [ -n "$ENVF" ] && [ -f "$ENVF" ]; then
	pass "env file present: $(rel "$ENVF")"
else
	warn "no .env file next to the compose file (the subject strongly recommends one)"
fi
for f in "${SECRET_FILES[@]}"; do
	[ -f "$f" ] || fail "secret file missing: $(rel "$f") (docker compose up will fail)"
done

# ---------------------------------------------------------------- docs

section "Documentation"
md_check() { # file pattern topic level
	local n=${1##*/}
	if grep -qiE -- "$2" "$1"; then pass "$n covers $3"; else "$4" "$n does not seem to cover $3"; fi
}
heading() { grep -qiE "^#{1,6}[[:space:]].*$2" "$1"; }
for f in README.md USER_DOC.md DEV_DOC.md; do
	if [ -f "$ROOT/$f" ]; then pass "$f at the root"; else fail "no $f at the root of the project"; fi
done
R=$DOCS/README.md U=$DOCS/USER_DOC.md D=$DOCS/DEV_DOC.md
if [ -f "$R" ]; then
	first=$(head -n 1 "$R")
	if [[ $first =~ ^(_|\*)This\ project\ has\ been\ created\ as\ part\ of\ the\ 42\ curriculum\ by\ [^*_].*(_|\*)$ ]] && [[ $first != \*\** ]]; then
		pass "README first line is the italic 42 curriculum line"
		if ! grep -qiw -- "$LOGIN" <<<"$first"; then warn "README first line does not have $LOGIN"; fi
	else
		fail "README first line must be, in italics: This project has been created as part of the 42 curriculum by <login>"
		printf '%s\n' "found: $first" | detail
	fi
	for h in Description Instructions Resources; do
		if heading "$R" "${h%s}"; then pass "README has a $h section"; else fail "README has no \"$h\" section heading"; fi
	done
	if grep -qiE '(^|[^[:alnum:]])(AI|A\.I\.|artificial intelligence|LLM|ChatGPT|Copilot|Claude|Gemini)([^[:alnum:]]|$)' "$R"; then
		pass "README describes how AI was used"
	else
		fail "README does not describe how AI was used (required in Resources)"
	fi
	md_check "$R" 'virtual machine|(^|[^[:alnum:]])VMs?([^[:alnum:]]|$)' "Virtual Machines vs Docker" fail
	if grep -qiE 'secret' "$R" && grep -qiE 'environment variable|env var|\.env' "$R"; then
		pass "README.md covers Secrets vs Environment Variables"
	else
		fail "README.md does not seem to cover Secrets vs Environment Variables"
	fi
	md_check "$R" 'host[ -]network|network_mode|host mode' "Docker Network vs Host Network" fail
	md_check "$R" 'bind[ -]?mount' "Docker Volumes vs Bind Mounts" fail
	md_check "$R" 'design|choice' "the main design choices" warn
fi
if [ -f "$U" ]; then
	md_check "$U" 'nginx|wordpress|mariadb' "the services the stack provides" warn
	if grep -qiE 'start' "$U" && grep -qiE 'stop' "$U"; then pass "USER_DOC.md explains how to start and stop the project"
	else warn "USER_DOC.md does not seem to explain how to start and stop the project"; fi
	if grep -qiE 'https?://|website|site' "$U" && grep -qiE 'admin|dashboard|wp-admin' "$U"; then
		pass "USER_DOC.md explains how to reach the website and the admin panel"
	else warn "USER_DOC.md does not seem to explain how to reach the website and the admin panel"; fi
	md_check "$U" 'credential|password|secret' "where the credentials are and how to manage them" warn
	md_check "$U" 'docker (compose )?ps|status|logs|health|running' "how to check that the services run" warn
fi
if [ -f "$D" ]; then
	md_check "$D" 'prerequisite|requirement|install|set ?up' "setting up the environment from scratch" warn
	md_check "$D" '\.env|secret|configuration' "the configuration files and secrets" warn
	if grep -qiE '(^|[^[:alnum:]])make' "$D" && grep -qiE 'compose' "$D"; then pass "DEV_DOC.md explains building and launching with make and Docker Compose"
	else warn "DEV_DOC.md does not seem to explain building and launching with make and Docker Compose"; fi
	if grep -qiE 'docker .*(ps|exec|logs|inspect)' "$D" && grep -qiE 'volume' "$D"; then pass "DEV_DOC.md lists commands to manage containers and volumes"
	else warn "DEV_DOC.md does not seem to list commands to manage containers and volumes"; fi
	md_check "$D" 'persist' "where the data is stored and how it persists" warn
fi
for f in "$R" "$U" "$D"; do
	[ -f "$f" ] || continue
	# Links are relative to the document, and all three are at the root
	dir=$ROOT name=${f##*/}
	grep -oE '\]\([^)[:space:]]+' "$f" | sed 's/^](//' | while IFS= read -r t; do
		case $t in http://* | https://* | mailto:* | \#* | "") continue ;; esac
		t=${t%%#*}
		t=${t%%\?*}
		[ -e "$dir/$t" ] || echo "$name: $t"
	done >"$WORK/links"
	if [ -s "$WORK/links" ]; then warn "broken relative links in $name"; detail <"$WORK/links"; fi
done

# ---------------------------------------------------------------- git

section "Git and credentials"
if ! git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
	skip "not a git repository"
else
	tracked=$(git -C "$ROOT" ls-files -- . 2>/dev/null)
	bad=$(printf '%s\n' "$tracked" | grep -iE '(^|/)\.env$|(^|/)\.env\.[^/]*$|(^|/)secrets?/|password|passwd|credential|\.(key|pem|p12|pfx)$' |
		grep -viE 'example|sample|template|dist|\.md$|\.gitkeep$|\.gitignore$' || true)
	if [ -n "$bad" ]; then
		fail "credential files are committed (the evaluation ends here)"
		printf '%s\n' "$bad" | detail
	else
		pass "no env, secret or key files are committed"
	fi
	keys=$(git -C "$ROOT" grep -lIE 'BEGIN ([A-Z]+ )?PRIVATE KEY' -- . 2>/dev/null || true)
	if [ -n "$keys" ]; then fail "private keys are committed"; printf '%s\n' "$keys" | detail; else pass "no private keys are committed"; fi
	if [ ${#SECRET_VALS[@]} -eq 0 ]; then
		skip "no secret values found locally to look for in the repository"
	else
		leaked="" hist=""
		for i in "${!SECRET_VALS[@]}"; do
			if git -C "$ROOT" grep -qIF -e "${SECRET_VALS[$i]}" -- . 2>/dev/null; then leaked="$leaked ${SECRET_SRC[$i]},"; fi
			if [ -n "$(git -C "$ROOT" log --all --format=%h -S"${SECRET_VALS[$i]}" -- . 2>/dev/null | head -n 1)" ]; then hist="$hist ${SECRET_SRC[$i]},"; fi
		done
		if [ -n "$leaked" ]; then fail "committed files contain the value of:${leaked%,}"; else pass "no secret value appears in committed files"; fi
		if [ -n "$hist" ]; then warn "git history contains the value of:${hist%,} (rewrite history or change the passwords)"; else pass "no secret value appears in the git history"; fi
	fi
	for f in "$ENVF" "${SECRET_FILES[@]}"; do
		[ -n "$f" ] && [ -e "$f" ] || continue
		if git -C "$ROOT" ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then continue; fi
		if git -C "$ROOT" check-ignore -q -- "$f"; then pass "$(rel "$f") is ignored by git"
		else warn "$(rel "$f") is not ignored by git and could be committed by mistake"; fi
	done
	lit=$(git -C "$ROOT" grep -nIiE "${RX_SECRET_NAME,,}[a-z_]*[[:space:]]*[:=][[:space:]]*[\"']?[^\"'\$[:space:]{<(][^[:space:]\"']{3,}" -- . \
		':!*.md' ':!*example*' ':!*sample*' 2>/dev/null | grep -v -F "$(basename "$SELF")" | cut -d: -f1,2 || true)
	if [ -n "$lit" ]; then warn "lines that look like hard-coded passwords (check them):"; printf '%s\n' "$lit" | detail; fi
fi

# ---------------------------------------------------------------- compose

section "Compose file"
if [ $CFG_OK != 1 ]; then
	skip "compose file could not be parsed"
else
	if grep -qE '^networks:' "$CF"; then pass "compose file declares networks"; else fail "compose file has no top-level networks: section"; fi
	for s in $SERVICES; do
		[ "$(cfg "services.$s.network_mode")" = host ] && fail "$s uses the host network"
		[ "$(cfg "services.$s.build.network")" = host ] && fail "$s builds on the host network"
		{ cfg_has "services.$s.links" || cfg_has "services.$s.external_links"; } && fail "$s uses links, which are forbidden"
		[ "$(cfg "services.$s.network_mode")" = host ] || cfg_has "services.$s.networks." || warn "$s joins no declared network"
		for k in pid ipc; do [ "$(cfg "services.$s.$k")" = host ] && warn "$s shares the host $k namespace"; done
	done
	if ! printf '%s\n' "$CFG" | grep -qE '^services\.[^.]+\.(network_mode[[:space:]]host|build\.network[[:space:]]host|links|external_links)'; then
		pass "no host network and no links"
	fi
	if grep -nE -- "--link([[:space:]=]|$)" "$CF" "$ROOT/Makefile" >/dev/null 2>&1; then fail "--link is used"; grep -nE -- "--link([[:space:]=]|$)" "$CF" "$ROOT/Makefile" | detail
	else pass "no --link in the compose file or the Makefile"; fi

	for role in nginx wordpress mariadb; do
		case $role in nginx) s=$SVC_NGINX ;; wordpress) s=$SVC_WP ;; mariadb) s=$SVC_DB ;; esac
		if [ -n "$s" ]; then pass "$role runs in its own service: $s"; else fail "no service runs $role (no Dockerfile installs it)"; fi
	done
	[ -n "$SVC_WP" ] && [ "$SVC_WP" = "$SVC_NGINX" ] && fail "WordPress and NGINX share a service"

	for s in $SERVICES; do
		img=$(cfg "services.$s.image")
		if [ -z "$(cfg "services.$s.build.context")" ]; then
			fail "$s has no build: it would use a ready-made image ($img)"
			continue
		fi
		if [ -z "$img" ]; then
			fail "$s has no image: name, so compose names it ${PNAME}-$s; the image must have the same name as the service"
		elif [ "${img%:*}" = "$s" ] || { [[ $img != *:* ]] && [ "$img" = "$s" ]; }; then
			pass "$s image is named after the service: $img"
			case $img in *:latest | "$s") warn "$s image is tagged latest (the subject prohibits the latest tag)" ;; esac
		else
			fail "$s image is named $img, not after the service"
		fi
		pol=$(cfg "services.$s.restart")
		case $pol in
		always | unless-stopped | on-failure | on-failure:*) pass "$s restarts on crash (restart: $pol)" ;;
		*) fail "$s has no restart policy (containers must restart after a crash)" ;;
		esac
		for k in $(cfg_keys "services.$s.build.args"); do
			[[ ${k^^} =~ $RX_SECRET_NAME ]] && fail "$s passes $k as a build argument, which stays in the image history"
		done
		for k in command entrypoint; do
			c=$(cfg_join "services.$s.$k")
			[ -z "$c" ] && continue
			if grep -qE -- "$RX_LOOP" <<<"$c"; then fail "$s $k keeps the container alive with a hack: $c"; fi
			if grep -qE -- "$RX_BG" <<<"$c"; then fail "$s $k runs a program in the background: $c"; fi
		done
	done

	# Ports: NGINX publishes 443 only; nothing else is reachable from outside
	for s in $SERVICES; do
		pubs=""
		for i in $(cfg_idx "services.$s.ports"); do pubs="$pubs $(cfg "services.$s.ports[$i].published"):$(cfg "services.$s.ports[$i].target")"; done
		pubs=${pubs# }
		if [ "$s" = "$SVC_NGINX" ]; then
			if [ "$pubs" = "443:443" ]; then pass "$s publishes port 443 only"
			elif [ -z "$pubs" ]; then fail "$s publishes no port; it must be the entry point on 443"
			else fail "$s publishes $pubs; only 443 is allowed"; fi
		elif [ -n "$pubs" ]; then
			if [ -n "${ROLE[$s]:-}" ]; then fail "$s publishes $pubs; NGINX on 443 must be the only entry point"
			else warn "$s (bonus service?) publishes $pubs"; fi
		fi
	done

	# Volumes: two named volumes, stored under /home/login/data
	for s in $SVC_DB $SVC_WP; do
		if [ -n "${VOL_OF[$s]}" ]; then pass "$s stores its data in a named volume: ${VOL_OF[$s]}"
		else fail "$s uses no named volume for its data"; fi
		for i in $(cfg_idx "services.$s.volumes"); do
			[ "$(cfg "services.$s.volumes[$i].type")" = bind ] &&
				warn "$s bind-mounts $(cfg "services.$s.volumes[$i].source") (bind mounts are not allowed for the two data volumes)"
		done
	done
	if [ -n "$SVC_DB" ] && [ -n "$SVC_WP" ] && [ -n "${VOL_OF[$SVC_DB]}" ] && [ -n "${VOL_OF[$SVC_WP]}" ]; then
		shared=$(comm -12 <(tr ' ' '\n' <<<"${VOL_OF[$SVC_DB]}" | sort) <(tr ' ' '\n' <<<"${VOL_OF[$SVC_WP]}" | sort))
		if [ -z "$shared" ]; then pass "database and website files use separate volumes"
		else fail "database and website files share the volume $shared"; fi
	fi
	for v in $(for s in $SVC_DB $SVC_WP; do printf '%s\n' ${VOL_OF[$s]}; done | sort -u); do
		d=$(cfg "volumes.$v.driver_opts.device")
		if [ "$(cfg "volumes.$v.external")" = true ]; then
			skip "volume $v is external; checked when running"
		elif [[ $d == "$DATA"/* || $d == "$DATA" ]]; then
			pass "volume $v stores its data in $d"
		else
			fail "volume $v does not store its data in $DATA (device: ${d:-none})"
		fi
	done

	if printf '%s\n' "$CFG" | grep -qE '^services\.[^.]+\.(environment\.|env_file)'; then pass "services get environment variables"
	else fail "no service uses environment variables (mandatory)"; fi
	if [ -n "$(cfg_keys secrets)" ]; then pass "Docker secrets are used: $(cfg_keys secrets | tr '\n' ' ')"
	else warn "no Docker secrets (strongly recommended for passwords)"; fi
fi

# ---------------------------------------------------------------- Dockerfiles

section "Dockerfiles"
declare -A SEEN_DF
LOCAL_IMAGES=" "
for s in $SERVICES; do LOCAL_IMAGES="$LOCAL_IMAGES$(cfg "services.$s.image") "; done
for s in $SERVICES; do
	f=${DF[$s]:-}
	[ -n "$f" ] || continue
	if [ ! -f "$f" ]; then fail "$s: Dockerfile missing: $(rel "$f")"; continue; fi
	ins=$(df_instructions "$f")
	if [ -z "$ins" ]; then fail "$s: Dockerfile is empty: $(rel "$f")"; continue; fi
	if [ -n "${SEEN_DF[$f]:-}" ]; then fail "$s shares its Dockerfile with ${SEEN_DF[$f]} (one Dockerfile per service)"; fi
	SEEN_DF[$f]=$s
	if [[ $f == "$ROOT/srcs/"* ]]; then pass "$s: own Dockerfile in srcs: $(rel "$f")"; else fail "$s: Dockerfile is outside srcs: $f"; fi

	# FROM: penultimate stable Alpine or Debian, an earlier stage, or a local image
	declare -A ARGS=()
	for k in $(cfg_keys "services.$s.build.args"); do ARGS[$k]=$(cfg "services.$s.build.args.$k"); done
	stages=" " froms=0 last_from=""
	while IFS= read -r l; do
		kw=$(awk '{ print toupper($1) }' <<<"$l")
		if [ "$kw" = ARG ] && [ $froms = 0 ]; then
			a=$(awk '{ print $2 }' <<<"$l")
			[[ $a == *=* ]] && [ -z "${ARGS[${a%%=*}]:-}" ] && ARGS[${a%%=*}]=$(sed -E "s/^[\"']//; s/[\"']$//" <<<"${a#*=}")
		fi
		[ "$kw" = FROM ] || continue
		froms=$((froms + 1))
		img=$(awk '{ for (i = 2; i <= NF; i++) if ($i !~ /^--/) { print $i; exit } }' <<<"$l")
		for k in "${!ARGS[@]}"; do img=${img//\$\{$k\}/${ARGS[$k]}}; img=${img//\$$k/${ARGS[$k]}}; done
		alias=$(awk '{ for (i = 2; i < NF; i++) if (toupper($i) == "AS") print $(i + 1) }' <<<"$l")
		last_from=$img
		if [[ $stages == *" $img "* ]]; then :
		elif [[ $LOCAL_IMAGES == *" $img "* ]]; then pass "$s: FROM $img, an image built by this project"
		else
			check_base "$img"
			case $? in
			0) pass "$s: FROM $img (penultimate stable)" ;;
			1) fail "$s: $BASE_WHY" ;;
			2) warn "$s: $BASE_WHY" ;;
			esac
		fi
		[ -n "$alias" ] && stages="$stages$alias "
	done <<<"$ins"
	unset ARGS
	[ $froms = 0 ] && fail "$s: Dockerfile has no FROM"

	# Passwords in the Dockerfile
	pw=$(grep -niE "^[[:space:]]*(ENV|ARG)[[:space:]]+[A-Za-z_]*${RX_SECRET_NAME}[A-Za-z_]*[[:space:]]*[=[:space:]][[:space:]]*[^[:space:]]" <<<"$ins" |
		grep -viE '_FILE[=[:space:]]|/run/secrets' | cut -c1-80)
	if [ -n "$pw" ]; then fail "$s: Dockerfile sets a password"; printf '%s\n' "$pw" | sed -E 's/(=|[[:space:]])[^[:space:]]+$/\1<value>/' | detail
	elif src=$(secret_hit "$(cat "$f")"); then fail "$s: Dockerfile contains the value of $src"
	else pass "$s: no password in the Dockerfile"; fi
	cp_secret=$(grep -iE '^[[:space:]]*(COPY|ADD)[[:space:]].*(\.env([[:space:]]|$)|secret)' <<<"$ins")
	[ -n "$cp_secret" ] && { fail "$s: Dockerfile copies env or secret files into the image"; printf '%s\n' "$cp_secret" | detail; }
	leak=""
	while IFS= read -r g; do
		[ "$g" = "$ENVF" ] && continue
		for k in "${SECRET_FILES[@]}"; do [ "$g" = "$k" ] && continue 2; done
		src=$(secret_hit "$(cat "$g")") && leak="$leak $(rel "$g") ($src)"
	done < <(find "${CTX[$s]}" -type f -size -1024k 2>/dev/null)
	[ -n "$leak" ] && fail "$s: build context files contain secret values:$leak"

	# How the container starts
	ep=$(grep -iE '^[[:space:]]*(ENTRYPOINT|CMD)[[:space:]]' <<<"$ins")
	if [ -z "$ep" ] && [ -z "$(cfg_join "services.$s.command")$(cfg_join "services.$s.entrypoint")" ]; then
		fail "$s: no ENTRYPOINT or CMD; the container would run the base image's shell"
	fi
	while IFS= read -r l; do
		[ -n "$l" ] || continue
		c=$(unjson "$(sed -E 's/^[[:space:]]*[A-Za-z]+[[:space:]]+//' <<<"$l")")
		if grep -qE -- "$RX_LOOP" <<<"$c"; then fail "$s: $l keeps the container alive with a hack"; fi
		if grep -qE -- "$RX_BG" <<<"$c"; then fail "$s: $l runs a program in the background"; fi
		if [[ $c =~ ^(/usr)?(/bin/)?(ba|da|a|z)?sh([[:space:]]+-[il]+)*$ ]]; then fail "$s: $l starts a bare shell"; fi
	done <<<"$ep"

	# The service does one thing only
	case ${ROLE[$s]:-} in
	wordpress | mariadb) installs "$f" "$PKG_NGINX" && fail "$s: Dockerfile installs NGINX" ;;
	esac
	case ${ROLE[$s]:-} in
	nginx) installs "$f" "$PKG_PHPFPM|$PKG_DB" && fail "$s: Dockerfile installs PHP-FPM or MariaDB next to NGINX" ;;
	wordpress) installs "$f" "$PKG_DB" && fail "$s: Dockerfile installs the MariaDB server next to WordPress" ;;
	esac
done
[ -n "$REL_NOTE" ] && warn "$REL_NOTE"

# ---------------------------------------------------------------- scripts

section "Scripts"
SCRIPTS=()
while IFS= read -r f; do
	[ "$f" = "$SELF" ] && continue
	case $f in
	*.sh | *.bash | */Makefile | */Dockerfile* | *.yml | *.yaml) SCRIPTS+=("$f") ;;
	*) [ "$(head -c 2 "$f" 2>/dev/null)" = "#!" ] && SCRIPTS+=("$f") ;;
	esac
done < <(find "$ROOT" \( -name .git -o -name node_modules \) -prune -o -type f -size -1024k -print 2>/dev/null)
info "detected ${#SCRIPTS[@]} scripts, Dockerfiles, Makefiles and compose files"
hits=""
for f in "${SCRIPTS[@]}"; do
	h=$(code_lines "$f" | grep -E -- "$RX_LOOP" | cut -c1-100)
	[ -n "$h" ] && hits="$hits$(sed "s|^|$(rel "$f"):|" <<<"$h")"$'\n'
done
if [ -n "$hits" ]; then fail "infinite loops or keep-alive hacks found"; printf '%s' "$hits" | detail
else pass "no infinite loops or keep-alive hacks"; fi
hits=""
for f in "${SCRIPTS[@]}"; do
	h=$(code_lines "$f" | grep -E -- "--link([[:space:]=]|$)")
	[ -n "$h" ] && hits="$hits$(rel "$f"):$h"$'\n'
done
if [ -n "$hits" ]; then fail "--link is used"; printf '%s' "$hits" | detail; else pass "no --link anywhere"; fi

# Entrypoint scripts: the ones inside build contexts
for s in $SERVICES; do
	ctx=${CTX[$s]:-}
	[ -n "$ctx" ] || continue
	for f in "${SCRIPTS[@]}"; do
		[[ $f == "$ctx/"* ]] || continue
		case $f in */Dockerfile* | *.yml | *.yaml | */Makefile) continue ;; esac
		bg=$(code_lines "$f" | grep -E -- "$RX_BG" | cut -c1-100)
		if [ -n "$bg" ]; then
			warn "$s: $(rel "$f") starts a program in the background (the evaluation sheet forbids it unless it is only a temporary step)"
			printf '%s\n' "$bg" | detail
		fi
		if ! code_lines "$f" | grep -qE '(^|[^[:alnum:]_])exec[[:space:]]'; then
			warn "$s: $(rel "$f") never uses exec, so the shell may stay PID 1 instead of the daemon"
		fi
	done
done

if [ $STATIC = 1 ]; then
	SKIP_RUNTIME="--static was given"
elif [ $HAVE_DOCKER = 0 ]; then
	SKIP_RUNTIME="Docker is not running"
elif [ ${#DC[@]} -eq 0 ]; then
	SKIP_RUNTIME="docker compose is not installed"
elif [ $CFG_OK != 1 ] || [ ! -f "$ROOT/Makefile" ]; then
	SKIP_RUNTIME="the Makefile or the compose file is missing or broken"
else
	SKIP_RUNTIME=""
fi

# ================================================================ runtime

declare -A CID
refresh_cids() {
	local s
	for s in $SERVICES; do CID[$s]=$("${DCF[@]}" ps -a -q "$s" 2>/dev/null | head -n 1); done
}
WAIT_BAD=""
wait_healthy() {
	local end s c st
	now; end=$((NOW + $1 * 100))
	spin "waiting for the containers to be healthy"
	while now; [ $NOW -lt $end ]; do
		WAIT_BAD=""
		for s in $SERVICES; do
			c=$("${DCF[@]}" ps -q "$s" 2>/dev/null | head -n 1)
			if [ -z "$c" ]; then WAIT_BAD="$s is not running"; break; fi
			st=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)
			case $st in "running " | "running healthy") ;; *) WAIT_BAD="$s is $st"; break ;; esac
		done
		[ -z "$WAIT_BAD" ] && { spin_stop; return 0; }
		sleep "$HEALTH_POLL"
	done
	spin_stop
	return 1
}
run_make() { # label
	local log t0 rc
	now; t0=$NOW
	sublog "make ($1)"; log=$SUBLOG
	info "make ($1) running (full output at the end of the log)"
	spin "make ($1)"
	timeout "$MAKE_TIMEOUT" make -C "$ROOT" </dev/null >"$log" 2>&1
	rc=$?
	spin_stop
	now
	if [ $rc = 0 ]; then pass "make ($1) succeeded in $(((NOW - t0) / 100))s"; return 0; fi
	[ $rc = 124 ] && fail "make ($1) did not finish within ${MAKE_TIMEOUT}s" || fail "make ($1) failed with exit status $rc"
	tail -n "$MAKE_LOG_LINES" "$log" | detail "$MAKE_LOG_LINES"
	return 1
}
dump_service() { # service
	local c=${CID[$1]:-}
	[ -n "$c" ] || return
	docker logs --tail "$DETAIL_LINES" "$c" 2>&1 | detail
}
in_c() { docker exec "$@" 2>/dev/null; }
procs() { in_c "$1" sh -c 'for p in /proc/[0-9]*; do cat "$p/comm"; done 2>/dev/null' | sort -u; }

CURL=(curl -sk --max-time "$HTTP_TIMEOUT" --resolve "$DOMAIN:443:127.0.0.1" --resolve "$DOMAIN:80:127.0.0.1")
site_ok() { # prints nothing; 0 when the home page is the installed WordPress site
	local body
	body=$("${CURL[@]}" -L --max-redirs 5 "https://$DOMAIN/" 2>/dev/null) || return 1
	grep -qE 'wp-content|wp-includes' <<<"$body" && ! grep -q 'wp-admin/install.php' <<<"$body"
}

# WordPress access, filled in by wp_probe
WPC="" DBC="" WPROOT="" DB_NAME="" DB_USER="" DB_PASS="" DB_HOSTNAME="" DB_PORT="" TP="" SQL_VIA=""
php_define() { sed -n -E "s/^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]$1['\"][[:space:]]*,[[:space:]]*(.*)\)[[:space:]]*;.*$/\1/p" <<<"$WPCONF" | head -n 1 | trim; }
php_value() {
	local e=$1 n
	case $e in
	\'*\' | \"*\") printf '%s' "${e:1:${#e}-2}" ;;
	*getenv* | *_ENV* | *_SERVER*)
		n=$(grep -oE "['\"][A-Za-z_][A-Za-z0-9_]*['\"]" <<<"$e" | head -n 1 | tr -d "'\"")
		in_c "$WPC" printenv "$n" | tr -d '\r\n' ;;
	*file_get_contents*)
		n=$(grep -oE "['\"][^'\"]+['\"]" <<<"$e" | head -n 1 | tr -d "'\"")
		in_c "$WPC" cat "$n" | tr -d '\r' | sed -e 's/[[:space:]]*$//' | head -n 1 ;;
	esac
}
wp_probe() {
	WPC=${CID[$SVC_WP]:-} DBC=${CID[$SVC_DB]:-} SQL_VIA=""
	[ -n "$WPC" ] || return 1
	WPROOT=$(in_c "$WPC" sh -c 'for d in /var/www/html /var/www/wordpress /var/www /srv/www/wordpress /srv/www /usr/share/nginx/html /var/www/localhost/htdocs; do
		if [ -f "$d/wp-config.php" ]; then echo "$d"; exit 0; fi; done
		f=$(find / -xdev -maxdepth 6 -name wp-config.php 2>/dev/null | head -n 1); [ -n "$f" ] && dirname "$f"')
	[ -n "$WPROOT" ] || return 1
	WPCONF=$(in_c "$WPC" cat "$WPROOT/wp-config.php")
	DB_NAME=$(php_value "$(php_define DB_NAME)")
	DB_USER=$(php_value "$(php_define DB_USER)")
	DB_PASS=$(php_value "$(php_define DB_PASSWORD)")
	DB_HOSTNAME=$(php_value "$(php_define DB_HOST)")
	DB_PORT=""
	[[ $DB_HOSTNAME == *:* ]] && DB_PORT=${DB_HOSTNAME#*:} DB_HOSTNAME=${DB_HOSTNAME%%:*}
	TP=$(sed -n -E "s/^[[:space:]]*\\\$table_prefix[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" <<<"$WPCONF" | head -n 1)
	TP=${TP:-wp_}
	unset WPCONF
	return 0
}
sql_try() { # container host port query
	[ -n "$1" ] && [ -n "$2" ] || return 1
	docker exec -e MYSQL_PWD="$DB_PASS" "$1" sh -c '
		cl=$(command -v mariadb || command -v mysql) || exit 127
		if [ -n "$2" ]; then exec "$cl" -h "$1" -P "$2" -u "$3" -N -B -D "$4" -e "$5"; fi
		exec "$cl" -h "$1" -u "$3" -N -B -D "$4" -e "$5"' sh "$2" "$3" "$DB_USER" "$DB_NAME" "$4" 2>/dev/null
}
sql() {
	local v out
	if [ -n "$SQL_VIA" ]; then IFS='|' read -r -a v <<<"$SQL_VIA"; sql_try "${v[0]}" "${v[1]}" "${v[2]:-}" "$1"; return; fi
	[ -n "$DB_USER" ] && [ -n "$DB_NAME" ] || return 1
	for via in "$WPC|$DB_HOSTNAME|$DB_PORT" "$DBC|localhost|" "$DBC|127.0.0.1|"; do
		IFS='|' read -r -a v <<<"$via"
		if out=$(sql_try "${v[0]}" "${v[1]}" "${v[2]:-}" "$1"); then SQL_VIA=$via; printf '%s\n' "$out"; return 0; fi
	done
	return 1
}
# Removes the persistence test's file and database row. Also runs on exit, so
# an interrupted or failed run does not leave them in the data.
remove_markers() {
	local d
	[ $MARK_FILE = 1 ] || [ $MARK_DB = 1 ] || return 0
	# Container IDs change when the stack restarts
	refresh_cids
	wp_probe >/dev/null 2>&1
	if [ $MARK_FILE = 1 ]; then
		in_c "$WPC" rm -f "$WPROOT/.$MARKER"
		for d in "${DATA_DIRS[@]}"; do rm -f "$d/.$MARKER" 2>/dev/null; done
		MARK_FILE=0
		for d in "${DATA_DIRS[@]}"; do [ -e "$d/.$MARKER" ] && MARK_FILE=1; done
		[ $MARK_FILE = 1 ] && printf '  %sWARN%s could not remove the test file .%s from the WordPress data; delete it by hand\n' "$C_Y" "$C_0" "$MARKER"
	fi
	if [ $MARK_DB = 1 ]; then
		if sql "DELETE FROM \`${TP}options\` WHERE option_name = '$MARKER'" >/dev/null; then MARK_DB=0
		else printf "  %sWARN%s could not remove the test row from the database (stack down?); run: DELETE FROM \`%soptions\` WHERE option_name = '$MARKER';\n" "$C_Y" "$C_0" "$TP"; fi
	fi
}
wp_users() { # "login<TAB>admin|user" per line
	if sql "SELECT 1" >/dev/null; then
		sql "SELECT u.user_login, IF(m.meta_value LIKE '%\"administrator\"%', 'admin', 'user') FROM \`${TP}users\` u
			LEFT JOIN \`${TP}usermeta\` m ON m.user_id = u.ID AND m.meta_key = '${TP}capabilities' ORDER BY u.ID"
		return
	fi
	in_c "$WPC" sh -c 'command -v wp >/dev/null && wp --allow-root --path="$1" user list --fields=user_login,roles --format=csv' sh "$WPROOT" |
		tail -n +2 | awk -F, '{ print $1 "\t" ($2 ~ /administrator/ ? "admin" : "user") }'
}

runtime() {
	# ------------------------------------------------------------ start
	section "Build and start"
	local s c v d img out code loc t0 i p
	if [ $FRESH = 1 ] && [ $YES = 0 ]; then
		if [ -t 0 ]; then
			printf '  --fresh deletes everything in: %s\n  Continue? [y/N] ' "${DATA_DIRS[*]}"
			read -r ans
			[[ $ans == [yY]* ]] || { echo "  aborted"; exit 2; }
		else
			echo "  --fresh needs --yes when not run from a terminal" >&2; exit 2
		fi
	fi
	sublog "cleanup before the build"
	spin "stopping the project's containers"
	for p in $(docker ps -a --format '{{.Label "com.docker.compose.project"}}\t{{.Label "com.docker.compose.project.config_files"}}' |
		awk -F'\t' -v f="$CF" 'index($2, f) { print $1 }' | sort -u) "$PNAME"; do
		"${DCB[@]}" -p "$p" down --remove-orphans >>"$SUBLOG" 2>&1
	done
	spin_stop
	if [ $FRESH = 1 ]; then
		img=""
		for i in $("${DCF[@]}" config --images 2>/dev/null); do docker image inspect "$i" >/dev/null 2>&1 && img=$i && break; done
		for d in "${DATA_DIRS[@]}"; do
			[ -d "$d" ] || continue
			if [[ $d != "$DATA"/* ]]; then warn "not wiping $d: it is outside $DATA"; continue; fi
			if find "$d" -mindepth 1 -delete 2>/dev/null; then info "emptied $d"
			elif [ -n "$img" ] && docker run --rm --user 0 --entrypoint /bin/sh -v "$d:/wipe" "$img" -c 'find /wipe -mindepth 1 -delete' >/dev/null 2>&1; then
				info "emptied $d (through Docker, files belong to another user)"
			elif sudo -n true 2>/dev/null && sudo find "$d" -mindepth 1 -delete; then info "emptied $d (with sudo)"
			else fail "could not empty $d; remove its contents by hand and run again"; return; fi
		done
	fi
	local vflag=()
	[ $BIND_BACKED = 1 ] && vflag=(-v)
	sublog "cleanup before the build"
	spin "removing the project's containers, images and network"
	"${DCF[@]}" down --remove-orphans --rmi all "${vflag[@]}" >>"$SUBLOG" 2>&1
	spin_stop
	info "removed this project's containers, images and network$([ $BIND_BACKED = 1 ] && printf ' and volume objects'); data in $DATA kept$([ $FRESH = 1 ] && printf ' (emptied by --fresh)')"
	for s in $SERVICES; do
		n=$(cfg "services.$s.container_name")
		[ -n "$n" ] && docker ps -a -q --filter "name=^/${n}\$" | grep -q . &&
			warn "a container named $n from another project exists; make may fail on the name clash"
	done

	run_make first || return
	if wait_healthy "$WAIT_TIMEOUT"; then pass "all services are running and healthy"
	else
		fail "stack not healthy after ${WAIT_TIMEOUT}s: $WAIT_BAD"
		"${DCF[@]}" ps -a 2>&1 | detail
	fi
	refresh_cids
	declare -A RC0
	for s in $SERVICES; do RC0[$s]=$(docker inspect -f '{{.RestartCount}}' "${CID[$s]}" 2>/dev/null); done
	spin "checking that no container keeps restarting" "$RESTART_WINDOW"
	sleep "$RESTART_WINDOW"
	spin_stop
	local loops=""
	for s in $SERVICES; do
		[ "$(docker inspect -f '{{.RestartCount}} {{.State.Status}}' "${CID[$s]}" 2>/dev/null)" = "${RC0[$s]} running" ] || loops="$loops $s"
	done
	if [ -z "$loops" ]; then pass "no container restarted or stopped in the ${RESTART_WINDOW}s after start"
	else fail "containers keep restarting or stopped:$loops"; for s in $loops; do dump_service "$s"; done; fi
	for s in $SERVICES; do
		[ -n "${CID[$s]}" ] && [ -n "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "${CID[$s]}")" ] ||
			fail "$s has no container created by docker compose"
	done

	# ------------------------------------------------------------ containers
	section "Containers"
	for s in $SERVICES; do
		c=${CID[$s]}
		[ -n "$c" ] || { fail "$s has no container"; continue; }
		img=$(docker inspect -f '{{.Config.Image}}' "$c")
		if [ "${img%:*}" = "$s" ]; then pass "$s runs image $img, named after the service"
		else fail "$s runs image $img; the image must have the same name as the service"; fi
		# Compose labels the images it builds; a pulled image has no such label
		if [ "$(docker image inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$img" 2>/dev/null)" = "$s" ]; then
			pass "$s image was built by docker compose from its Dockerfile"
		elif [ "$(docker image inspect -f '{{len .RepoDigests}}' "$img" 2>/dev/null)" = 0 ]; then
			pass "$s image was built locally"
		else
			warn "$s image has no docker compose build label; check that it was built from its Dockerfile"
		fi
		os=$(in_c "$c" sh -c '. /etc/os-release; echo "$ID $VERSION_ID"')
		case $os in
		"debian $DEB_VER"*) pass "$s runs Debian $DEB_VER ($DEB_CODE), the penultimate stable" ;;
		"alpine "*)
			if [ -z "$ALP_VER" ]; then warn "$s runs Alpine ${os#alpine }; could not check the current release"
			elif [[ ${os#alpine } == "$ALP_VER" || ${os#alpine } == "$ALP_VER".* ]]; then pass "$s runs Alpine ${os#alpine }, the penultimate stable"
			else fail "$s runs Alpine ${os#alpine }, not the penultimate stable ($ALP_VER)"; fi ;;
		"") warn "$s: could not read /etc/os-release" ;;
		*) fail "$s runs $os, not the penultimate stable Debian or Alpine" ;;
		esac
		pid1=$(in_c "$c" cat /proc/1/comm)
		cmd1=$(in_c "$c" sh -c 'tr "\0" " " </proc/1/cmdline' | cut -c1-80)
		case ${ROLE[$s]:-} in
		nginx) want='^nginx' ;; wordpress) want='^php-?fpm' ;; mariadb) want='^(mariadbd|mysqld)' ;; *) want='' ;;
		esac
		case $pid1 in
		sh | bash | dash | ash | zsh | tail | sleep)
			fail "$s: PID 1 is '$cmd1', not the service; it will not get signals (run the daemon with exec in the foreground)" ;;
		tini | dumb-init | docker-init | s6-svscan) pass "$s: PID 1 is the init $pid1" ;;
		"") warn "$s: could not read PID 1" ;;
		*)
			if [ -z "$want" ] || grep -qE "$want" <<<"$pid1"; then pass "$s: PID 1 is the daemon ($pid1) in the foreground"
			else warn "$s: PID 1 is $pid1 ($cmd1)"; fi ;;
		esac
		ps_list=$(procs "$c" | tr '\n' ' ')
		case ${ROLE[$s]:-} in
		nginx) grep -qE 'php-?fpm|mariadbd|mysqld' <<<"$ps_list" && fail "$s also runs PHP-FPM or MariaDB: $ps_list" ;;
		wordpress) grep -qE '(^| )nginx|mariadbd|mysqld' <<<"$ps_list" && fail "$s also runs NGINX or MariaDB: $ps_list" ;;
		mariadb) grep -qE '(^| )nginx|php-?fpm' <<<"$ps_list" && fail "$s also runs NGINX or PHP-FPM: $ps_list" ;;
		esac
		case ${ROLE[$s]:-} in
		nginx) grep -qE '(^| )nginx' <<<"$ps_list" && pass "$s runs NGINX only" || fail "$s does not run NGINX" ;;
		wordpress) grep -qE 'php-?fpm' <<<"$ps_list" && pass "$s runs PHP-FPM without NGINX" || fail "$s does not run PHP-FPM" ;;
		mariadb) grep -qE 'mariadbd|mysqld' <<<"$ps_list" && pass "$s runs MariaDB without NGINX" || fail "$s does not run MariaDB" ;;
		esac
		pol=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$c")
		case $pol in always | unless-stopped | on-failure) ;; *) fail "$s container restart policy is '${pol:-none}'" ;; esac
		envs=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$img" 2>/dev/null)
		hist=$(docker history --no-trunc --format '{{.CreatedBy}}' "$img" 2>/dev/null)
		if src=$(secret_hit "$envs$hist"); then fail "$s image contains the value of $src (in its env or build history)"
		else pass "$s image has no password in its env or build history"; fi
		if src=$(secret_hit "$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c")"); then
			info "$s gets $src through an environment variable (allowed; secrets are safer)"
		fi
	done

	# ------------------------------------------------------------ network
	section "Network and ports"
	local common="" nets first=1
	for s in $SERVICES; do
		c=${CID[$s]}
		[ -n "$c" ] || continue
		mode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$c")
		case $mode in host | none) fail "$s uses network mode $mode" ;; esac
		nets=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$c" | grep -vxE 'bridge|host|none|' | sort)
		if [ $first = 1 ]; then common=$nets first=0
		else common=$(comm -12 <(printf '%s\n' "$common") <(printf '%s\n' "$nets")); fi
	done
	common=$(printf '%s\n' "$common" | grep -v '^$' | head -n 1)
	if [ -n "$common" ]; then
		pass "all containers share the user-defined network $common"
		docker network ls --format '{{.Name}}' | grep -qx "$common" && pass "docker network ls lists $common"
	else
		fail "the containers do not share a user-defined Docker network"
	fi
	for s in $SERVICES; do
		c=${CID[$s]}
		[ -n "$c" ] || continue
		pub=$(docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{if $b}}{{range $b}}{{$p}}->{{.HostPort}} {{end}}{{end}}{{end}}' "$c" | xargs -n1 2>/dev/null | sort -u | tr '\n' ' ')
		pub=${pub% }
		if [ "$s" = "$SVC_NGINX" ]; then
			if [ "$pub" = "443/tcp->443" ]; then pass "$s is reachable from the host on port 443 only"
			else fail "$s publishes '${pub:-nothing}'; it must publish 443 only"; fi
		elif [ -n "$pub" ]; then
			if [ -n "${ROLE[$s]:-}" ]; then fail "$s is reachable from the host ($pub); only NGINX may be"
			else warn "$s (bonus service?) is reachable from the host: $pub"; fi
		fi
	done

	# ------------------------------------------------------------ volumes
	section "Volumes"
	for s in $SVC_DB $SVC_WP; do
		c=${CID[$s]}
		[ -n "$c" ] || continue
		vols=$(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{.Destination}}{{println}}{{end}}{{end}}' "$c" | grep -v '^$')
		if [ -z "$vols" ]; then fail "$s has no named volume mounted"; continue; fi
		while read -r v d; do
			if docker volume inspect "$v" 2>/dev/null | grep -qF "$DATA/"; then
				pass "$s: docker volume inspect $v shows $DATA/ (mounted on $d)"
			else
				fail "$s: docker volume inspect $v does not show $DATA/"
			fi
		done <<<"$vols"
		# Docker secrets are bind mounts under /run/secrets; those are fine
		bind=$(docker inspect -f '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}} -> {{.Destination}}{{println}}{{end}}{{end}}' "$c" |
			grep -v -e '^$' -e ' -> /run/secrets/')
		[ -n "$bind" ] && { warn "$s also has bind mounts"; printf '%s\n' "$bind" | detail; }
	done
	for d in "${DATA_DIRS[@]}"; do
		if [ ! -d "$d" ]; then warn "$d does not exist on this machine (is Docker running in another VM?)"
		elif [ -n "$(ls -A "$d" 2>/dev/null)" ]; then pass "$d holds data on the host"
		elif [ ! -r "$d" ]; then skip "$d is not readable by $(id -un)"
		else fail "$d is empty on the host"; fi
	done

	# ------------------------------------------------------------ TLS and HTTPS
	section "TLS and HTTPS"
	ip=$(getent hosts "$DOMAIN" | awk '{ print $1; exit }')
	if [ -z "$ip" ]; then warn "$DOMAIN does not resolve here; add '127.0.0.1 $DOMAIN' to /etc/hosts to open it in a browser"
	elif [[ $ip == 127.* || $ip == ::1 ]] || hostname -I 2>/dev/null | tr ' ' '\n' | grep -qx "$ip"; then
		pass "$DOMAIN points to this machine ($ip)"
		# What a browser does: the normal name lookup, no --resolve
		body=$(curl -sk --max-time "$HTTP_TIMEOUT" -L --max-redirs 5 "https://$DOMAIN/" 2>/dev/null)
		if grep -qE 'wp-content|wp-includes' <<<"$body" && ! grep -q 'wp-admin/install.php' <<<"$body"; then
			pass "https://$DOMAIN opens the WordPress site through the normal name lookup, as in a browser"
		else fail "https://$DOMAIN does not open the WordPress site through the normal name lookup"; fi
	else warn "$DOMAIN resolves to $ip, which is not this machine"; fi
	info "the other requests go to 127.0.0.1 with the name $DOMAIN, whatever /etc/hosts says"

	"${CURL[@]}" -o /dev/null "https://$DOMAIN/"
	if [ $? = 7 ]; then fail "nothing answers on port 443"; else
		tls_probe() { timeout "$TLS_TIMEOUT" openssl s_client -connect 127.0.0.1:443 -servername "$DOMAIN" "$@" </dev/null 2>&1; }
		ok12=0 ok13=0
		tls_probe -tls1_2 | grep -q 'New, TLSv1' && ok12=1
		tls_probe -tls1_3 | grep -q 'New, TLSv1' && ok13=1
		if [ $ok12 = 1 ] || [ $ok13 = 1 ]; then
			pass "TLS works: TLSv1.2 $([ $ok12 = 1 ] && echo accepted || echo refused), TLSv1.3 $([ $ok13 = 1 ] && echo accepted || echo refused)"
		else fail "no TLSv1.2 or TLSv1.3 handshake on 443"; fi
		for p in tls1 tls1_1; do
			out=$(tls_probe "-$p" -cipher 'DEFAULT:@SECLEVEL=0')
			if grep -q 'New, TLSv1' <<<"$out"; then fail "port 443 accepts ${p/_/.} (only TLSv1.2 and TLSv1.3 are allowed)"
			elif grep -qiE 'no protocols available|unknown option|Option unknown' <<<"$out"; then skip "this OpenSSL cannot try ${p/_/.}"
			else pass "${p/_/.} is refused"; fi
		done
		cert=$(tls_probe | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p')
		if [ -z "$cert" ]; then fail "no certificate presented"
		else
			names=$(openssl x509 -noout -subject -ext subjectAltName 2>/dev/null <<<"$cert" || openssl x509 -noout -subject <<<"$cert")
			if grep -qF "$DOMAIN" <<<"$names" || grep -qF '*.42.fr' <<<"$names"; then pass "the certificate is for $DOMAIN"
			else warn "the certificate is not for $DOMAIN"; printf '%s\n' "$names" | detail; fi
			openssl x509 -noout -checkend 0 >/dev/null 2>&1 <<<"$cert" || warn "the certificate has expired"
		fi

		out=$("${CURL[@]}" -o /dev/null -w '%{http_code} %{redirect_url}' "https://$DOMAIN/")
		code=${out%% *} loc=${out#* }
		if [[ $code == 3* ]] && [[ $loc != "https://$DOMAIN"* ]]; then
			fail "https://$DOMAIN/ redirects to $loc instead of staying on https://$DOMAIN (check the site URL)"
		fi
		out=$("${CURL[@]}" -L --max-redirs 5 -o "$WORK/home.html" -w '%{http_code} %{url_effective}' "https://$DOMAIN/")
		code=${out%% *} loc=${out#* }
		if [ "$code" = 200 ]; then pass "https://$DOMAIN/ answers 200"; else fail "https://$DOMAIN/ answers $code (ended at $loc)"; fi
		if [[ $loc == *install.php* ]] || grep -q 'wp-admin/install.php' "$WORK/home.html"; then
			fail "the WordPress installation page is shown; WordPress must already be installed"
		elif grep -qE 'wp-content|wp-includes' "$WORK/home.html"; then pass "the WordPress site is shown, not the installer"
		else fail "the page at https://$DOMAIN/ is not a WordPress site"; fi
		grep -qF "https://$DOMAIN" "$WORK/home.html" && pass "the site links to https://$DOMAIN" ||
			warn "the site does not link to https://$DOMAIN (site URL set to another address?)"
		"${CURL[@]}" "https://$DOMAIN/wp-admin/install.php" | grep -qi 'already installed' &&
			pass "wp-admin/install.php says WordPress is already installed" ||
			fail "wp-admin/install.php does not say WordPress is already installed"
		body=$("${CURL[@]}" -w '\n%{http_code}' "https://$DOMAIN/wp-login.php")
		if [ "${body##*$'\n'}" = 200 ] && grep -q 'name="log"' <<<"$body" && ! grep -q '<?php' <<<"$body"; then
			pass "wp-login.php is run by PHP-FPM and shows the login form"
		else fail "wp-login.php does not show the login form (PHP not run through PHP-FPM?)"; fi
		out=$("${CURL[@]}" -o /dev/null -w '%{http_code} %{redirect_url}' "https://$DOMAIN/wp-admin/")
		[[ $out == 302*wp-login.php* ]] && pass "wp-admin/ asks to log in" || warn "wp-admin/ answers '$out', expected a redirect to wp-login.php"
		code=$("${CURL[@]}" -o /dev/null -w '%{http_code}' "https://$DOMAIN/wp-includes/css/dashicons.min.css")
		[ "$code" = 200 ] && pass "NGINX serves static files from the WordPress volume" || warn "a static WordPress file answers $code"

		"${CURL[@]}" -o /dev/null "http://$DOMAIN/"
		rc=$?
		if [ $rc = 7 ] || [ $rc = 28 ]; then pass "port 80 is closed: http://$DOMAIN/ cannot be reached"
		elif docker ps --format '{{.Ports}}' | grep -qE ':80->'; then fail "http://$DOMAIN/ answers on port 80"
		else warn "something outside this project answers on port 80 of this machine"; fi
		"${CURL[@]}" "http://$DOMAIN:443/" | grep -qE 'wp-content|wp-includes' &&
			fail "port 443 also serves the site without TLS" || pass "port 443 does not serve the site without TLS"
	fi
	if [ -n "${CID[$SVC_NGINX]:-}" ] && conf=$(in_c "${CID[$SVC_NGINX]}" nginx -T) && [ -n "$conf" ]; then
		protos=$(grep -E '^[[:space:]]*ssl_protocols' <<<"$conf" | sed -E 's/^[[:space:]]*ssl_protocols//; s/;.*//' | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ')
		if [ -z "$protos" ]; then info "nginx sets no ssl_protocols; its defaults apply (checked by the handshakes above)"
		elif grep -qE 'SSLv|TLSv1( |$)|TLSv1\.1' <<<"$protos"; then fail "nginx ssl_protocols allows old protocols: $protos"
		else pass "nginx ssl_protocols: $protos"; fi
		grep -qE "^[[:space:]]*server_name[^;]*[[:space:]]$DOMAIN([[:space:];]|$)" <<<"$conf" && pass "nginx server_name is $DOMAIN" ||
			warn "nginx has no server_name $DOMAIN"
		grep -qE '^[[:space:]]*listen[[:space:]]+([^;]*:)?80([[:space:];]|$)' <<<"$conf" && warn "nginx listens on port 80 inside the container"
	fi

	# ------------------------------------------------------------ WordPress and MariaDB
	section "WordPress and MariaDB"
	if ! wp_probe; then fail "wp-config.php not found in the WordPress container"; else
		pass "WordPress is installed in $WPROOT"
		mounted=$(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Destination}}{{end}}{{end}}' "$WPC" |
			while read -r d; do [ -n "$d" ] && [[ $WPROOT == "$d" || $WPROOT == "$d"/* ]] && echo "$d"; done)
		[ -n "$mounted" ] && pass "the WordPress files live in the volume mounted on $mounted" ||
			fail "the WordPress files ($WPROOT) are not in a named volume"
		[ -n "$SVC_DB" ] && [ "$DB_HOSTNAME" = "$SVC_DB" -o "$DB_HOSTNAME" = "$(cfg "services.$SVC_DB.container_name")" ] &&
			pass "WordPress reaches the database through the network name $DB_HOSTNAME"
		[ "$DB_USER" = root ] && warn "WordPress connects to the database as root"
		users=$(wp_users)
		if [ -z "$users" ]; then
			fail "could not list the WordPress users (no SQL access with the wp-config.php credentials and no wp-cli)"
		else
			[ -n "$SQL_VIA" ] && pass "the database answers with the credentials of wp-config.php"
			n=$(grep -c . <<<"$users")
			admins=$(awk -F'\t' '$2 == "admin" { print $1 }' <<<"$users")
			others=$(awk -F'\t' '$2 != "admin" { print $1 }' <<<"$users")
			[ "$n" -ge 2 ] && pass "WordPress has $n users" || fail "WordPress has $n user; two are required"
			[ -n "$admins" ] && pass "administrator: $(tr '\n' ' ' <<<"$admins")" || fail "WordPress has no administrator"
			[ -n "$others" ] && pass "other user: $(tr '\n' ' ' <<<"$others")" || fail "WordPress has no user besides the administrator"
			bad=$(grep -iE 'admin' <<<"$admins")
			[ -n "$bad" ] && fail "administrator name contains admin: $(tr '\n' ' ' <<<"$bad")" ||
				{ [ -n "$admins" ] && pass "no administrator name contains admin"; }
		fi
		if [ -n "$SQL_VIA" ]; then
			t=$(sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()")
			[ "${t:-0}" -gt 0 ] && pass "the database is not empty ($t tables)" || fail "the database is empty"
		fi
		if [ -n "$DBC" ]; then
			if docker exec -e MYSQL_PWD= "$DBC" sh -c 'cl=$(command -v mariadb || command -v mysql) || exit 127; "$cl" -u root -h localhost -e "SELECT 1"' >/dev/null 2>&1; then
				warn "MariaDB root logs in without a password inside the container"
			else pass "MariaDB root needs a password"; fi
			# Any unknown name gets in without a password when an anonymous user exists
			anon=$(docker exec -e MYSQL_PWD= "$DBC" sh -c 'cl=$(command -v mariadb || command -v mysql) || exit 127
				"$cl" -u "$1" -h localhost -N -B -e "SELECT CURRENT_USER()"' sh "$NO_SUCH_DB_USER" 2>/dev/null)
			anon=${anon/#@/"''@"}
			[ -n "$anon" ] && warn "MariaDB has an anonymous user ($anon): anyone in the container logs in without a password"
			# What the evaluator types: the client inside the MariaDB container, as
			# the WordPress user. An anonymous ''@'localhost' takes that login first.
			if [ -n "$DB_USER" ] && [ "$DB_USER" != root ]; then
				if sql_try "$DBC" localhost "" "SELECT 1" >/dev/null; then
					pass "$DB_USER logs in from inside the MariaDB container"
				else
					fail "$DB_USER cannot log in from inside the MariaDB container with the password in wp-config.php$([ -n "$anon" ] && printf '; the anonymous user %s takes the login first' "$anon")"
				fi
			fi
		fi
		posts=$("${CURL[@]}" "https://$DOMAIN/wp-json/wp/v2/posts?per_page=20")
		grep -q '"comment_status"' <<<"$posts" || posts=$("${CURL[@]}" "https://$DOMAIN/?rest_route=/wp/v2/posts&per_page=20")
		if grep -q '"comment_status":"open"' <<<"$posts"; then pass "a post accepts comments, so a user can comment"
		elif grep -q '"comment_status"' <<<"$posts"; then warn "no published post accepts comments; the evaluator has to add a comment"
		else skip "could not read the posts through the REST API"; fi
	fi

	# ------------------------------------------------------------ crash
	if [ $NO_CRASH = 0 ]; then
		section "Crash and restart"
		for s in $SERVICES; do
			c=${CID[$s]}
			[ -n "$c" ] || continue
			pol=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$c")
			if [ "$pol" = on-failure ]; then skip "$s restarts on-failure only; a clean exit cannot stand in for a crash"; continue; fi
			[[ $pol == always || $pol == unless-stopped ]] || continue
			t0=$(docker inspect -f '{{.State.StartedAt}}' "$c")
			in_c "$c" sh -c 'kill -TERM 1' >/dev/null
			down=0
			spin "$s: waiting for its main process to stop"
			for i in $(seq 1 "$CRASH_STOP_WAIT"); do
				st=$(docker inspect -f '{{.State.StartedAt}} {{.State.Status}}' "$c")
				if [ "${st% *}" != "$t0" ] || [ "${st#* }" != running ]; then down=1; break; fi
				sleep 1
			done
			spin_stop
			if [ $down = 0 ]; then
				fail "$s: PID 1 ($(in_c "$c" cat /proc/1/comm)) ignores SIGTERM, so docker stop has to kill it"
				continue
			fi
			if wait_healthy "$WAIT_TIMEOUT" && [ "$(docker inspect -f '{{.State.StartedAt}}' "$c")" != "$t0" ]; then
				pass "$s came back by itself after its main process died (restart count $(docker inspect -f '{{.RestartCount}}' "$c"))"
			else
				fail "$s did not come back after its main process died ($WAIT_BAD)"
				dump_service "$s"
			fi
		done
		wait_healthy "$WAIT_TIMEOUT" && site_ok && pass "the site works again after the restarts" || fail "the site does not work after the restarts"
	fi

	# ------------------------------------------------------------ persistence
	if [ $NO_PERSIST = 0 ]; then
		section "Persistence"
		refresh_cids
		wp_probe
		local before after
		MARK="inception-test-$$-$RANDOM"
		# Flagged before writing, so an interrupted write is still cleaned up
		MARK_FILE=1
		in_c "$WPC" sh -c 'printf %s "$1" >"$2"' sh "$MARK" "$WPROOT/.$MARKER" || MARK_FILE=0
		MARK_DB=1
		sql "INSERT INTO \`${TP}options\` (option_name, option_value, autoload) VALUES ('$MARKER', '$MARK', 'no')
			ON DUPLICATE KEY UPDATE option_value = '$MARK'" >/dev/null || MARK_DB=0
		local fmark=$MARK_FILE dmark=$MARK_DB
		before=$(wp_users)
		now; t0=$NOW
		sublog "docker compose stop and down"
		spin "docker compose stop"
		"${DCF[@]}" stop -t "$STOP_GRACE" >>"$SUBLOG" 2>&1
		spin_stop
		now
		info "docker compose stop took $(((NOW - t0) / 100))s"
		for s in $SERVICES; do
			code=$(docker inspect -f '{{.State.ExitCode}}' "${CID[$s]}" 2>/dev/null)
			if [ "$code" = 137 ]; then warn "$s did not stop on SIGTERM and was killed after ${STOP_GRACE}s"
			else pass "$s stopped cleanly on SIGTERM (exit $code)"; fi
		done
		spin "docker compose down"
		"${DCF[@]}" down >>"$SUBLOG" 2>&1
		spin_stop
		info "containers and network removed, volumes kept, like after a reboot"
		if run_make "after stop"; then
			wait_healthy "$WAIT_TIMEOUT" || fail "stack not healthy after the restart: $WAIT_BAD"
			refresh_cids
			wp_probe
			site_ok && pass "the site is up and still installed" || fail "the site is not up, or shows the installer, after the restart"
			if [ $fmark = 1 ]; then
				[ "$(in_c "$WPC" cat "$WPROOT/.$MARKER")" = "$MARK" ] &&
					pass "a file written to the WordPress volume survived" || fail "a file written to the WordPress volume was lost"
				for d in "${DATA_DIRS[@]}"; do
					[ -f "$d/.$MARKER" ] && pass "the same file is in $d on the host"
				done
			else skip "could not write a file to the WordPress volume"; fi
			if [ $dmark = 1 ]; then
				[ "$(sql "SELECT option_value FROM \`${TP}options\` WHERE option_name = '$MARKER'")" = "$MARK" ] &&
					pass "a row written to the database survived" || fail "a row written to the database was lost"
			else skip "could not write to the database"; fi
			remove_markers
			after=$(wp_users)
			[ -n "$before" ] && [ "$before" = "$after" ] && pass "the same WordPress users exist after the restart" ||
				fail "the WordPress users changed across the restart"
		fi
	fi

	# ------------------------------------------------------------ make again
	section "Second make"
	if run_make "while running"; then
		wait_healthy "$WAIT_TIMEOUT" && site_ok && pass "the site still works after running make again" ||
			fail "the site does not work after running make again ($WAIT_BAD)"
	fi

	if [ $DOWN = 1 ]; then
		sublog "docker compose down (--down)"
		"${DCF[@]}" down >>"$SUBLOG" 2>&1 && info "stack stopped (--down)"
	else
		info "stack left running"
	fi
}

if [ -n "$SKIP_RUNTIME" ]; then
	section "Runtime"
	skip "runtime checks skipped: $SKIP_RUNTIME"
else
	runtime
fi

# ================================================================ manual checks

# On the evaluation sheet but not checkable by a script. Not counted below.
section "Manual checks"
WP_ADMIN=$(tr '\n' ' ' <<<"${admins:-}" | sed 's/ *$//')
WP_OTHER=$(tr '\n' ' ' <<<"${others:-}" | sed 's/ *$//')
n=0
manual() { n=$((n + 1)); printf '  [ ] %2d. %s\n' "$n" "$1"; }
manual "The project runs inside a virtual machine."
manual "The evaluator runs the evaluation sheet's cleanup command before make, to show the project builds from nothing; this script's build may have reused base images and cached layers it leaves in place."
manual "Open https://$DOMAIN in a browser and check the site looks right (a certificate warning is fine); this script only fetches it with curl."
manual "Log in at https://$DOMAIN/wp-admin as the administrator${WP_ADMIN:+ ($WP_ADMIN)} and as the other user${WP_OTHER:+ ($WP_OTHER)}."
manual "As a non-administrator user, add a comment to a post and check it appears."
manual "As the administrator, edit a page and check the change shows on the website."
manual "Reboot the virtual machine, run make, and check the site, the users, the comment and the page edit are all still there (this script only stops and restarts the containers)."
manual "Make a change the evaluator asks for, for example a port in the compose file, rebuild, and check everything still works."
manual "Explain how Docker and Docker Compose work, an image used with and without Compose, Docker versus virtual machines, the folder structure, the Docker network, and how to log in to the database."
manual "Read README.md, USER_DOC.md and DEV_DOC.md in full; this script only looks for keywords in them."

# ================================================================ summary

section "Summary"
printf '  %s%d passed%s, %s%d failed%s, %s%d warnings%s, %d skipped\n' \
	"$C_G" "$NPASS" "$C_0" "$C_R" "$NFAIL" "$C_0" "$C_Y" "$NWARN" "$C_0" "$NSKIP"
if [ $NFAIL -gt 0 ]; then
	printf '\n  %sFailures%s\n' "$C_R" "$C_0"
	printf '   - %s\n' "${FAILS[@]}"
fi
if [ $NWARN -gt 0 ]; then
	printf '\n  %sWarnings%s\n' "$C_Y" "$C_0"
	printf '   - %s\n' "${WARNS[@]}"
fi
if [ $NSKIP -gt 0 ]; then
	printf '\n  %sSkipped%s\n' "$C_D" "$C_0"
	printf '   - %s\n' "${SKIPS[@]}"
fi
printf '\n  log: %s\n' "$LOG"
[ $NFAIL = 0 ]