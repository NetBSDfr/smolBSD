#!/bin/sh

usage()
{
	cat 1>&2 << _USAGE_
Usage:	${0##*/} -f conffile | -k kernel -i image [-c CPUs] [-m memory]
	[-a kernel parameters] [-r root disk] [-l drive2,...] [-p port]
	[-t tcp serial port] [-T ntp server] [-w path] [-e k=v] [-E f=path] [-x qemu extra args]
	[-N] [-b] [-n] [-s] [-d] [-v] [-u] [-S] [-X mode]

	Boot a microvm
	-f conffile	vm config file
	-k kernel	kernel to boot on
	-i image	image to use as root filesystem
	-I		load image as initrd
	-c cores	number of CPUs
	-m memory	memory in MB
	-a parameters	append kernel parameters
	-r root disk	root disk to boot on
	-l drive2,...	additional drives to pass to image
	-t serial port	TCP serial port
	-T ntp server	sync guest clock with this NTP server at boot
	-n num sockets	number of VirtIO console socket
	-p ports	[tcp|udp]:[hostaddr]:hostport-[guestaddr]:guestport
	-w path		host path to share with guest (9p)
	-e k=v[,...]	export variables to vm via QEMU fw_cfg
	-E f=path[,...]	export host file paths to vm via QEMU fw_cfg
	-x arguments	extra qemu arguments
	-X mode		X-enabled vm: virtio-gpu-gl device, GL display
			(SDL, or gtk with QEMU_DISPLAY=gtk), smolbsdx
			kernel and 2048 MB by default; mode is
			window, fullscreen (-full-screen, guest video
			mode detected from the host desktop size) or
			an explicit WxH to force it.  2d (or 2d:WxH)
			uses the plain virtio-gpu 2D device with a
			plain window: the viogpu(4)+wsfb guest stack,
			no GL, works on QEMU >= 8
	-S		virtio-sound device (viosnd in guest), host
			backend picked by AUDIODEV (coreaudio on macOS,
			pa elsewhere)
	-N		disable networking
	-b		bridge mode
	-s		don't lock image file
	-P		use pty console
	-d		daemonize
	-v		verbose
	-u		non-colorful output
	-h		this help
_USAGE_
	# as per https://www.qemu.org/docs/master/system/invocation.html
	# hostfwd=[tcp|udp]:[hostaddr]:hostport-[guestaddr]:guestport
	exit 1
}

# Check if VirtualBox VM is running
if [ "$(uname -s)" != "Darwin" ]; then
	if pgrep VirtualBoxVM >/dev/null 2>&1; then
		echo "Unable to start KVM: VirtualBox is running"
		exit 1
	fi
fi

options="f:k:a:e:E:p:i:Im:n:c:r:l:p:uw:x:t:T:hbdsPNvX:S"

export CHOUPI=y

uuid="$(head -c 32 < /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"

# and possibly override its values
while getopts "$options" opt
do
	case $opt in
	a) append="$OPTARG";;
	b) bridgenet=y;;
	c) cores="$OPTARG";;
	d) daemon=y;;
	e) fwcfgvar=${OPTARG};;
	E) fwcfgfile=${OPTARG};;
	# first load vm config file
	f)
		. $OPTARG
		# extract service from file name
		svc=${OPTARG%.conf}
		svc=${svc##*/}
		;;
	h) usage;;
	i) img="$OPTARG";;
	I) initrd="-initrd";;
	# and possibly override values
	k) kernel="$OPTARG";;
	l) drives="${drives}${drives:+,}$OPTARG";;
	m) mem="$OPTARG";;
	n) max_ports=$(($OPTARG + 1));;
	p) hostfwd=$OPTARG;;
	r) root="$OPTARG";;
	s) sharerw=y;;
	t) serial_port=$OPTARG;;
	T) ntpserver="$OPTARG";;
	u) CHOUPI="";;
	v) verbose=y;;
	N) nonet=yes;;
	P) use_pty=y;;
	S) sound=y;;
	w) share=$OPTARG;;
	x) extra=$OPTARG;;
	X) glx="$OPTARG"; mem=${mem:-2048};;
	*) usage;;
	esac
done

. service/common/choupi

# envvars override
kernel=${kernel:-$KERNEL}
img=${img:-$NBIMG}

