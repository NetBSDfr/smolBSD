#!/bin/sh

set -e

progname=${0##*/}

usage()
{
	cat 1>&2 << _USAGE_
Usage: $progname [-s service] [-m megabytes] [-i image] [-x set]
       [-k kernel] [-o] [-c URL] [-b]

	Create a root image
	-s service	service name, default "rescue"
	-r rootdir	hand crafted root directory to use
	-m megabytes	image size in megabytes, default 10
	-i image	image name, default rescue-[arch].img
	-x sets		list of NetBSD sets, default rescue.tgz
	-k kernel	kernel to copy in the image
	-c URL		URL to a script to execute as finalizer
	-o		read-only root filesystem
	-b		make image BIOS bootable
_USAGE_
	exit 1
}

options="s:m:i:r:x:k:c:boh"

[ -f tmp/build* ] && . tmp/build*

. service/common/vars
. service/common/funcs
. service/common/choupi

while getopts "$options" opt
do
	case $opt in
	s) svc="$OPTARG";;
	m) megs="$OPTARG";;
	i) img="$OPTARG";;
	r) rootdir="$OPTARG";;
	x) sets="$OPTARG";;
	k) kernel="$OPTARG";;
	c) curlsh="$OPTARG";;
	b) biosboot=y;;
	o) rofs=y;;
	h) usage;;
	*) usage;;
	esac
done

export ARCH PKGVERS PKGSITE

arch=${ARCH:-"amd64"}

svc=${svc:-"rescue"}
megs=${megs:-"20"}
img=${img:-"rescue-${arch}.img"}
sets=${sets:-"rescue.tar.xz"}
rootdir=${rootdir:-}
kernel=${kernel:-}
curlsh=${curlsh:-}
rofs=${rofs:-}
ADDSETS=${ADDSETS:-}
ADDPKGS=${ADDPKGS:-}
SVCIMG=${SVCIMG:-}

OS=$(uname -s)
TAR=tar
FETCH=$(pwd)/scripts/fetch.sh

is_netbsd=
is_buildimg=
is_linux=
is_darwin=
is_openbsd=
is_freebsd=
is_unknown=

case $OS in
NetBSD|smolBSD)
	is_netbsd=1
	;;
Linux)
	is_linux=1
	# avoid sets and pkgs untar warnings
	TAR=bsdtar
	;;
# those 2 will be ported at some point
OpenBSD)
	is_openbsd=1
	echo "${ERROR} unsupported for now"
	exit 1
	;;
FreeBSD)
	is_freebsd=1
	;;
*)
	echo "${ERROR} unsupported for now"
	exit 1
esac

[ -f "/BUILDIMG" ] && is_buildimg=1

for tool in $TAR # add more if needed
do
	if ! command -v $tool >/dev/null; then
		echo "$tool missing"
		exit 1
	fi
done

export TAR FETCH

if [ -z "$is_netbsd" ]; then
	if [ -n "$MINIMIZE" ] || [ -f "service/${svc}/NETBSD_ONLY" ]; then
		printf "\nThis image must be built on NetBSD!\n"
		printf "Use the image builder instead: make SERVICE=$svc build\n"
		exit 1
	fi
# we're on native NetBSD, disk scan only on build image
elif [ -n "$is_buildimg" ]; then
	disks="$(sysctl -n hw.disknames)"
	# A secondary disk was passed, record disk that has no wedges
	# $imgdev is the image device passed as second disk
	if [ "$(echo \"$disks\"|wc -w)" -gt 2 ]; then
		for disk in $disks
		do
			dkctl $disk listwedges 2>&1 | grep -q 'no wedges' && \
				imgdev="${disk}"
		done
	fi
fi

[ -n "$is_linux" ] && u=M || u=m

# inherit from another image
if [ -n "$FROMIMG" ]; then
	echo "${ARROW} using ${FROMIMG} as base image"
	[ -z "$imgdev" ] && cp images/${FROMIMG} ${img} || \
		dd if=images/${FROMIMG} of="${imgdev}" bs=1${u}
else
	# only create image if secondary was not passed
	[ -z "$imgdev" ] && \
		dd if=/dev/zero of=./${img} bs=1${u} count=${megs}
fi

# are we building the builder or a service (secondary drive passed as param)
[ -z "$imgdev" ] && mnt=$(pwd)/mnt || mnt=${DRIVE2}

