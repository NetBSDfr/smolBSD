# v0.6.0

ARCH!=		ARCH=${ARCH} scripts/uname.sh -m
MACHINE!=	scripts/uname.sh -p
OS!=		uname -s
SETSEXT?=	tar.xz
KDIST?=	https://smolbsd.org/assets
KERNEL?=		smolbsd

.if ${ARCH} == "evbarm-aarch64"
LIVEIMGGZ=	https://nycdn.netbsd.org/pub/NetBSD-daily/HEAD/latest/evbarm-aarch64/binary/gzimg/arm64.img.gz
.elif ${ARCH} == "i386"
SETSEXT=	tgz
.else
LIVEIMGGZ=	https://nycdn.netbsd.org/pub/NetBSD-daily/HEAD/latest/images/NetBSD-11.99.5-amd64-live.img.gz
.endif

.-include "service/${SERVICE}/options.mk"
.-include "service/${SERVICE}/own.mk"

VERS?=		11
PKGVERS?=	11.0
# for an obscure reason, packages path use uname -p...
DIST?=		https://pkg.smolbsd.org/pub/NetBSD-daily/netbsd-${VERS}/latest/${ARCH}/binary
# BIOS boot kernels come from the official daily tree: binary/kernel/ is
# not part of the pkg.smolbsd.org mirror (packages + binary/sets only)
DISTKERNEL?=	https://nycdn.netbsd.org/pub/NetBSD-daily/netbsd-${VERS}/latest/${ARCH}/binary/kernel
PKGSITE?=	https://pkg.smolbsd.org/pub/pkgsrc/packages/NetBSD/${MACHINE}/${PKGVERS}/All
WHOAMI!=	whoami
HOSTUID!=	id -u
USER!= 		id -un
GROUP!= 	id -gn
BUILDIMG=	build-${ARCH}.img
BUILDIMGSIG=	images/${BUILDIMG}.xz.sha256
BUILDIMGPATH=	images/${BUILDIMG}
BUILDIMGURL=	https://github.com/NetBSDfr/smolBSD/releases/download/latest/${BUILDIMG}
BUILDCPUS?=	2
BUILDMEM?=	1024
# used to set console in boot.cfg for BIOS boot
BIOSCONSOLE?=	com0

SERVICE?=	${.TARGET}
# guest root filesystem will be read-only
.if defined(MOUNTRO) && ${MOUNTRO} == "y"
EXTRAS+=	-o
.endif
# enable BIOS boot
.if defined(BIOSBOOT) && ${BIOSBOOT} == "y"
BIOSKERNEL?=	netbsd-GENERIC
EXTRAS+=	-b -k kernels/${BIOSKERNEL}.SMOL
.endif

SETSDIR=	sets/${ARCH}
PKGSDIR=	pkgs/${ARCH}
KERNELDIR=	kernels/${ARCH}

LIVEIMG=	images/NetBSD-${ARCH}-live.img

# sets to fetch, defaults to base
SETS?=		base.${SETSEXT} etc.${SETSEXT} smolset.tar.xz

# kernels to fetch: the default one, plus the SMOLX kernel (virtiodrm +
# LinuxKPI, required to boot xbase-based images with startnb.sh -X)
# whenever the xbase set is installed
KERNELS?=	${KERNEL}
.if !empty(SETS:Mxbase*) && empty(KERNELS:Msmolbsdx)
KERNELS+=		smolbsdx
.endif

# Default: BSD
DDUNIT=		m
CKSUM=		cksum -a sha256 -c
CKSUMQ=		-q
.if ${OS} == "Linux"
DDUNIT=		M
CKSUM=		sha256sum -c
CKSUMQ=		--quiet
.elif ${OS} == "Darwin"
CKSUM=		shasum -a 256 -c
.elif ${OS} == "FreeBSD"
CKSUM=		sha256sum -c /dev/stdin
CKSUMQ=		>/dev/null 2>&1
.endif

FETCH=		scripts/fetch.sh
FRESHCHK=	scripts/freshchk.sh

# extra remote script
.if defined(CURLSH) && !empty(CURLSH)
EXTRAS+=	-c ${CURLSH}
.endif

# default memory amount for a guest
MEM?=		256
# default port redirect, gives network to the guest
PORT?=		::22022-:22

IMGSIZE?=	512
IMGNAME?=	${SERVICE}-${ARCH}${IMGTAG}.img
DSTIMG?=	images/${IMGNAME}