# enable QEMU user network by default
[ -z "$nonet" ] && network="\
-device virtio-net-device,netdev=net-${uuid}0 \
-netdev user,id=net-${uuid}0,ipv6=off"

if [ -n "$hostfwd" ]; then
	network="${network},$(echo "$hostfwd"|sed -E 's/(udp|tcp)?::/hostfwd=\1::/g')"
	echo "${ARROW} port forward set: $hostfwd"
fi

[ -n "$bridgenet" ] && network="$network \
-device virtio-net-device,netdev=net-${uuid}1 \
-netdev type=tap,id=net-${uuid}1"

# QEMU_CACHE (e.g. none) bypasses QEMU writeback + host page cache
cache=${QEMU_CACHE:+,cache=${QEMU_CACHE}}

if [ -n "$drives" ]; then
	dnum=0
	for drive in $(echo "$drives" | tr ',' ' ')
	do
		dnum=$((dnum + 1))
		drive2="${drive2} \
-drive if=none,file=${drive},format=raw,id=hd-${uuid}${dnum}${cache} \
-device virtio-blk-device,drive=hd-${uuid}${dnum}"
	done
fi

[ -n "$sharerw" ] && sharerw=",share-rw=on"

OS=$(uname -s)
# arch can be forced to allow other qemu archs
arch=${ARCH:-$(scripts/uname.sh -m)}
machine=$(scripts/uname.sh -p)
# no config file given, extract service from image name
if [ -z "$svc" ]; then
	svc=${img%-${arch}*}
	svc=${svc#*/}
fi

cputype="host"
pmuoff=""

# allow forcing a specific accelerator (for CI or restricted hosts)
if [ -n "${QEMU_ACCEL}" ]; then
	accel="-accel ${QEMU_ACCEL}"
	if [ "${QEMU_ACCEL}" = "tcg" ]; then
		[ "$arch" = "evbarm-aarch64" ] && cputype="max" || \
			cputype="qemu64"
	fi
fi

case $OS in
NetBSD)
	[ -z "$accel" ] && accel="-accel nvmm"
	;;
Linux)
	if [ -z "$accel" ]; then
		if [ -c /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
			accel="-accel kvm"
			kvm_virt=y
		else
			accel="-accel tcg"
			cputype="qemu64"
			echo "${WARN} KVM unavailable, falling back to TCG"
		fi
	fi
	;;
Darwin)
	[ -z "$accel" ] && accel="-accel hvf"
	# QEMU's emulated PMU is catastrophically slow under hvf (Apple
	# silicon: rescue.conf boot 125 ms -> 17 ms with pmu=off, report
	# by @Chavenay 2026-12-14, QEMU 11.1.1). A later -cpu from -x still
	# wins, so a user-supplied pmu=on overrides this.
	pmuoff=",pmu=off"
	# qemu now supports cputype=host on Mac M1-M5
	if [ "$arch" != "evbarm-aarch64" ]; then
		# macOS for Intel used to, but I can't test it anymore
		cputype="qemu64"
	fi
	;;
OpenBSD|FreeBSD)
	[ -z "$accel" ] && accel="-accel tcg" # unaccelerated
	cputype="qemu64"
	;;
*)
	echo "Unknown hypervisor, no acceleration"
esac

# 9p/virtfs sharing - not available on FreeBSD/OpenBSD QEMU
if [ -n "$share" ]; then
	case $OS in
	FreeBSD|OpenBSD)
		echo "${WARN} 9p sharing not supported on $OS, ignoring -w option"
		share=""
		;;
	*)
		share="\
-fsdev local,path=${share},security_model=none,id=shar-${uuid}0 \
-device virtio-9p-device,fsdev=shar-${uuid}0,mount_tag=shar-${uuid}0"
		;;
	esac
fi

QEMU=${QEMU:-qemu-system-${machine}}
printf "${ARROW} using QEMU "
$QEMU --version|grep -oE 'version .*'

mem=${mem:-"256"}
cores=${cores:-"1"}
append=${append:-"-z"}
root=${root:-"NAME=${svc}root"}