wedgename="${svc}root"
ffsmountopts="noatime"

if [ -n "$is_linux" ]; then
	# no other image than builder image are ext2, don't check for FROMIMG
	sgdisk --zap-all ${img} || true
	# atribute 59 is "bootme" from /usr/include/sys/disklabel_gpt.h
	sgdisk --new=1:0:0 --typecode=1:8300 --change-name=1:"$wedgename" \
		--attributes=1:set:59 ${img}
	# GitHub actions can't create loopXpY, use an offset
	offset=$(sgdisk -i 1 ${img} | awk '/First sector/ {print $3}')
	vnd=$(losetup -f --show -o $((offset * 512)) ${img})
	mke2fs -O none ${vnd}
	mount ${vnd} $mnt
	mountfs="ext2fs"
elif [ -n "$is_freebsd" ]; then
	[ -z "$imgdev" ] && imgdev="$(mdconfig -a -f $img)"
	mountfs="ffs"

	if [ -z "$FROMIMG" ]; then
		gpart create -s gpt ${imgdev}
		gpart add -a 512k -l "$wedgename" -t freebsd-ufs ${imgdev}
		mountdev="${imgdev}p1"
		newfs -o time -O1 -m0 /dev/${mountdev}
	else
		mountdev="${imgdev}p1"
	fi

	mount -o ${ffsmountopts} /dev/${mountdev} $mnt
else # NetBSD
	if [ -z "$imgdev" ]; then # no secondary disk, create a vnd
		imgdev=$(vndconfig -l|grep -m1 'not'|cut -f1 -d:)
		vndconfig $imgdev $img
		vnd=$imgdev # for later detach
	fi
	mountfs="ffs"

	getwedge()
	{
		mountdev=$(dkctl ${1} listwedges|sed -n "s/\(dk.*\):\ ${wedgename}.*/\1/p")
		if [ -z "$mountdev" ]; then
			echo "${ERROR} no wedge, exiting"
			exit 1
		fi
		echo "$mountdev"
	}

	if [ -z "$FROMIMG" ]; then
		gpt create ${imgdev}
		gpt add -a 512k -l "$wedgename" -t ${mountfs} ${imgdev}
		gpt set -a bootme -i 1 ${imgdev}
	fi
	mountdev=$(getwedge ${imgdev})
	# startblk: the partition offset, needed to compute the final image
	# size when minimizing; blkcnt only matters for the newfs below
	eval $(gpt show ${imgdev}|awk '/NetBSD/ {print "startblk="$1; print "blkcnt="$2}')
	if [ -z "$FROMIMG" ]; then
		newfs -O1 -m0 /dev/${mountdev}
	fi
	# WAPBL: for normal images the journal is created by the kernel at
	# this mount and survives (nothing resizes afterwards). With
	# MINIMIZE we must NOT have a journal before resize_ffs (a journal
	# is bound to its geometry and tunefs -l 0 leaves superblock
	# residue that corrupts later re-creation); one is created at the
	# final size in the shrink block below, so the image boots
	# journaled exactly like a normal one (see SKILL.md §20.1)
	if [ -z "$MINIMIZE" ]; then
		ffsmountopts="${ffsmountopts},log"
	fi

	mount -o ${ffsmountopts} /dev/${mountdev} $mnt
fi

[ -f "service/${svc}/sailor.conf" ] && use_sailor=1
# additional packages
for pkg in ${ADDPKGS}; do
	# case 1, artefacts created by the builder service
	# minimization of the image via sailor is requested
	# we need packages cleanly installed via pkgin
	if [ -f /tmp/usrpkg.tgz ] && [ -n "$use_sailor" ]; then
		echo "${ARROW} unpacking minimal env for sailor"
		# needed to re-create packages with pkg_tarup
		tar xfp /tmp/usrpkg.tgz -C /
		pkgin -y in $ADDPKGS
		# exit the loop, packages have been installed cleanly
		break
	fi
	# case 2, no need for recorded, cleanly installed packages
	# simply untar them to LOCALBASE
	pkg="pkgs/${arch}/${pkg}.tgz"
	[ ! -f ${pkg} ] && continue
	eval $($TAR xfp $pkg -O +BUILD_INFO|grep ^LOCALBASE)
	echo -n "extracting $pkg to ${LOCALBASE}.. "
	mkdir -p ${mnt}/${LOCALBASE}
	$TAR xfp ${pkg} --exclude='+*' -C ${mnt}/${LOCALBASE} || exit 1
	echo done