# variables to transfer to mkimg.sh
ENVVARS=	SERVICE=${SERVICE} \
		ARCH=${ARCH} \
		PKGVERS=${PKGVERS} \
		MOUNTRO=${MOUNTRO} \
		BIOSBOOT=${BIOSBOOT} \
		PKGSITE=${PKGSITE} \
		ADDPKGS="${ADDPKGS}" \
		MINIMIZE=${MINIMIZE} \
		BIOSCONSOLE=${BIOSCONSOLE} \
		HOSTUID=${HOSTUID} \
		FROMIMG=${FROMIMG}

.if ${WHOAMI} != "root" && !defined(NOSUDO) # allow non root builds
SUDO!=		command -v doas >/dev/null && \
		echo '${ENVVARS} doas' || \
		echo 'sudo -E ${ENVVARS}'
.else
SUDO=		${ENVVARS}
.endif

# QUIET: default to quiet mode with Q=@, use Q= for verbose
Q=@

CHOUPI=		./service/common/choupi
ARROW!=		. ${CHOUPI} && echo "$$ARROW"
CHECK!=		. ${CHOUPI} && echo "$$CHECK"
CPU!=		. ${CHOUPI} && echo "$$CPU"
FREEZE!=	. ${CHOUPI} && echo "$$FREEZE"
WARN!=	. ${CHOUPI} && echo "$$WARN"
ERROR!=	. ${CHOUPI} && echo "$$ERROR"
WHITEBULLET!=	. ${CHOUPI} && echo "$$WHITEBULLET"

help:	# This help you are reading
	$Qgrep '^[a-z]\+:.*#' Makefile