case $machine in
x86_64|i386)
	mflags="-M microvm,rtc=on,acpi=off,pic=off"
	cpuflags="-cpu ${cputype},+invtsc${pmuoff}"
	# stack smashing with version 9.0 and 9.1
	${QEMU} --version|grep -q -E '9\.[01]' && \
		extra="$extra -L bios -bios bios-microvm.bin"
	case $machine in
	i386)
		kernel=${kernel:-kernels/i386/smolbsd}
		;;
	x86_64)
		# -X boots the GLX kernel (SMOLX: virtiodrm + LinuxKPI)
		if [ -n "$glx" ]; then
			kernel=${kernel:-kernels/amd64/smolbsdx}
		else
			kernel=${kernel:-kernels/amd64/smolbsd}
		fi
		;;
	esac
	;;
aarch64)
	# gic-version=host needs kvm
	[ -n "$kvm_virt" ] && gicvers=host || gicvers=3
	mflags="-M virt,gic-version=$gicvers"
	cpuflags="-cpu ${cputype}${pmuoff}"
	extra="$extra -device virtio-rng-pci"
	# -X boots the SMOLX kernel (viogpu 2D + wscons, GLX-free desktop)
	if [ -n "$glx" ]; then
		kernel=${kernel:-kernels/evbarm-aarch64/smolbsdx}
	else
		kernel=${kernel:-kernels/evbarm-aarch64/smolbsd}
	fi
	;;
*)
	echo "${WARN} Unknown architecture"
esac