done
# minimization of the image via sailor is requested
if [ -n "$MINIMIZE" ] && [ -n "$use_sailor" ] && \
	[ -d /var/db/pkgin ]; then
	echo "${ARROW} minimize image"
	rm -rf ${mnt}/var/db/pkg*
	cd ${BASEPATH}/sailor
	export TERM=vt220
	PKG_RCD_SCRIPTS=YES ./sailor.sh build /service/${svc}/sailor.conf
	cd ..
# root fs is hand made
elif [ -n "$rootdir" ]; then
	$TAR cfp - -C "$rootdir" . | $TAR xfp - -C ${mnt}
# use sets and customizations in services/
else
	for s in ${sets} ${ADDSETS}
	do
		partial=
		# we want to extract only part of the archive
		if [ "$s" != "${s%:*}" ]; then
			partial=".${s#*:}"
			s=${s%:*}
		fi
		# don't prepend sets path if this is a full path
		case $s in */*) ;; *) s="sets/${arch}/${s}" ;; esac
		echo -n "extracting ${s}.. "
		$TAR xfp ${s} -C ${mnt}/ ${partial} || exit 1
		echo done
	done

fi

# $rootdir can be relative, don't cd mnt yet
for d in sbin bin dev etc/include tmp var/shm
do
	mkdir -p ${mnt}/$d
done
# minimal rootfs sets ship neither; and this script always bakes tmpfs
# mount lines for /tmp and /var/shm — it must guarantee their mount points,
# or mount -a fails with error 2 / realpath errors
chmod 1777 ${mnt}/tmp ${mnt}/var/shm

[ -n "$rofs" ] && mountopt="ro" || mountopt="rw"
if [ "$mountfs" = "ffs" ]; then
	mountopt="${mountopt},${ffsmountopts}"
fi
echo "NAME=${wedgename} / $mountfs $mountopt 1 1" > ${mnt}/etc/fstab
# NetBSD's shm_open(3) is /var/shm tmpfs backed: without this mount, POSIX
# shared memory fails with ENOTSUP (webkit spams "Failed to create shared
# memory: Not supported" and renders blank pages).
echo "tmpfs /var/shm tmpfs rw 0 0" >> ${mnt}/etc/fstab

rsynclite service/${svc}/etc/ ${mnt}/etc/
rsynclite service/common/ ${mnt}/etc/include/
[ -d service/${svc}/packages ]  && \
	rsynclite service/${svc}/packages ${mnt}/

[ -n "$kernel" ] && cp -f $kernel ${mnt}/netbsd

# enter the mounted image root
cd $mnt

if [ "$svc" = "rescue" ]; then
	for b in init mount_ext2fs
	do
		ln -s /rescue/$b sbin/
	done
	ln -s /rescue/sh bin/
fi

# warning, postinst operations are done on the builder

[ -d ../service/${svc}/postinst ] && \
    for x in $(set +f; ls ../service/${svc}/postinst/*.sh)
	do
		# if SVCIMG variable exists, only process its script
		if [ -n "$SVCIMG" ]; then
			[ "${x##*/}" != "${SVCIMG}.sh" ] && continue
			echo "SVCIMG=$SVCIMG" > etc/svc
		fi
		echo "executing $x"
		[ -f $x ] && sh $x
	done

# init tmpfs-es /dev at every boot and basicrc restores it from
# /etc/MAKEDEV*, so EVERY image must carry the backup regardless of the
# build OS. The old NetBSD-only skip assumed sailor (which ships MAKEDEV
# itself); plain non-sailor NetBSD-built images (nbakery, task #132da9d6e)
# booted to an empty /dev and died silently. Guarded: sets without
# dev/MAKEDEV (rescue) must not trip set -e.
[ -f dev/MAKEDEV ] && cp dev/MAKEDEV* etc/
# we don't need to hack our way around MAKEDEV on NetBSD / builder
if [ -z "$is_netbsd" ]; then
	# unionfs with ext2 leads to i/o error
	# Linux and FreeBSD have different behaviors with -i
	sed 's/-o union//g' dev/MAKEDEV >/tmp/MAKEDEV.tmp && \
		mv /tmp/MAKEDEV.tmp dev/MAKEDEV && chmod +x dev/MAKEDEV
