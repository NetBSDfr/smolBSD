#!/bin/sh

flag=$1
if [ "$flag" = "-o" ]; then
	outfile=$2
	fullurl=$3
else
	fullurl=$2
fi

# curl where it exists, base ftp(1) where it does not (the NetBSD
# builder VM ships neither curl nor fetch): NetBSD's ftp takes the
# same "-o file url" download interface, and a 404 body is an HTML
# error page that looks_like_error_page rejects anyway
if command -v curl >/dev/null 2>&1; then
	get() { curl ${CURL_FLAGS} -L -s -o "$2" "$1"; }
	get_fail() { curl ${CURL_FLAGS} -L -sf -o "$2" "$1"; }
else
	get() { ftp -o "$2" "$1" >/dev/null 2>&1; }
	get_fail() { ftp -o "$2" "$1" >/dev/null 2>&1; }
fi

# all -o payloads are binary (sets/pkgs: xz or gzip; kernels: raw ELF
# or ARMd images; icons: PNG) and never start with markup. CDN/S3 error
# pages always start with '<' (<html>, <!DOCTYPE, <?xml) or '{' (JSON),
# so reject exactly those instead of allow-listing archive magics
# (an allow-list wrongly rejected the raw kernel, CI 2026-12-01)
looks_like_error_page()
{
	first=$(od -An -v -N64 -tx1 "$1" 2>/dev/null \
		| tr -d ' \n' | sed -n 's/^\(..\).*/\1/p')
	case $first in
	3c|7b) return 0 ;;
	*) return 1 ;;
	esac
}

# -f makes HTTP errors fail the fetch, not write the error page into the
# output file; downloads land in a .tmp.$$ file that only mv publishes on
# success, so a failed fetch never leaves a partial, stale or error-page
# file behind. one retry rides out a transient mirror flap
fetch_to()
{
	i=1
	while [ $i -le 2 ]; do
		if get_fail "$1" "$2.tmp.$$"; then
			if ! looks_like_error_page "$2.tmp.$$"; then
				mv -f "$2.tmp.$$" "$2"
				return 0
			fi
			echo "fetch ${i}/2: error page for $2 from $1, head:" >&2
			od -c -v -N128 "$2.tmp.$$" >&2
		fi
		i=$((i + 1))
		[ $i -le 2 ] && sleep 5
	done
	rm -f "$2.tmp.$$"
	return 1
}

case $fullurl in
*\**)
	dldir=${outfile%/*} # pkgs/amd64/pkgin.tgz
	[ "$dldir" = "$outfile" ] && dldir=. # plain filename, no directory
	fetchurl=${fullurl%/*}
	match=${fullurl##*/}
	match=${match%\*}
	dirlist="${TMPDIR:-/tmp}/fetch-list.$$"
	# trailing slash: make the server list directly, no redirect for
	# ftp to (not) follow
	get "${fetchurl%/}/" "$dirlist"
	# match the literal prefix then a real archive suffix: the old
	# pattern forced a '-' after the prefix, so "nitro-*" searched
	# for "nitro--" and matched nothing - and a zero-iteration
	# while loop exited 0, hiding the miss. first match only, in
	# listing order, as before
	f=$(grep -oE "\"${match}[^\"]*\.(tgz|gz|xz)" "$dirlist" | sed -n '1p')
	rm -f "$dirlist"
	if [ -z "$f" ]; then
		echo "fetch: no match for $fullurl" 1>&2
		exit 1
	fi
	f=${f#\"}
	# mimic NetBSD's ftp parameters
	destfile=${f%-*}.${f##*.}
	if [ "$flag" = "-o" ]; then
		fetch_to "${fetchurl}/${f}" "${dldir}/${destfile}"
		exit $?
	fi
	curl ${CURL_FLAGS} -L -sf -I "${fetchurl}/${f}"
	;;
*)
	if [ "$flag" = "-o" ]; then
		fetch_to "$fullurl" "$outfile"
		exit $?
	fi
	curl ${CURL_FLAGS} -L -sf -I $fullurl
	;;
esac
