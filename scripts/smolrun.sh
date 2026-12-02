#!/bin/sh
# smolrun.sh - run a command inside a smolrun microVM and print only
# the command's output (stdout and stderr, boot chatter stripped, exit
# code propagated). The current directory is shared as /mnt inside the
# VM.
#
#	smolrun.sh ls                  # ls of $PWD, executed in the VM
#	smolrun.sh ls /                # absolute args are HOST paths: the
#	                               # share becomes their common
#	                               # ancestor with $PWD, mapped under
#	                               # /mnt (this one shares host /)
#					smolrun.sh ps axuwww           # runs in the guest: guest ps output
#					smolrun.sh -t top              # interactive/TUI mode: terminal
#								       # passthrough (no capture, no exit
#								       # code, host TERM forwarded)
#
# -t runs terminal mode: the terminal is passed through, no capture,
# no exit code. It is REQUIRED for anything interactive (vi, top,
# maki, ...) and never chosen automatically.
#
# -x "args" is the escape hatch: extra flags handed verbatim to
# startnb.sh, word-split as written (e.g. -x "-c 2 -m 1024"). They
# come before the wrapper's own -i/-w/-n/-e, so those essentials
# always win. -t here means TUI, not startnb's serial port (put that
# inside -x).
#
# Limitations (fw_cfg transport / first draft):
#	- no argument may contain a comma (startnb.sh -e separator)
#	- no argument may contain a newline
#	- capture mode: the command has no stdin and no tty; interactive
#	  programs (vi, top, maki...) hang there and need -t
#	- launch size is taken from the host terminal in TUI mode (the
#	  guest console has none); resizing the window mid-run is not
#	  propagated
#	- image must be the canonical images/<svc>-<arch>.img under the
#	  project root (startnb derives the root= label from that path)
# Environment: SMOLRUN_HOME (project root), SMOLRUN_IMG (image path)