if [ ! -f "$kernel" ]; then
	[ "$OS" != "NetBSD" ] && MAKE=bmake || MAKE=make
	echo -n "${ERROR} $kernel not present, fetch default kernel now? [y/N] "
	read r && [ "$r" = "y" ] && $MAKE kernfetch KERNEL=${kernel##*/} || exit 1
fi
echo "${ARROW} using kernel $kernel"

if [ -z "$use_pty" ]; then
	pty="stdio,signal=off,mux=on"
else
	# if use_pty is set to a command, use it as pty attachment
	[ "$use_pty" != "y" ] && ptycmd="$use_pty" || \
		ptycmd="picocom -q -b 115200"
	pty="pty"
fi
# use VirtIO console when available, if not, emulated ISA serial console
if nm $kernel 2>&1 | grep -q viocon_earlyinit; then
	console=viocon
	[ -z "$max_ports" ] && max_ports=1
	consdev="\
-chardev ${pty},id=char0 \
-device virtio-serial-device,max_ports=${max_ports} \
-device virtconsole,chardev=char0,name=char0"
else
	[ -z "$use_pty" ] && pty="mon:stdio"
	consdev="-serial $pty"
	console=com
fi
echo "${ARROW} using console: $console"

# only use tag if there's a tag
imgtag=${imgtag:+:${imgtag}}
# conf file was given
[ -z "$img" ] && [ -n "$svc" ] && img=images/${svc}-${arch}${imgtag}.img

if [ -z "$img" ]; then
	printf "no 'image' defined\n\n" 1>&2
	usage
fi

# registry like name was given
[ "${img%.img}" = "${img}" ] && img="images/${img}.img"


if [ -z "${initrd}" ]; then
	echo "${ARROW} using disk image $img"
	img="-drive if=none,file=${img},format=raw,id=hd-${uuid}0${cache} \
-device virtio-blk-device,drive=hd-${uuid}0${sharerw}"
	root="root=${root}"
else
	echo "${ARROW} loading $img as initrd"
	root=""
fi

# svc *must* be defined to be able to store qemu PID in a unique filename
if [ -z "$svc" ]; then
	svc=${uuid}
	echo "${ARROW} no service name, using UUID ($uuid)"
fi

pidfile="qemu-${svc}.pid"

if [ -n "$glx" ]; then
	case $glx in
	window|fullscreen|[0-9]*x[0-9]*|2d|2d:[0-9]*x[0-9]*) ;;
	*)	echo "${ERROR} -X must be window, fullscreen, 2d, 2d:WxH or WxH (got '$glx')"
		exit 1;;
	esac
	# 2d: plain virtio-gpu-device, no GL: the viogpu(4) dumbfb +
	# patched wsfb (WSDISPLAYIO_DAMAGE) guest stack.  Renders on any
	# QEMU >= 8, so the QEMU 10 gate below does not apply.
	gl2d=""
	case $glx in 2d*) gl2d=1;; esac
	if [ -z "$gl2d" ]; then
	# stock QEMU < 10 cannot render virtio-gpu-gl (virgl/DMABUF
	# display path broken), so fail early instead of silently
	qver=$($QEMU --version 2>/dev/null | sed -nE 's/.*version ([0-9]+).*/\1/p' | head -1)
	if [ "${qver:-0}" -lt 10 ]; then
		echo "${ERROR} qemu ${qver:-?} is too old for GL (-X needs QEMU >= 10 for virtio-gpu-gl)"
		exit 1
	fi
	fi
	# GL-capable virtio-gpu claimed by virtiodrm
	# in the guest (virgl 3D to the host GPU), virtio keyboard and
	# tablet through vioinput, rendered in a GL window.
	# QEMU_DISPLAY picks the windowing backend; the default is sdl
	# elsewhere but cocoa on macOS, whose QEMU builds typically ship
	# no SDL.  gtk is a fallback for hosts where the SDL GL path
	# misbehaves.
	if [ "$(uname -s)" = "Darwin" ]; then
		gui=${QEMU_DISPLAY:-cocoa}
	else
		gui=${QEMU_DISPLAY:-sdl}
	fi
	if [ -n "$gl2d" ]; then
		gpudevice=virtio-gpu-device
	else
		gpudevice=virtio-gpu-gl-device
	fi
	case $gui in
	sdl)	export IBUS_ADDRESS=bogus	# SDL ibus crash-fix
		if [ -n "$gl2d" ]; then
			d="-display sdl"
		else
			d="-display sdl,gl=on"
		fi;;
	cocoa)	# native macOS backend; the 2D scanout path is the
		# supported one here (no GLX on this fleet).
		# swap-opt-cmd: Command only reaches the guest while the
		# mouse is grabbed, which a virtio-tablet never triggers,
		# so map Option to Super instead: on a Mac i3's $mod is
		# Option, and Command stays free for host/clipboard use.
		if [ -n "$gl2d" ]; then
			d="-display cocoa,swap-opt-cmd=on"
		else
			d="-display cocoa,gl=on,swap-opt-cmd=on"
		fi;;
	gtk)	# NVIDIA EGL blob renders the GLArea black on this host;
		# pin the host GL stack to Mesa software (slower, correct).
		export LIBGL_ALWAYS_SOFTWARE=1
		export __EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json
		if [ -n "$gl2d" ]; then
			d="-display gtk"
		else
			d="-display gtk,gl=on"
		fi;;
	*)	echo "${ERROR} QEMU_DISPLAY must be sdl, gtk or cocoa (got '$gui')"
		exit 1;;
	esac
	d="$d -pidfile ${pidfile}"
	# the virtio-gpu EDID is fixed at device realize (QEMU defaults
	# xres=1280,yres=800), so a fullscreen window only scales that
	# mode instead of filling the monitor: feed the real desktop
	# size to the guest as the EDID preferred mode.  -X WxH skips
	# the detection and forces it.
	gpuopts=""
	case $glx in
	2d:*)	gpures=${glx#2d:}
		gpuopts=",xres=${gpures%x*},yres=${gpures#*x}"
		echo "${INFO} 2D framebuffer at ${gpures}";;
	2d)	;;
	# QEMU >= 10 defaults the virtio-gpu EDID on, and the built-in
	# EDID times 1280x800 at 74.99Hz: virtio-drm fakes vblank against
	# that and GL swaps judder (glxgears 27 FPS flicker).  Window mode
	# keeps the classic EDID-less framebuffer (59.8Hz, clean pacing).
	window) gpuopts=",edid=off";;
	fullscreen|[0-9]*x[0-9]*)
		if [ "$glx" = fullscreen ]; then
			gpures=""
			if [ -n "${DISPLAY:-}" ]; then
				gpures=$(xrandr -q 2>/dev/null |
					sed -nE 's/^[A-Za-z0-9-]+ connected( primary)? ([0-9]+x[0-9]+)\+.*/\2/p' |
					head -1)
				[ -n "$gpures" ] || gpures=$(xdpyinfo 2>/dev/null |
					awk '/dimensions:/{print $2}')
			fi
		else
			gpures=$(echo "$glx" | sed -nE 's/^([0-9]+x[0-9]+)$/\1/p')
		fi
		case $gpures in
		[0-9]*x[0-9]*)
			gpuopts=",xres=${gpures%x*},yres=${gpures#*x}"
			echo "${INFO} fullscreen at ${gpures}";;
		*)	echo "${WARN} -X ${glx}: no host resolution, keeping QEMU default";;
		esac
		extra="$extra -full-screen"
		;;
	esac
	extra="$extra -device ${gpudevice}${gpuopts} \
	-device virtio-tablet-device -device virtio-keyboard-device"
	# a halted guest leaves the (fullscreen, undecorated) SDL
	# window stuck with nothing to close it; the JEMATA kill
	# socket needs a spare virtconsole port, which panics the
	# LOCKDEBUG kernels (viocon ctrl port sleep lock from irq).
	# so sessions end in reboot instead, and -no-reboot makes
	# that reboot exit QEMU.
	extra="$extra -no-reboot"
