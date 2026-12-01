#!/bin/sh

flag=$1
if [ "$flag" = "-o" ]; then
	outfile=$2
	fullurl=$3
else
	fullurl=$2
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
		if curl ${CURL_FLAGS} -L -sf -o "$2.tmp.$$" "$1"; then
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
	fetchurl=${fullurl%/*}
	matchfile=${fullurl##*/}
	matchfile=${matchfile%\*}
	curl ${CURL_FLAGS} -L -s "$fetchurl" | grep -oE "\"${matchfile}-[^\"]*(xz|gz)" | \
		while read f; do
			f=${f#\"}
			# mimic NetBSD's ftp parameters
			destfile=${f%-*}.${f##*.}
			if [ "$flag" = "-o" ]; then
				fetch_to "${fetchurl}/${f}" "${dldir}/${destfile}"
				exit $?
			fi
			curl ${CURL_FLAGS} -L -sf -I ${fetchurl}/${f}
			exit $?
		done
	;;
*)
	if [ "$flag" = "-o" ]; then
		fetch_to "$fullurl" "$outfile"
		exit $?
	fi
	curl ${CURL_FLAGS} -L -sf -I $fullurl
	;;
esac