fi
# record wanted pkgsrc version
echo "PKGVERS=$PKGVERS" > etc/pkgvers

# proceed with caution
[ -n "$curlsh" ] && curl -sSL "$CURLSH" | /bin/sh

[ -n "$MINIMIZE" ] && \
	rm -rf var/db/pkgin # wipe pkgin cache and db

# QEMU fw_cfg mountpoint
mkdir -p var/qemufwcfg

if [ -n "$biosboot" ]; then
	cp /usr/mdec/boot ${mnt}
	cat >${mnt}/boot.cfg<<EOF
timeout=0
consdev=${BIOSCONSOLE}
EOF
fi

disksize=$(du -s ${mnt}|cut -f1)
cd .. # get out mountpoint
umount $mnt
sync; sync

if [ -n "$MINIMIZE" ]; then
	addspace=$(( ${MINIMIZE#*+} * 2048 ))
	[ $addspace -eq 0 ] && addspace=$((disksize / 10))
	disksize=$((disksize + addspace)) # give 10% MB more
	echo "${ARROW} resizing image to $((disksize / 2048))MB"
	# no journal exists on this fs (the build mount skipped log, see
	# above), so the resize is safe
	resize_ffs -y -s ${disksize} /dev/${mountdev}
	fsck_ffs -f -y /dev/${mountdev} >/dev/null
	# the fresh journal is created at the very end, after the GPT is
	# final: kernel wapbl placement is computed from the DEVICE size
	# and a stale wedge yields an out-of-filesystem journal (boot
	# panic in wapbl_write_commit; see SKILL.md §20.1)
	# shrink the partition itself to the new filesystem size (same
	# 512-byte block units); without this the host-side GPT repair
	# below refuses to write ('partition is too big for the disk')
	gpt resize -i 1 -s ${disksize} ${imgdev}
	if [ -n "$startblk" ]; then
		# reload the wedge so the kernel sees the final geometry,
		# then create the journal at its true size: the first mount
		# with -o log lays it out, the clean umount flushes it and
		# leaves the fs clean — the image then boots journaled
		# exactly like a non-minimized one
		dkctl ${imgdev} delwedge ${mountdev}
		dkctl ${imgdev} addwedge ${wedgename} ${startblk} ${disksize} ffs
		mountdev=$(getwedge ${imgdev})
		mount -o ${ffsmountopts},log /dev/${mountdev} $mnt
		umount $mnt
		# a journal mount/umount pair with no writes in between leaves
		# the superblock in state 0x02, which the kernel refuses to
		# attach WAPBL to at boot ('fs_clean=0'); a final full fsck
		# leaves the proper 0x01 (same state as a normal build)
		fsck_ffs -f -y /dev/${mountdev} >/dev/null
	fi
	# final image size: GPT start offset + filesystem + 33 sectors for
	# the backup GPT (32 entries + header), which the host-side
	# 'qemu-img resize --shrink' must not cut away; sgdisk -e then
	# relocates it to the new end (Makefile)
	if [ -z "$startblk" ]; then
		echo "${WARN} no startblk, final size keeps old (invalid GPT) behavior"
		echo "$((disksize * 512))" > ${BASEPATH}/tmp/${img##*/}.size
	else
		echo "$(((startblk + disksize + 33) * 512))" > ${BASEPATH}/tmp/${img##*/}.size
	fi
	# the host kills the builder VM as soon as the lock file is gone;
	# without this final sync the last superblock writes (clean flag,
	# journal) never reach the image and the kernel then refuses
	# WAPBL at boot (fs_clean=0)
	sync; sync
fi

[ -n "$is_freebsd" ] && [ -n "$imgdev" ] && mdconfig -d -u ${imgdev#md}
[ -n "$is_linux" ] && losetup -d $vnd
if [ -n "$is_netbsd" ]; then
	if [ -n "$biosboot" ]; then
		gpt biosboot -i 1 ${imgdev}
		installboot -v /dev/r${mountdev} /usr/mdec/bootxx_ffsv1
	fi

	[ -n "$vnd" ] && vndconfig -u $vnd
fi

exit 0