else
	d="-display none -pidfile ${pidfile}"
fi

if [ -n "$daemon" ]; then
	# XXX: daemonize makes viocon crash
	console=com
	unset max_ports
	# a TCP port is specified
	if [ -n "${serial_port}" ]; then
		serial="-serial telnet:localhost:${serial_port},server,nowait"
		echo "${ARROW} using serial: localhost:${serial_port}"
	fi

	d="$d -daemonize $serial"
else
	# console output
	d="$d $consdev"
fi

if [ -n "$max_ports" ] && [ $max_ports -gt 1 ]; then
	for v in $(seq $((max_ports - 1)))
	do
		sockid="${uuid}-p${v}"
		sockname="sock-${sockid}"
		sockpath="s-${sockid}.sock"
		sockpaths="$sockpaths $sockpath"
		viosock="$viosock \
-chardev socket,path=${sockpath},server=on,wait=off,id=${sockname} \
-device virtconsole,chardev=${sockname},name=${sockname}"
		echo "${INFO} host socket ${v}: ${sockpath}"
	done
	# QEMU unlinks a server=on chardev socket only on an orderly
	# teardown, and the uuid'd names are never reused: without this
	# every killed or crashed VM leaks its socket files forever.
	# A trapped signal takes effect when the foreground qemu ends,
	# which is also when the sockets are dead, and exits there.
	sockclean() { for s in $sockpaths; do rm -f "$s"; done; }
	trap 'sockclean; exit' EXIT HUP INT TERM
fi
# QMP is available
[ -n "${qmp_port}" ] && extra="$extra -qmp tcp:localhost:${qmp_port},server,wait=off"

# export variables or files using QEMU fw_cfg
[ -n "$ntpserver" ] && fwcfgvar="${fwcfgvar:+$fwcfgvar,}NTPSERVER=$ntpserver"
[ -n "$fwcfgvar" ] && \
	extra="$extra $(echo $fwcfgvar | sed -E 's|([[:alnum:]_]+)=([^,]+),?|-fw_cfg opt/org.smolbsd.var.\1,string=\2 |g')"
[ -n "$fwcfgfile" ] && \
	extra="$extra $(echo $fwcfgfile | sed -E 's|([[:alnum:]_]+)=([^,]+),?|-fw_cfg opt/org.smolbsd.file.\1,file=\2 |g')"

extra="$extra -rtc base=utc,clock=host,driftfix=slew"

# virtio-sound (viosnd in guest), enabled on demand with -S; host
# backend selectable with AUDIODEV (use none to disable); skipped
# silently if the QEMU build has no virtio-sound device (needs QEMU >= 10).
# macOS QEMU builds ship no pa driver, their native backend is coreaudio.
if [ -n "$sound" ]; then
	if [ "$(uname -s)" = "Darwin" ]; then
		audiodev=${AUDIODEV:-coreaudio}
	else
		audiodev=${AUDIODEV:-pa}
	fi
fi
if [ -n "$audiodev" ] && [ "$audiodev" != none ] && \
   $QEMU -device help 2>/dev/null | grep -q virtio-sound-device; then
	extra="$extra -audiodev $audiodev,id=snd0 -device virtio-sound-device,audiodev=snd0"
fi

[ -n "$use_pty" ] && escapex="^"
echo "${EXIT} ^D to stop the vm, ^A-${escapex}X to kill it"

cmd="${QEMU} -smp $cores \
	$accel $mflags -m $mem $cpuflags \
	-kernel $kernel $initrd ${img} \
	-append \"console=${console} ${root} ${append}\" \
	-global virtio-mmio.force-legacy=false ${share} \
	${drive2} ${network} ${d} ${viosock} ${extra}"