PROG=${0##*/}

usage() {
	printf 'usage: %s [-t] [-x "startnb flags"] command [args...]\n' "$PROG" 1>&2
	printf '\t-t         terminal mode: pass the terminal through (required\n' 1>&2
	printf '\t           for interactive programs: vi, top, maki...)\n' 1>&2
	printf '\t-x "..."   extra startnb.sh flags, e.g. -x "-c 2 -m 1024"\n' 1>&2
}

# locate the project root: from the script location, then walking up
# from $PWD; SMOLRUN_HOME overrides both
find_root() {
	root=${0%/*}
	[ "$root" = "$0" ] && root=.
	root=$(cd "$root/.." 2>/dev/null && pwd)
	if [ ! -f "$root/startnb.sh" ]; then
		root=$PWD
		while [ ! -f "$root/startnb.sh" ]
		do
			[ "$root" = / ] && return 1
			root=${root%/*}
			[ -n "$root" ] || root=/
		done
	fi
	printf '%s' "$root"
}

die() {
	printf '%s: %s\n' "$PROG" "$1" 1>&2
	exit 1
}

# quote one argument for the guest eval (single quotes; inner ones
# become '\'')
q() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# escape the whole guest command for startnb.sh's eval layer: the -e
# value must survive that eval as a single word (it is wrapped in
# double quotes by the caller), so shell-active characters get
# backslashes there; the guest's own single quotes pass through
# untouched
esc_outer() {
	printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/\\$/g' -e 's/`/\\`/g'
}

# map an absolute host path (or $PWD) under the share to its /mnt
# path inside the guest
mapp() {
	rel=${1#"$SHARE"}
	case $rel in
	"") printf '/mnt';;
	/*) printf '/mnt%s' "$rel";;
	*)  printf '/mnt/%s' "$rel";;
	esac
}

# longest common path ancestor of two absolute paths
lcp() {
	a=$1
	b=$2
	while :
	do
		case $a in
		"$b"/*|"$b") printf '%s' "$b"; return 0;;
		esac
		case $b in
		/*)
			b=${b%/*}
			[ -n "$b" ] || { printf '/'; return 0; }
			;;
		*) printf '/'; return 0;;
		esac
	done
}

tui=
pass=
while [ $# -gt 0 ]
do
	case $1 in
	-t) tui=y; shift;;
	-h | --help) usage; exit 0;;
	-x)
		# escape hatch: raw startnb.sh flags, word-split at use
		[ $# -lt 2 ] && die "-x needs an argument (e.g. -x \"-c 2 -m 1024\")"
		pass="$pass $2"
		shift 2;;
	--) shift; break;;
	-*) die "unknown option $1 (see --help)";;
	*)
		break;;
	esac
done
[ $# -eq 0 ] && { usage; exit 1; }

# reject what the -e transport cannot carry
for a in "$@"; do
	case $a in
	*,*) die "arguments cannot contain commas (fw_cfg separator)";;
	*"
"*) die "arguments cannot contain newlines";;
	esac
done

ROOT=${SMOLRUN_HOME:-$(find_root)} || die "cannot find smolBSD tree (set SMOLRUN_HOME)"
IMG=${SMOLRUN_IMG:-$ROOT/images/smolrun-amd64.img}
[ -f "$IMG" ] || die "no image $IMG (bmake SERVICE=smolrun build)"

# share: $PWD, widened to the common ancestor of every absolute host
# path argument
SHARE=$PWD
for a in "$@"; do
	case $a in
	/*) SHARE=$(lcp "$SHARE" "$(dirname "$a")");;
	esac
done

# build the guest command: cd to the mapped $PWD, then the mapped args
# (absolute host paths rewritten under /mnt)
cmd="cd $(q "$(mapp "$PWD")") &&"
for a in "$@"; do
	case $a in
	/*) cmd="$cmd $(q "$(mapp "$a")")";;
	*)  cmd="$cmd $(q "$a")";;
	esac
done

cd "$ROOT" || die "cannot cd $ROOT"
# startnb derives the service name (pidfile, root= label) from the
# image path: it must stay the canonical relative images/<svc>-<arch>.img
IMGR=${IMG#"$ROOT/"}
# user's command is now in $cmd; reuse "$@" for the -x passthrough
# string, word-split exactly as the user wrote it (embedded quotes
# honoured, shell metacharacters live)
eval "set -- $pass"
svc=${IMG##*/}
svc=${svc%%-*}
pidfile="$ROOT/qemu-$svc.pid"
# wrapped in double quotes so startnb's eval keeps it one word
CMD_ESC=$(esc_outer "$cmd")

if [ -n "$tui" ]; then
	# terminal passthrough: stdin/stdout/stderr stay on the user's
	# terminal, QEMU puts it in raw mode, the guest command gets a
	# real tty. TERM travels through fw_cfg (the guest rc exports it).
	# The guest console starts at size 0x0 and TUIs like maki render
	# invisibly against it: forward our own window size too.
	sz=$(stty size 2>/dev/null)
	rows=${sz% *}
	cols=${sz##* }
	case $rows in ''|*[!0-9]*) rows=24;; esac
	case $cols in ''|*[!0-9]*) cols=80;; esac
	exec ./startnb.sh "$@" -i "$IMGR" -w "$SHARE" -n 1 \
		-e "CMD=\"$CMD_ESC\",SMOLRUNTERM=${TERM:-xterm},SMOLRUNROWS=$rows,SMOLRUNCOLS=$cols"
fi

out=$(mktemp "${TMPDIR:-/tmp}/smolrun.XXXXXX") || die "mktemp failed"
trap 'rm -f "$out"' EXIT
trap 'kill "$(cat "$pidfile" 2>/dev/null)" 2>/dev/null; exit 130' INT TERM

./startnb.sh "$@" -i "$IMGR" -w "$SHARE" -n 1 \
	-e "CMD=\"$CMD_ESC\",SMOLRUNMARK=1,SMOLRUNTERM=${TERM:-xterm}" \
	</dev/null >"$out" 2>&1

# extract exactly the marked output; the guest rc's END marker carries
# the command exit code. The 9p multidevs warning is QEMU's own noise
# (async stderr can land inside the marker window).
sed -e 's/\r$//' "$out" \
	| grep -v 'qemu-system-x86_64: warning:' \
	| awk '/SMOLRUN-OUTPUT-START/{f=1;next} f&&/SMOLRUN-OUTPUT-END-/{exit} f'
grc=$(grep -o 'SMOLRUN-OUTPUT-END-[0-9][0-9]*' "$out" | tail -1 \
	| sed 's/.*-//')
[ -n "$grc" ] || {
	printf '%s: no output from the VM (image boot failed?) tail of the run:\n' "$PROG" 1>&2
	tail -5 "$out" 1>&2
	exit 1
}
exit "$grc"