kernfetch:
	@[ -d ${KERNELDIR} ] || mkdir -p ${KERNELDIR}
	# kernels published at KDIST/<machine arch>/<name> (aarch64, not
	# evbarm-aarch64) with optional .sha256 alongside; probe first so
	# unpublished assets warn instead of swallowing a 404 page
	$Qm=${ARCH:C/.*-//}; for k in ${KERNELS}; do \
		u="${KDIST}/$$m/$$k"; \
		if curl -LfsI $$u >/dev/null; then \
			${FRESHCHK} $$u ${KERNELDIR}/$$k || \
				${FETCH} -o ${KERNELDIR}/$$k $$u || \
				{ echo "${ERROR} fetch failed: $$u" >&2; exit 1; }; \
			if curl -LfsI $$u.sha256 >/dev/null; then \
				( cd ${KERNELDIR} && curl -L -s $$u.sha256 | \
					${CKSUM} ${CKSUMQ} && \
					echo "${CHECK} $$k sha256 checks out" ); \
			else \
				echo "${WARN} no $$u.sha256"; \
			fi; \
		else \
			echo "${WARN} no $$k in ${KDIST} yet"; \
		fi; \
	done

	$Qif [ "${BIOSBOOT}" = "y" ]; then \
		${FRESHCHK} ${DISTKERNEL}/${BIOSKERNEL}.gz kernels/${BIOSKERNEL} || \
			curl -L -o- ${DISTKERNEL}/${BIOSKERNEL}.gz | \
				gzip -dc > kernels/${BIOSKERNEL}; \
		cp -f kernels/${BIOSKERNEL} kernels/${BIOSKERNEL}.SMOL; \
		if [ -f "confkerndev/confkerndev" ] && [ "${SMOLIFY}" = "y" ] ; then \
			confkerndev/confkerndev -v -i kernels/${BIOSKERNEL}.SMOL \
				-w -k mainbus -k cpu -k acpicpu -k ioapic -k pci \
				-k isa -k pcdisplay -k wsdisplay -k com -k virtio \
				-k ld -k vioif -k qemufwcfg ; \
		else \
			echo "${WARN} not smoling the kernel"; \
		fi; \
	fi

setfetch:
	@[ -d ${SETSDIR} ] || mkdir -p ${SETSDIR}
	# resolve each set: our KDIST/<arch>/ copy first (smolset and any
	# republished set; assets/ dirs use the machine arch, aarch64
	# not evbarm-aarch64), then the NetBSD daily sets, then a locally
	# staged file; everything goes through the same freshness check
	$Qfor s in ${SETS}; do \
		set=$${s%:*} && \
		case $${set} in */*) continue ;; esac; \
		alt="${KDIST}/${ARCH:C/.*-//}/$${set}"; \
		daily="${DIST}/sets/$${set}"; \
		if curl -LfsI $$alt >/dev/null 2>&1; then url=$$alt; \
		elif curl -LfsI $$daily >/dev/null 2>&1; then url=$$daily; \
		elif [ -s ${SETSDIR}/$${set} ]; then \
			echo "keeping local ${SETSDIR}/$${set}"; continue; \
		else \
			echo "no source for $${set}" >&2; exit 1; \
		fi; \
		${FRESHCHK} $$url ${SETSDIR}/$${set} || \
			${FETCH} -o ${SETSDIR}/$${set} $$url || \
			{ echo "set fetch failed: $$url" >&2; exit 1; }; \
	done

pkgfetch:
	@[ -d ${PKGSDIR} ] || mkdir -p ${PKGSDIR}
	$Qfor p in ${ADDPKGS};do \
		${FRESHCHK} ${PKGSITE}/$${p}* ${PKGSDIR}/$${p}.tgz || \
			${FETCH} -o ${PKGSDIR}/$${p}.tgz ${PKGSITE}/$${p}* || \
			{ echo "pkg fetch failed: $${p}" >&2; exit 1; }; \
	done

fetchall: kernfetch setfetch pkgfetch

base:
	$Qecho "${CPU} destination architecture: ${ARCH} / ${MACHINE}"
	# if we are on the builder vm, don't fetchall again
	$Q[ -f tmp/build-${SERVICE} ] || ${MAKE} fetchall
	$Qecho "${ARROW} creating root filesystem (${IMGSIZE}M)"
	$Q${SUDO} ./mkimg.sh -i ${DSTIMG} -s ${SERVICE} \
		-m ${IMGSIZE} -x "${SETS}" ${EXTRAS}
	$Q${SUDO} chown ${HOSTUID} ${DSTIMG}
	$Qif [ -n "${MOUNTRO}" ]; then \
		echo "${FREEZE} system root filesystem will be read-only"; fi
	$Qecho "${CHECK} image ready: ${DSTIMG}"

buildimg:
	$Qecho "${ARROW} building the builder image"
	$Qrm -f tmp/*
	$Q${MAKE} SERVICE=build IMGTAG= base
	# ensure to do not rebuild build image at make build
	$Qcurl -L -o ${BUILDIMGSIG} ${BUILDIMGURL}.xz.sha256
	# update the freshness cache so 'build' does not rebuild again
	$Q${FRESHCHK} ${BUILDIMGURL}.xz.sha256 ${BUILDIMGSIG} || true

fetchimg:
	$Qecho "${ARROW} fetching builder image"
	$Qcurl -fL -o ${BUILDIMGSIG} ${BUILDIMGURL}.xz.sha256
	# the "latest" release is force-republished by main.yml; a download racing
	# that republish yields a corrupt xz (incident 2026-11-07), so verify
	# against the published .sha256 and retry before unpacking.
	$Qi=1; while :; do \
	  if curl -fsSL -o ${BUILDIMGPATH}.xz.part ${BUILDIMGURL}.xz; then \
	    want=`grep -Eo '[0-9a-f]{64}' ${BUILDIMGSIG} | sed -n '1p'`; \
	    have=`(sha256sum ${BUILDIMGPATH}.xz.part || sha256 ${BUILDIMGPATH}.xz.part || cksum -a sha256 ${BUILDIMGPATH}.xz.part) 2>/dev/null | grep -Eo '[0-9a-f]{64}' | sed -n '1p'`; \
	    if [ -n "$$want" ] && [ "$$want" = "$$have" ]; then \
	      mv ${BUILDIMGPATH}.xz.part ${BUILDIMGPATH}.xz; break; \
	    fi; \
	    echo "${WARN} sha256 mismatch on ${BUILDIMG} (republish race?)"; \
	  fi; \
	  i=`expr $$i + 1`; if [ $$i -gt 3 ]; then rm -f ${BUILDIMGPATH}.xz.part; exit 1; fi; \
	  sleep 30; \
	done
	$Qxz -dc < ${BUILDIMGPATH}.xz > ${BUILDIMGPATH}
	$Qrm -f ${BUILDIMGPATH}.xz
	$Q${FRESHCHK} ${BUILDIMGURL}.xz.sha256 ${BUILDIMGSIG} || true

build: fetchall # Build an image (with SERVICE=$SERVICE from service/)
	# only rebuild / refetch when remote image changed, i.e. breaking changes
	$Q${FRESHCHK} ${BUILDIMGURL}.xz.sha256 ${BUILDIMGSIG} || ( \
		if [ "${OS}" = "NetBSD" ] || \
		   [ "${OS}" = "FreeBSD" ] || \
		   [ "${OS}" = "Linux" ]; then \
			${MAKE} buildimg; \
		else \
			${MAKE} fetchimg; \
		fi; \
	)
	$Qmkdir -p tmp
	# wipe any leftover from possibly cancelled previous run
	# tmp holds:
	# * ENVVARS
	# * Dockerfile generated options
	# * optional new size for resize
	$Qrm -f tmp/*
	# save variables for sourcing in the build vm
	$Qecho "${ENVVARS}" | \
		sed -E 's/[[:blank:]]+([A-Z_]+)/\n\1/g;s/=[[:blank:]]*([[:print:]]+)/="\1"/g' > \
		tmp/build-${SERVICE}
	# build args from Dockefile
	$Qif [ -n "${BUILDARGS}" ]; then \
		printf '%s\n' "${BUILDARGS}" | tr ',' '\n' >>tmp/build-${SERVICE}; \
		fi
	# image tag for OCI images
	$Qecho "IMGTAG=${IMGTAG}" >>tmp/build-${SERVICE}
	$Qecho "${ARROW} creating the disk image"
	# generate disk image on the host, faster and avoids layering on 9p
	$Qdd if=/dev/zero of=${DSTIMG} bs=1${DDUNIT} count=${IMGSIZE}
	$Qrm -f tmp/build-err-${SERVICE}
	$Qecho "${ARROW} starting the builder microvm with"
	$Qecho "  ${WHITEBULLET} ${BUILDMEM}MB RAM"
	$Qecho "  ${WHITEBULLET} ${BUILDCPUS} cores"
	# Fire up the builder microVM
	$QQEMU_CACHE=none ./startnb.sh -k ${KERNELDIR}/${KERNEL} -i ${BUILDIMGPATH} -l ${DSTIMG} \
		-c ${BUILDCPUS} -m ${BUILDMEM} \
		-p ${PORT} -w . -x "-pidfile qemu-${.TARGET}.pid" &
	# wait till the build is finished, guest removes the lock
	$Qwhile [ -f tmp/build-${SERVICE} ]; do sleep 0.2; done
	$Qecho "${ARROW} killing the builder microvm"
	$Qkill $$(cat qemu-${.TARGET}.pid)
	$Qwhile lsof ${DSTIMG} >/dev/null 2>&1; do sleep 0.2; done
	$Qif [ -f tmp/build-err-${SERVICE} ]; then \
			rm -f tmp/build-err-${SERVICE}; \
			echo "${ERROR} the build failed inside the builder VM"; \
			exit 1; \
		fi
	$Qif [ -n "${MINIMIZE}" ] && [ -f "tmp/${IMGNAME}.size" ]; then \
			qemu-img resize -q -f raw --shrink ${DSTIMG} \
				$$(cat tmp/${IMGNAME}.size); \
			if command -v sgdisk >/dev/null 2>&1; then \
				sgdisk -e ${DSTIMG} >tmp/gpt-repair-${SERVICE}.log 2>&1; sg=$$?; \
				if [ $$sg -eq 0 ] && \
				   [ "$$(grep -c ': OK' tmp/gpt-repair-${SERVICE}.log)" -eq 2 ]; then \
					echo "${CHECK} GPT header and partition table: OK"; \
				else \
					cat tmp/gpt-repair-${SERVICE}.log; \
				fi; \
				rm -f tmp/gpt-repair-${SERVICE}.log; \
				exit $$sg; \
			else \
				echo "${WARN} no sgdisk: GPT backup not relocated to the new disk end"; \
			fi; \
		fi
	# poor man's sig
	$Q[ "$SERVICE" != "build" ] && \
		( echo "smolsig:$$(date +%d/%m/%Y)|$$(uuidgen)" | \
		tee -a ${DSTIMG} >${DSTIMG:S/.img/.sig/} ) || true
	$Qsync
	$Q${SUDO} chown ${USER}:${GROUP} ${DSTIMG}
	# cleanup metadata
	$Qrm -f tmp/*

rescue: # Build a rescue image
	${MAKE} SERVICE=rescue build

live: kernfetch # Build a live image
	$Qecho "fetching ${LIVEIMG}"
	[ -f ${LIVEIMG} ] || curl -L -o- ${LIVEIMGGZ}|gzip -dc > ${LIVEIMG}