[ -n "$verbose" ] && echo "$cmd" && exit

# JEMATA! means the guest halted on purpose: record that fact so the
# pty attachment below can tell a clean shutdown from an early death.
haltnow="qemu-${svc}.halted"
rm -f "$haltnow"

[ -n "$viosock" ] && \
	(
		killsock=${sockpath%-p[0-9]*}-p1.sock
		while [ ! -S "./$killsock" ]
		do
			echo "${SOCKET} waiting for vm control socket ${killsock}"
			sleep 0.5
		done
		socat ./$killsock -,ignoreeof 2>&1 | while read VIOCON
			do
				case ${VIOCON} in
				JEMATA!*)
					: > "$haltnow"
					kill $(cat ${pidfile});;
				esac
			done
	) &
monpid=$!

[ -n "$use_pty" ] && \
	cmd="$cmd -daemonize >qemu-${svc}.pty 2>&1"

eval $cmd

if [ -n "$use_pty" ]; then
	ptyfile="qemu-${svc}.pty"
	while [ ! -f "$ptyfile" ]; do sleep 0.2; done
	# -daemonize swallows qemu's early death: the pts disappears and
	# picocom's complaint about it hides the real error (e.g. a GLX
	# BadValue from -display sdl,gl=on on NVIDIA hosts).  Attach picocom
	# immediately - every millisecond here races the guest, whose
	# rc.local resize needs the terminal already attached - and diagnose
	# only when picocom fails outright and qemu is gone: then echo
	# qemu's stderr, and for the GL path retry once on gtk, whose Mesa
	# software pinning survives that driver.
	vm_dead() {
		[ ! -f "$pidfile" ] || ! kill -0 "$(cat $pidfile 2>/dev/null)" 2>/dev/null
	}
	die_report() {
		echo "${ERROR} qemu exited immediately:" 1>&2
		[ -s "$ptyfile" ] && sed 's/^/    /' "$ptyfile" 1>&2
		rm -f "$ptyfile" "$haltnow"
		[ -n "$viosock" ] && kill $monpid 2>/dev/null
		exit 1
	}
	gl_retry_gtk() {
		echo "${WARN} sdl GL failed:"
		[ -s "$ptyfile" ] && sed 's/^/    /' "$ptyfile" 1>&2
		echo "${ARROW} retrying with -display gtk (Mesa software GL)"
		export LIBGL_ALWAYS_SOFTWARE=1
		export __EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json
		cmd=$(printf '%s' "$cmd" | sed 's/-display sdl,gl=on/-display gtk,gl=on/')
		rm -f "$ptyfile"
		eval $cmd
		while [ ! -f "$ptyfile" ]; do sleep 0.2; done
	}
	rc=0
	# With a deliberate halt on record, picocom's complaint about the
	# dying port is expected noise: drop its stderr then. On any other
	# exit keep it verbatim.
	pty_attach() {
		err="qemu-${svc}.err"
		rc=0
		${ptycmd} $(grep -o '/dev/[^ ]*' "$ptyfile") 2>"$err" || rc=$?
		[ -f "$haltnow" ] || cat "$err" >&2
		rm -f "$err"
		return $rc
	}
	# The port died while qemu is already gone and the guest never
	# said JEMATA!: an early death worth reporting (GL retries once).
	# A clean halt instead falls through: the re-attachment below
	# fails fast, silently, and everything is already gone.
	pty_attach || rc=$?
	if [ "$rc" != 0 ] && vm_dead && [ ! -f "$haltnow" ]; then
		if [ -z "$gl2d" ] && [ "$gui" = "sdl" ]; then
			gl_retry_gtk
			rc=0
			pty_attach || rc=$?
			[ "$rc" != 0 ] && vm_dead && [ ! -f "$haltnow" ] && \
				die_report
		else
			die_report
		fi
	fi
	pty_attach
	[ -f "$pidfile" ] && kill $(cat "$pidfile") 2>/dev/null
	rm -f "$ptyfile"
fi

# qemu is gone (any path: clean halt, kill, or early exit): the control
# socket monitor has nothing left to wait for and must not linger
# looping on a socket that will never appear.  The sockets themselves
# are removed by the sockclean trap set with them.
[ -n "$viosock" ] && { kill $monpid 2>/dev/null; rm -f "$haltnow"; }
