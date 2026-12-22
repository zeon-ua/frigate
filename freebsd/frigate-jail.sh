#!/bin/sh
#
# frigate-jail.sh: build a VNET jail on a FreeBSD host and run Frigate in it
# from this fork's freebsd/first-run branch, with OpenVINO on the CPU and one
# camera. Meant for the first runs on FreeBSD: it sets everything up, runs a
# self-test, starts the services and tells you which logs to send back.
#
# usage: frigate-jail.sh [-f SETTINGS_FILE] COMMAND
#
# Commands (run as root on the host):
#   create    build or reuse the jail, install Frigate, write a config, start it
#   update    pull the branch inside the jail, reinstall, restart the services
#   selftest  check imports, OpenVINO, sqlite-vec, shared memory and psutil
#   restart   restart the four Frigate services inside the jail
#   collect   gather logs and diagnostics into a tarball on the host
#   status    show the jail and the services
#
# Every setting below can be changed here, in the environment
# (CAMERA_URL=... ./frigate-jail.sh create) or in a file passed with -f, which
# is plain sh sourced before the defaults are applied.
#
# Written on Linux and checked with shellcheck; not run on FreeBSD yet. See
# "Jail quick start" in freebsd/README.md for what is untested.

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

if [ "${1:-}" = "-f" ]; then
	[ -n "${2:-}" ] || { echo "usage: $0 [-f SETTINGS_FILE] COMMAND" >&2; exit 2; }
	# shellcheck disable=SC1090
	. "$2"
	shift 2
fi

# The jail
: "${JAIL_NAME:=frigate}"                   # letters, digits and _ only
: "${JAIL_ROOT:=/usr/local/jails/${JAIL_NAME}}"
: "${USE_ZFS:=yes}"                         # no: plain directories under JAIL_ROOT
: "${JAIL_DATASET:=zroot/jails/${JAIL_NAME}}"   # mounted at JAIL_ROOT
: "${MEDIA_DATASET:=${JAIL_DATASET}/media}"     # recordings, at /media/frigate; empty: plain dir
: "${CONFIG_DATASET:=${JAIL_DATASET}/config}"   # config and DB, at /var/db/frigate; empty: plain dir
: "${CACHE_SIZE:=1g}"                       # tmpfs at /tmp/cache for segments in flight
: "${BASE_TXZ:=}"                           # base.txz path or URL; empty: download for this host's release
: "${START_AT_BOOT:=no}"                    # yes: add the jail to jail_list in /etc/rc.conf

# Network (VNET with an epair on an existing bridge)
: "${BRIDGE:=bridge0}"                      # must exist and hold your LAN uplink
: "${EPAIR_UNIT:=50}"                       # creates epair<N>a (host) and epair<N>b (jail)
: "${JAIL_IP:=DHCP}"                        # DHCP, or an address with prefix: 192.0.2.50/24
: "${JAIL_GW:=}"                            # default gateway when JAIL_IP is static
: "${JAIL_IP6:=}"                           # empty, auto (SLAAC), or 2001:db8::50/64
: "${JAIL_GW6:=}"                           # IPv6 gateway when JAIL_IP6 is static
: "${JAIL_DNS:=}"                           # nameserver for a static setup; empty: copy the host's resolv.conf
: "${DEVFS_RULESET:=50}"                    # number for the jail's devfs ruleset in /etc/devfs.rules
: "${ENABLE_DRI:=no}"                       # yes: pass /dev/dri through and use VA-API in ffmpeg

# Packages and Frigate
: "${PKG_BRANCH:=latest}"                   # latest or quarterly; empty: keep the base default
: "${EXTRA_PKGS:=}"                         # more packages to install in the jail
: "${ALLOW_MISSING_PKGS:=no}"               # yes: carry on when a package is not in the repo
: "${PYTHON_VERSION:=3.12}"                 # the ports default; packages are py312-*
: "${FRIGATE_REPO:=https://github.com/zeon-ua/frigate.git}"
: "${FRIGATE_BRANCH:=freebsd/first-run}"
: "${WEB_UI:=build}"                        # build (node22 in the jail), skip, or a host path to a built web/dist
: "${MODELS:=image}"                        # image (taken from MODEL_IMAGE with skopeo), skip, or a host path
: "${MODEL_IMAGE:=ghcr.io/blakeblackshear/frigate:stable}"

# The camera and the first-run config
: "${CAMERA_NAME:=front}"                   # letters, digits, _ and -
: "${CAMERA_URL:=}"                         # rtsp://user:pass@192.0.2.10:554/stream (needed for create)
: "${DETECT_WIDTH:=}"                       # leave empty to let Frigate pick
: "${DETECT_HEIGHT:=}"
: "${RECORD:=yes}"                          # yes exercises the recorder and the psutil check
: "${GO2RTC_RESTREAM:=yes}"                 # yes: the camera goes through go2rtc, as most setups do
: "${FORCE_CONFIG:=no}"                     # yes: overwrite an existing config.yml

# Where collect writes its tarball
: "${DIAG_DIR:=/tmp}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

set -eu

PROG=${0##*/}
JAIL_CONF="/etc/jail.conf.d/${JAIL_NAME}.conf"
INNER="/root/frigate-jail-inner.sh"
INNER_ENV="/root/frigate-jail.env"
EPAIR="epair${EPAIR_UNIT}"

msg() { printf '==> %s\n' "$*"; }
warn() { printf '%s: warning: %s\n' "$PROG" "$*" >&2; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
is_yes() { case "$1" in [Yy][Ee][Ss] | [Tt][Rr][Uu][Ee] | 1) return 0 ;; *) return 1 ;; esac; }

# quote a value for sh
shq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

jail_running() { jls -j "$JAIL_NAME" jid >/dev/null 2>&1; }

in_jail() { jexec -l "$JAIL_NAME" "$@"; }

host_check()
{
	[ "$(uname -s)" = FreeBSD ] || die "this runs on a FreeBSD host"
	[ "$(id -u)" -eq 0 ] || die "run as root"
	major=$(uname -r | sed 's/\..*//')
	if [ "$major" -lt 14 ]; then
		die "FreeBSD $(uname -r) is too old; this targets 15.x (14.x may work)"
	elif [ "$major" -ne 15 ]; then
		warn "written for FreeBSD 15.x, this host runs $(uname -r)"
	fi
}

validate()
{
	case "$JAIL_NAME" in
	'' | *[!A-Za-z0-9_]*) die "JAIL_NAME may hold letters, digits and _ only" ;;
	esac
	case "$EPAIR_UNIT$DEVFS_RULESET" in
	*[!0-9]*) die "EPAIR_UNIT and DEVFS_RULESET must be numbers" ;;
	esac
	case "$CAMERA_NAME" in
	'' | *[!A-Za-z0-9_-]*) die "CAMERA_NAME may hold letters, digits, _ and - only" ;;
	esac
	case "$JAIL_IP" in
	DHCP | dhcp) ;;
	*/*) [ -n "$JAIL_GW" ] || die "set JAIL_GW for a static JAIL_IP" ;;
	*) die "JAIL_IP must be DHCP or address/prefix, such as 192.0.2.50/24" ;;
	esac
	case "$JAIL_IP6" in
	'' | auto) ;;
	*/*) [ -n "$JAIL_GW6" ] || die "set JAIL_GW6 for a static JAIL_IP6" ;;
	*) die "JAIL_IP6 must be empty, auto, or address/prefix" ;;
	esac
	case "$WEB_UI" in
	build | skip) ;;
	/*) [ -f "$WEB_UI/index.html" ] || die "WEB_UI=$WEB_UI has no index.html" ;;
	*) die "WEB_UI must be build, skip or an absolute path to a built web/dist" ;;
	esac
	case "$MODELS" in
	image | skip) ;;
	/*) [ -f "$MODELS/openvino-model/ssdlite_mobilenet_v2.xml" ] ||
		die "MODELS=$MODELS has no openvino-model/ssdlite_mobilenet_v2.xml" ;;
	*) die "MODELS must be image, skip or an absolute path" ;;
	esac
}

# ---------------------------------------------------------------------------
# Host side
# ---------------------------------------------------------------------------

make_storage()
{
	if is_yes "$USE_ZFS"; then
		if ! zfs list -H -o name "$JAIL_DATASET" >/dev/null 2>&1; then
			msg "Creating dataset $JAIL_DATASET at $JAIL_ROOT"
			zfs create -p -o mountpoint="$JAIL_ROOT" "$JAIL_DATASET"
		fi
		mnt=$(zfs get -H -o value mountpoint "$JAIL_DATASET")
		[ "$mnt" = "$JAIL_ROOT" ] ||
			die "$JAIL_DATASET is mounted at $mnt, not JAIL_ROOT=$JAIL_ROOT"
	else
		mkdir -p "$JAIL_ROOT"
	fi

	mkdir -p "$JAIL_ROOT/media/frigate" "$JAIL_ROOT/var/db/frigate" "$JAIL_ROOT/tmp/cache"

	if is_yes "$USE_ZFS" && [ -n "$MEDIA_DATASET" ] &&
	    ! zfs list -H -o name "$MEDIA_DATASET" >/dev/null 2>&1; then
		msg "Creating dataset $MEDIA_DATASET for recordings"
		zfs create -p -o mountpoint="$JAIL_ROOT/media/frigate" \
		    -o recordsize=1M -o atime=off "$MEDIA_DATASET"
	fi
	if is_yes "$USE_ZFS" && [ -n "$CONFIG_DATASET" ] &&
	    ! zfs list -H -o name "$CONFIG_DATASET" >/dev/null 2>&1; then
		msg "Creating dataset $CONFIG_DATASET for the config and database"
		zfs create -p -o mountpoint="$JAIL_ROOT/var/db/frigate" "$CONFIG_DATASET"
	fi
}

install_base()
{
	if [ -x "$JAIL_ROOT/bin/sh" ]; then
		msg "Reusing the base system already in $JAIL_ROOT"
		return
	fi

	src=$BASE_TXZ
	if [ -z "$src" ]; then
		rel=$(freebsd-version -k | sed 's/-p[0-9]*$//')
		case "$rel" in
		*-RELEASE | *-BETA* | *-RC*) ;;
		*) die "this host runs $rel; set BASE_TXZ to a matching base.txz" ;;
		esac
		src="https://download.freebsd.org/releases/$(uname -m)/$(uname -p)/${rel}/base.txz"
	fi
	case "$src" in
	http://* | https://* | ftp://*)
		msg "Fetching $src"
		fetch -o "$JAIL_ROOT/base.txz" "$src"
		tarball="$JAIL_ROOT/base.txz"
		;;
	*)
		tarball=$src
		;;
	esac
	msg "Extracting the base system into $JAIL_ROOT"
	tar -xpf "$tarball" -C "$JAIL_ROOT" --exclude './media/frigate' --exclude './var/db/frigate'
	[ "$tarball" = "$JAIL_ROOT/base.txz" ] && rm -f "$tarball"
	[ -x "$JAIL_ROOT/bin/sh" ] || die "extracting the base system failed"
}

configure_jail_base()
{
	rcconf="$JAIL_ROOT/etc/rc.conf"
	jsysrc() { sysrc -f "$rcconf" "$@" >/dev/null; }

	jsysrc hostname="$JAIL_NAME"
	jsysrc sendmail_enable=NONE
	jsysrc syslogd_flags=-ss
	case "$JAIL_IP" in
	DHCP | dhcp)
		jsysrc "ifconfig_${EPAIR}b=SYNCDHCP"
		;;
	*)
		jsysrc "ifconfig_${EPAIR}b=inet $JAIL_IP"
		jsysrc defaultrouter="$JAIL_GW"
		;;
	esac
	case "$JAIL_IP6" in
	'') ;;
	auto)
		jsysrc "ifconfig_${EPAIR}b_ipv6=inet6 accept_rtadv"
		jsysrc rtsold_enable=YES
		;;
	*)
		jsysrc "ifconfig_${EPAIR}b_ipv6=inet6 $JAIL_IP6"
		jsysrc ipv6_defaultrouter="$JAIL_GW6"
		;;
	esac

	if [ -n "$JAIL_DNS" ]; then
		printf 'nameserver %s\n' "$JAIL_DNS" > "$JAIL_ROOT/etc/resolv.conf"
	elif [ -f /etc/resolv.conf ]; then
		cp /etc/resolv.conf "$JAIL_ROOT/etc/resolv.conf"
		if grep -Eq '^nameserver[[:space:]]+(127\.|::1)' /etc/resolv.conf; then
			warn "the host's resolv.conf points at a local resolver the jail cannot reach; set JAIL_DNS"
		fi
	fi
	if [ -f /etc/localtime ]; then
		cp /etc/localtime "$JAIL_ROOT/etc/localtime"
	fi
}

write_devfs_rules()
{
	rules=/etc/devfs.rules
	begin="# BEGIN frigate-jail ${JAIL_NAME}"
	end="# END frigate-jail ${JAIL_NAME}"

	touch "$rules"
	if grep -q "^\[.*=${DEVFS_RULESET}\]" "$rules" &&
	    ! grep -q "^\[devfsrules_frigate_${JAIL_NAME}=${DEVFS_RULESET}\]" "$rules"; then
		die "devfs ruleset ${DEVFS_RULESET} is already used in $rules; pick another DEVFS_RULESET"
	fi

	tmp=$(mktemp)
	sed "/^${begin}\$/,/^${end}\$/d" "$rules" > "$tmp"
	{
		echo "$begin"
		echo "[devfsrules_frigate_${JAIL_NAME}=${DEVFS_RULESET}]"
		echo "add include \$devfsrules_jail_vnet"
		case "$JAIL_IP" in
		DHCP | dhcp) echo "add path 'bpf*' unhide" ;;
		esac
		if is_yes "$ENABLE_DRI"; then
			echo "add path 'dri' unhide"
			echo "add path 'dri/*' unhide mode 0660 group video"
			echo "add path 'drm' unhide"
			echo "add path 'drm/*' unhide mode 0660 group video"
		fi
		echo "$end"
	} >> "$tmp"
	if ! cmp -s "$tmp" "$rules"; then
		msg "Writing devfs ruleset ${DEVFS_RULESET} to $rules"
		cat "$tmp" > "$rules"
		service devfs restart >/dev/null
	fi
	rm -f "$tmp"
}

write_jail_conf()
{
	# a stable, locally administered MAC so DHCP leases and ARP entries
	# survive restarts
	mac="02:fb:$(md5 -qs "$JAIL_NAME" | cut -c1-8 | sed 's/\(..\)/\1:/g; s/:$//')"

	mkdir -p /etc/jail.conf.d
	msg "Writing $JAIL_CONF"
	cat > "$JAIL_CONF" <<EOF
# Written by frigate-jail.sh; rerunning "create" rewrites it.
${JAIL_NAME} {
	path = "${JAIL_ROOT}";
	host.hostname = "${JAIL_NAME}";

	vnet;
	vnet.interface = "${EPAIR}b";
	exec.prestart  = "/sbin/ifconfig ${EPAIR} create up";
	exec.prestart += "/sbin/ifconfig ${EPAIR}b ether ${mac}";
	exec.prestart += "/sbin/ifconfig ${BRIDGE} addm ${EPAIR}a up";
	exec.poststop  = "/sbin/ifconfig ${BRIDGE} deletem ${EPAIR}a";
	exec.poststop += "/sbin/ifconfig ${EPAIR}a destroy";

	mount.devfs;
	devfs_ruleset = ${DEVFS_RULESET};
	mount += "tmpfs ${JAIL_ROOT}/tmp/cache tmpfs rw,mode=750,size=${CACHE_SIZE} 0 0";

	# POSIX shared memory (Frigate's frame buffers) is per jail already;
	# these give the jail its own SysV IPC too
	sysvshm = new;
	sysvsem = new;
	sysvmsg = new;
	allow.raw_sockets;

	exec.clean;
	exec.start = "/bin/sh /etc/rc";
	exec.stop = "/bin/sh /etc/rc.shutdown jail";
	exec.consolelog = "/var/log/jail_console_${JAIL_NAME}.log";
}
EOF
}

start_jail()
{
	if jail_running; then
		msg "Jail $JAIL_NAME is already running"
		return
	fi
	msg "Starting jail $JAIL_NAME"
	jail -f "$JAIL_CONF" -c "$JAIL_NAME"
	if is_yes "$START_AT_BOOT"; then
		sysrc jail_enable=YES >/dev/null
		case " $(sysrc -n jail_list 2>/dev/null) " in
		*" $JAIL_NAME "*) ;;
		*) sysrc jail_list+="$JAIL_NAME" >/dev/null ;;
		esac
	fi

	msg "Waiting for the jail's network"
	i=0
	while [ "$i" -lt 30 ]; do
		if in_jail host -W 2 pkg.FreeBSD.org >/dev/null 2>&1; then
			return
		fi
		i=$((i + 1))
		sleep 2
	done
	warn "the jail cannot resolve pkg.FreeBSD.org yet; check ${EPAIR}b, $BRIDGE, DNS and pf"
	in_jail ifconfig "${EPAIR}b" || true
}

push_inner()
{
	{
		echo "# Written by frigate-jail.sh"
		for v in FRIGATE_REPO FRIGATE_BRANCH PYTHON_VERSION PKG_BRANCH EXTRA_PKGS \
		    ALLOW_MISSING_PKGS CAMERA_NAME CAMERA_URL DETECT_WIDTH DETECT_HEIGHT \
		    RECORD GO2RTC_RESTREAM FORCE_CONFIG ENABLE_DRI MODEL_IMAGE; do
			eval "val=\${$v}"
			# shellcheck disable=SC2154
			printf '%s=%s\n' "$v" "$(shq "$val")"
		done
		case "$WEB_UI" in /*) echo "WEB_UI=copied" ;; *) echo "WEB_UI=$WEB_UI" ;; esac
		case "$MODELS" in /*) echo "MODELS=copied" ;; *) echo "MODELS=$MODELS" ;; esac
	} > "$JAIL_ROOT$INNER_ENV"
	chmod 600 "$JAIL_ROOT$INNER_ENV"

	inner_script > "$JAIL_ROOT$INNER"
	chmod 700 "$JAIL_ROOT$INNER"

	case "$WEB_UI" in
	/*)
		rm -rf "$JAIL_ROOT/var/tmp/frigate-web-dist"
		cp -R "$WEB_UI" "$JAIL_ROOT/var/tmp/frigate-web-dist"
		;;
	esac
	case "$MODELS" in
	/*)
		rm -rf "$JAIL_ROOT/var/tmp/frigate-models"
		cp -R "$MODELS" "$JAIL_ROOT/var/tmp/frigate-models"
		;;
	esac
}

run_inner() { in_jail /bin/sh "$INNER" "$@"; }

print_checklist()
{
	cat <<EOF

Frigate should be on https://<jail address>:8971 (self-signed certificate).
The admin password is printed once in the Frigate log:
  jexec $JAIL_NAME grep -h 'Password:' /var/log/frigate/frigate/current

If something fails, run "$PROG collect" and send the tarball it names.
To look by hand, these are the logs that matter, in order:
  1. jexec $JAIL_NAME tail -n 200 /var/log/frigate/frigate/current
  2. jexec $JAIL_NAME tail -n 100 /var/log/frigate/go2rtc/current
  3. jexec $JAIL_NAME tail -n 100 /var/log/frigate/nginx/current
  4. jexec $JAIL_NAME sh $INNER selftest
  5. jexec $JAIL_NAME tail -n 50 /var/log/messages
  6. tail -n 50 /var/log/jail_console_${JAIL_NAME}.log   (on the host)
The collect tarball has the config with camera passwords masked; the logs may
still show camera addresses, so look before you share it.
EOF
}

cmd_create()
{
	host_check
	validate
	[ -n "$CAMERA_URL" ] || die "set CAMERA_URL to the camera's RTSP address"
	kldload -n if_bridge if_epair
	if is_yes "$ENABLE_DRI" && [ ! -d /dev/dri ]; then
		die "ENABLE_DRI=yes but the host has no /dev/dri; load drm-kmod (kld_list+=i915kms) first"
	fi
	ifconfig "$BRIDGE" >/dev/null 2>&1 ||
		die "$BRIDGE does not exist. Create it with your LAN interface as a member, for example:
  sysrc cloned_interfaces+=$BRIDGE ifconfig_$BRIDGE=\"addm igb0 up\" && service netif cloneup"
	make_storage
	install_base
	configure_jail_base
	write_devfs_rules
	write_jail_conf
	start_jail
	push_inner
	run_inner install
	run_inner selftest || warn "the self-test reported problems; see above"
	run_inner start || warn "a service did not start; see above"
	print_checklist
}

cmd_update()
{
	host_check
	jail_running || die "jail $JAIL_NAME is not running"
	validate
	push_inner
	run_inner update
	run_inner selftest || warn "the self-test reported problems; see above"
	run_inner restart || warn "a service did not start; see above"
}

cmd_collect()
{
	host_check
	jail_running || die "jail $JAIL_NAME is not running"
	push_inner
	run_inner diag || true
	ts=$(date +%Y%m%d-%H%M%S)
	out="$DIAG_DIR/frigate-diag-${JAIL_NAME}-${ts}.tar.gz"
	hostinfo="$JAIL_ROOT/var/tmp/frigate-diag/host.txt"
	{
		echo "## uname -a"; uname -a
		echo "## freebsd-version -ku"; freebsd-version -ku
		echo "## jls -v -j $JAIL_NAME"; jls -v -j "$JAIL_NAME"
		echo "## $JAIL_CONF"; cat "$JAIL_CONF"
		echo "## devfs rule -s $DEVFS_RULESET show"; devfs rule -s "$DEVFS_RULESET" show
		echo "## ifconfig $BRIDGE"; ifconfig "$BRIDGE"
		echo "## ifconfig ${EPAIR}a"; ifconfig "${EPAIR}a"
		echo "## kldstat"; kldstat
		echo "## jail console log"; tail -n 100 "/var/log/jail_console_${JAIL_NAME}.log"
	} > "$hostinfo" 2>&1 || true
	tar -czf "$out" -C "$JAIL_ROOT/var/tmp" frigate-diag
	msg "Wrote $out"
}

cmd_status()
{
	jls -j "$JAIL_NAME" jid name path 2>/dev/null || { echo "jail $JAIL_NAME is not running"; return 1; }
	in_jail sh -c 'for s in frigate_go2rtc frigate frigate_nginx; do service $s status; done' || true
	in_jail sockstat -46l || true
}

# ---------------------------------------------------------------------------
# Inside the jail. Written to the jail as /root/frigate-jail-inner.sh and run
# with jexec; reads its settings from /root/frigate-jail.env.
# ---------------------------------------------------------------------------

inner_script()
{
	cat <<'INNER_EOF'
#!/bin/sh
# Written by frigate-jail.sh; runs inside the Frigate jail.
# usage: frigate-jail-inner.sh install|update|selftest|start|restart|diag

set -eu

# shellcheck source=/dev/null
. /root/frigate-jail.env

INSTALL_DIR=/usr/local/frigate
MODEL_DIR=/usr/local/share/frigate/models
CONFIG_DIR=/var/db/frigate
PY="python${PYTHON_VERSION}"
PYP="py$(echo "$PYTHON_VERSION" | tr -d .)"
VENV_PY="$INSTALL_DIR/venv/bin/python3"
RUN_AS="$INSTALL_DIR/freebsd/libexec/run-as"
export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore

msg() { printf '==> [jail] %s\n' "$*"; }
warn() { printf '[jail] warning: %s\n' "$*" >&2; }
die() { printf '[jail] %s\n' "$*" >&2; exit 1; }
is_yes() { case "$1" in [Yy][Ee][Ss] | [Tt][Rr][Uu][Ee] | 1) return 0 ;; *) return 1 ;; esac; }

pkg_list()
{
	# Python and the native modules Frigate imports. transformers comes from
	# pip (freebsd/requirements-pip.txt): the port pulls in pytorch.
	echo "python${PYTHON_VERSION%%.*}${PYTHON_VERSION#*.} ${PYP}-sqlite3 sqlite3 ${PYP}-pip"
	echo "git-lite ca_root_nss pkgconf"
	echo "ffmpeg go2rtc nginx-full openvino opencv"
	echo "${PYP}-numpy ${PYP}-onnxruntime ${PYP}-scipy ${PYP}-psutil ${PYP}-pydantic2"
	echo "${PYP}-cryptography ${PYP}-pyzmq ${PYP}-setproctitle ${PYP}-uvloop"
	echo "${PYP}-httptools ${PYP}-watchfiles ${PYP}-websockets ${PYP}-httpx ${PYP}-jiter"
	echo "${PYP}-pyyaml ${PYP}-aiohttp ${PYP}-tokenizers ${PYP}-safetensors"
	echo "${PYP}-huggingface-hub ${PYP}-tqdm ${PYP}-shapely ${PYP}-rapidfuzz"
	echo "${PYP}-pyclipper ${PYP}-netifaces ${PYP}-regex ${PYP}-lxml ${PYP}-pandas"
	echo "${PYP}-librosa ${PYP}-soundfile ${PYP}-pillow ${PYP}-sqlite-vec"
	[ "$WEB_UI" = build ] && echo "node22 npm-node22"
	[ "$MODELS" = image ] && echo "skopeo"
	is_yes "$ENABLE_DRI" && echo "libva-intel-media-driver libva-utils"
	[ -n "$EXTRA_PKGS" ] && echo "$EXTRA_PKGS"
	return 0
}

setup_pkg()
{
	if [ -n "$PKG_BRANCH" ]; then
		# FreeBSD 15 calls the ports repo FreeBSD-ports, older releases FreeBSD
		repo=$(sed -n 's/^\([A-Za-z0-9_-]*\):[[:space:]]*{.*/\1/p' /etc/pkg/FreeBSD.conf |
		    grep -v -e kmods -e base | head -n 1)
		[ -n "$repo" ] || die "cannot find the ports repository in /etc/pkg/FreeBSD.conf"
		mkdir -p /usr/local/etc/pkg/repos
		# shellcheck disable=SC2016
		printf '%s: {\n  url: "pkg+https://pkg.FreeBSD.org/${ABI}/%s"\n}\n' \
		    "$repo" "$PKG_BRANCH" > /usr/local/etc/pkg/repos/frigate-jail.conf
	fi
	if ! pkg -N >/dev/null 2>&1; then
		msg "Bootstrapping pkg"
		env ASSUME_ALWAYS_YES=yes pkg bootstrap
	fi
	pkg update
}

install_pkgs()
{
	# shellcheck disable=SC2046
	set -- $(pkg_list)
	missing=""
	for p in "$@"; do
		if [ -z "$(pkg rquery -U '%n' "$p" 2>/dev/null)" ]; then
			missing="$missing $p"
		fi
	done
	if [ -n "$missing" ]; then
		echo "[jail] not in the package repository:$missing" >&2
		if ! is_yes "$ALLOW_MISSING_PKGS"; then
			die "build them with poudriere and add that repo, try PKG_BRANCH=latest, or set ALLOW_MISSING_PKGS=yes"
		fi
		keep=""
		for p in "$@"; do
			case " $missing " in *" $p "*) ;; *) keep="$keep $p" ;; esac
		done
		# shellcheck disable=SC2086
		set -- $keep
	fi
	msg "Installing $# packages"
	pkg install -y "$@"
}

make_users()
{
	pw groupshow frigate-data >/dev/null 2>&1 || pw groupadd frigate-data
	if ! id frigate >/dev/null 2>&1; then
		pw useradd -n frigate -c Frigate -d "$CONFIG_DIR" -s /usr/sbin/nologin -G video,frigate-data
	fi
	if ! id go2rtc >/dev/null 2>&1; then
		pw useradd -n go2rtc -c go2rtc -d /nonexistent -s /usr/sbin/nologin -G frigate-data
	fi
}

get_code()
{
	if [ -d "$INSTALL_DIR/.git" ]; then
		OLD_HEAD=$(git -C "$INSTALL_DIR" rev-parse HEAD)
		msg "Updating $INSTALL_DIR from $FRIGATE_BRANCH"
		git -C "$INSTALL_DIR" fetch origin "$FRIGATE_BRANCH"
		git -C "$INSTALL_DIR" checkout -q "$FRIGATE_BRANCH"
		git -C "$INSTALL_DIR" merge --ff-only FETCH_HEAD
	else
		OLD_HEAD=""
		msg "Cloning $FRIGATE_REPO ($FRIGATE_BRANCH)"
		git clone -b "$FRIGATE_BRANCH" "$FRIGATE_REPO" "$INSTALL_DIR"
	fi
	version=$(sed -n 's/^VERSION = //p' "$INSTALL_DIR/Makefile" | head -n 1)
	printf 'VERSION = "%s-%s"\n' "${version:-0.0.0}" \
	    "$(git -C "$INSTALL_DIR" rev-parse --short HEAD)" > "$INSTALL_DIR/frigate/version.py"
	msg "At $(git -C "$INSTALL_DIR" log -1 --format='%h %s')"
}

make_venv()
{
	cd "$INSTALL_DIR"
	if [ ! -x "$VENV_PY" ]; then
		msg "Creating the venv on top of the ports"
		# pip comes from the system site-packages (${PYP}-pip)
		"$PY" -m venv --system-site-packages --without-pip venv
	fi
	msg "Installing the pip requirements"
	env CFLAGS=-I/usr/local/include LDFLAGS=-L/usr/local/lib \
	    "$VENV_PY" -m pip install --no-binary pysqlite3 -r freebsd/requirements-pip.txt
}

install_web()
{
	cd "$INSTALL_DIR"
	case "$WEB_UI" in
	copied)
		msg "Installing the web UI you built"
		rm -rf web/dist
		cp -R /var/tmp/frigate-web-dist web/dist
		;;
	build)
		if [ -f web/dist/index.html ] && [ -n "${OLD_HEAD:-}" ] &&
		    git diff --quiet "$OLD_HEAD" HEAD -- web; then
			msg "The web UI has not changed; keeping web/dist"
			return
		fi
		msg "Building the web UI with node22 (takes a while)"
		(
			cd web
			npm ci --no-audit --no-fund
			npm run build
			mv dist/BASE_PATH/monacoeditorwork/* dist/assets/
			rm -rf dist/BASE_PATH
		) || die "the web UI build failed; build web/dist elsewhere and pass it as WEB_UI=/path"
		;;
	skip)
		[ -f web/dist/index.html ] || warn "no web/dist: the API runs, the UI shows nothing"
		;;
	esac
}

install_models()
{
	if [ -f "$MODEL_DIR/openvino-model/ssdlite_mobilenet_v2.xml" ] && [ "$MODELS" != copied ]; then
		msg "Models already in $MODEL_DIR"
		return
	fi
	mkdir -p "$MODEL_DIR"
	case "$MODELS" in
	skip)
		warn "MODELS=skip and no OpenVINO model in $MODEL_DIR: detection will not start"
		return
		;;
	copied)
		msg "Installing the models you supplied"
		cp -R /var/tmp/frigate-models/. "$MODEL_DIR/"
		;;
	image)
		case "$(uname -p)" in
		amd64) arch=amd64 ;;
		aarch64) arch=arm64 ;;
		*) die "no Frigate image for $(uname -p); pass MODELS=/path" ;;
		esac
		img=/var/tmp/frigate-img
		stage=/var/tmp/frigate-img-rootfs
		rm -rf "$img" "$stage"
		mkdir -p "$stage"
		msg "Copying $MODEL_IMAGE with skopeo for its models (about 2 GB)"
		skopeo --insecure-policy --override-os linux --override-arch "$arch" \
		    copy "docker://$MODEL_IMAGE" "dir:$img"
		layers=$("$PY" -I -c '
import json, sys
manifest = json.load(open(sys.argv[1]))
for layer in manifest["layers"]:
    print(layer["digest"].split(":", 1)[1])
' "$img/manifest.json")
		for layer in $layers; do
			tar -x -C "$stage" \
			    --include 'openvino-model' --include 'openvino-model/*' \
			    --include 'labelmap.txt' --include 'labelmap' --include 'labelmap/*' \
			    --include 'audio-labelmap.txt' --include 'cpu_audio_model.tflite' \
			    -f "$img/$layer" 2>/dev/null || true
		done
		cp -R "$stage/." "$MODEL_DIR/"
		rm -rf "$img" "$stage"
		;;
	esac
	[ -f "$MODEL_DIR/openvino-model/ssdlite_mobilenet_v2.xml" ] ||
		die "no openvino-model/ssdlite_mobilenet_v2.xml in $MODEL_DIR after installing the models"
	chmod -R a+rX "$MODEL_DIR"
}

setup_storage()
{
	# datasets mounted from the host arrive root-owned
	chown frigate /media/frigate
	chmod 0750 /media/frigate
	chown frigate:frigate-data "$CONFIG_DIR"
	chmod 0710 "$CONFIG_DIR"
	mount | grep -q ' on /tmp/cache ' || warn "/tmp/cache is not a tmpfs; segments go to disk"
}

install_services()
{
	cd "$INSTALL_DIR"
	install -m 555 freebsd/rc.d/frigate freebsd/rc.d/frigate_go2rtc \
	    freebsd/rc.d/frigate_nginx freebsd/rc.d/frigate_prepare /usr/local/etc/rc.d/
	mkdir -p /usr/local/etc/newsyslog.conf.d
	install -m 644 freebsd/etc/newsyslog.conf.d/frigate.conf /usr/local/etc/newsyslog.conf.d/
	sysrc frigate_enable=YES >/dev/null
}

yaml_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }

write_config()
{
	cfg="$CONFIG_DIR/config.yml"
	if [ -e "$cfg" ] && ! is_yes "$FORCE_CONFIG"; then
		msg "Keeping the existing $cfg (FORCE_CONFIG=yes overwrites it)"
		return
	fi
	if [ -z "$CAMERA_URL" ]; then
		warn "CAMERA_URL is empty; not writing $cfg"
		return
	fi
	msg "Writing $cfg for camera $CAMERA_NAME"
	url=$(yaml_quote "$CAMERA_URL")
	{
		cat <<EOF
# Written by frigate-jail.sh for a first run on FreeBSD
mqtt:
  enabled: false

models:
  - devices:
      - openvino:CPU   # the default model from FRIGATE_MODEL_DIR

networking:
  listen:
    internal: 127.0.0.1:5000   # unauthenticated listener

go2rtc:
  api:
    listen: 127.0.0.1:1984
EOF
		if is_yes "$GO2RTC_RESTREAM"; then
			cat <<EOF
  streams:
    ${CAMERA_NAME}:
      - ${url}
EOF
		fi
		cat <<EOF

audio:
  enabled: false
semantic_search:
  enabled: false
face_recognition:
  enabled: false
lpr:
  enabled: false
EOF
		if is_yes "$ENABLE_DRI"; then
			cat <<EOF

ffmpeg:
  hwaccel_args: preset-vaapi
EOF
		fi
		if is_yes "$RECORD"; then
			cat <<EOF

record:
  enabled: true
  continuous:
    days: 1
EOF
		fi
		cat <<EOF

cameras:
  ${CAMERA_NAME}:
    ffmpeg:
      inputs:
EOF
		if is_yes "$GO2RTC_RESTREAM"; then
			cat <<EOF
        - path: rtsp://127.0.0.1:8554/${CAMERA_NAME}
          input_args: preset-rtsp-restream
EOF
		else
			cat <<EOF
        - path: ${url}
EOF
		fi
		if is_yes "$RECORD"; then
			echo "          roles: [detect, record]"
		else
			echo "          roles: [detect]"
		fi
		echo "    detect:"
		echo "      enabled: true"
		if [ -n "$DETECT_WIDTH" ] && [ -n "$DETECT_HEIGHT" ]; then
			echo "      width: $DETECT_WIDTH"
			echo "      height: $DETECT_HEIGHT"
		fi
	} > "$cfg.new"
	chown frigate:frigate "$cfg.new"
	chmod 640 "$cfg.new"
	mv "$cfg.new" "$cfg"
}

svc() { service "$1" "$2" || { warn "service $1 $2 failed"; return 1; }; }

start_services()
{
	rc=0
	svc frigate_prepare start || rc=1
	svc frigate_go2rtc start || rc=1
	svc frigate start || rc=1
	svc frigate_nginx start || rc=1

	msg "Waiting for Frigate's API behind nginx (up to 3 minutes)"
	i=0
	while [ "$i" -lt 36 ]; do
		if v=$(fetch -q -T 5 -o - http://127.0.0.1:5000/api/version 2>/dev/null); then
			msg "Frigate $v answers on 127.0.0.1:5000; the UI is on port 8971"
			pw=$(grep -h 'Password:' /var/log/frigate/frigate/current 2>/dev/null | tail -n 1 |
			    sed 's/.*Password: *\([^ ]*\).*/\1/')
			[ -n "$pw" ] && msg "First login: admin / $pw"
			return "$rc"
		fi
		i=$((i + 1))
		sleep 5
	done
	warn "Frigate did not answer; last lines of its log:"
	tail -n 40 /var/log/frigate/frigate/current >&2 || true
	return 1
}

stop_services()
{
	for s in frigate_nginx frigate frigate_go2rtc; do
		service "$s" onestatus >/dev/null 2>&1 && service "$s" stop || true
	done
}

# Each check prints OK or FAIL and never stops the run.
check() {
	label=$1
	shift
	if out=$("$@" 2>&1); then
		printf '  OK    %-28s %s\n' "$label" "$(printf '%s' "$out" | tail -n 1)"
	else
		printf '  FAIL  %-28s\n' "$label"
		printf '%s\n' "$out" | tail -n 15 | sed 's/^/          /'
		SELFTEST_FAILED=1
	fi
}

as_frigate() { env HOME="$CONFIG_DIR" "$RUN_AS" frigate "$INSTALL_DIR" "$@"; }

psutil_probe()
{
	# Same question the recorder asks: does psutil see the segment an ffmpeg
	# running as frigate is writing in /tmp/cache? If not, recordings can be
	# moved while still being written.
	rm -f /tmp/cache/.psutil-probe.ts
	as_frigate /usr/local/bin/ffmpeg -nostdin -loglevel error -re \
	    -f lavfi -i testsrc=size=320x240:rate=5 -t 20 -c:v mpeg4 \
	    -f mpegts /tmp/cache/.psutil-probe.ts &
	ffpid=$!
	sleep 3
	status=0
	as_frigate "$VENV_PY" -I -c '
import psutil
seen = []
for p in psutil.process_iter():
    try:
        if p.name() != "ffmpeg":
            continue
        seen += [f.path for f in p.open_files() if f.path.startswith("/tmp/cache")]
    except psutil.Error as e:
        print("psutil error:", e)
print("open in /tmp/cache:", seen)
raise SystemExit(0 if "/tmp/cache/.psutil-probe.ts" in seen else 1)
' || status=1
	kill "$ffpid" 2>/dev/null || true
	wait "$ffpid" 2>/dev/null || true
	rm -f /tmp/cache/.psutil-probe.ts
	return "$status"
}

cmd_selftest()
{
	SELFTEST_FAILED=0
	msg "Self-test"
	check "freebsd-version" freebsd-version -u
	check "python" "$VENV_PY" -V
	for mod in numpy cv2 openvino onnxruntime scipy psutil pydantic zmq peewee \
	    fastapi uvicorn norfair pysqlite3 sqlite_vec transformers tokenizers librosa \
	    shapely pandas; do
		check "import $mod" "$VENV_PY" -c "import $mod; print(getattr($mod, '__version__', 'ok'))"
	done
	check "import frigate" as_frigate "$VENV_PY" -c 'import frigate.app; print("ok")'
	check "openvino devices" "$VENV_PY" -c \
	    'import openvino as ov; print(ov.Core().available_devices)'
	check "openvino loads the model" "$VENV_PY" -c "
import openvino as ov
c = ov.Core()
m = c.compile_model('$MODEL_DIR/openvino-model/ssdlite_mobilenet_v2.xml', 'CPU')
print([o.get_any_name() for o in m.outputs])"
	check "sqlite-vec via pysqlite3" "$VENV_PY" -c '
import pysqlite3.dbapi2 as sqlite3, sqlite_vec
c = sqlite3.connect(":memory:")
c.enable_load_extension(True)
sqlite_vec.load(c)
print("sqlite", sqlite3.sqlite_version, "vec", c.execute("select vec_version()").fetchone()[0])'
	check "POSIX shared memory" as_frigate "$VENV_PY" -c '
from multiprocessing import shared_memory
s = shared_memory.SharedMemory(create=True, size=1 << 20)
s.buf[0] = 1
s.close(); s.unlink(); print("1 MB segment ok")'
	check "ffmpeg" sh -c '/usr/local/bin/ffmpeg -hide_banner -version | head -n 1'
	check "ffmpeg hwaccels" sh -c '/usr/local/bin/ffmpeg -hide_banner -hwaccels | tr "\n" " "'
	check "go2rtc" /usr/local/bin/go2rtc -version
	check "nginx vod module" test -f /usr/local/libexec/nginx/ngx_http_vod_module.so
	check "chroot -u privilege drop" as_frigate id -un
	check "psutil sees ffmpeg's open file" psutil_probe
	if is_yes "$ENABLE_DRI"; then
		check "/dev/dri visible" sh -c 'ls /dev/dri'
		check "vainfo as frigate" as_frigate /usr/local/bin/vainfo
	fi
	[ "$SELFTEST_FAILED" -eq 0 ]
}

redact() { sed -E 's#(rtsps?|https?|rtmp)://[^/@[:space:]]*@#\1://REDACTED@#g'; }

cmd_diag()
{
	d=/var/tmp/frigate-diag
	rm -rf "$d"
	mkdir -p "$d"
	cmd_selftest > "$d/selftest.txt" 2>&1 || true
	{
		echo "## pkg versions"
		pkg query '%n-%v' | grep -E "^(python|py[0-9]+-|ffmpeg|go2rtc|nginx|openvino|opencv|sqlite3|onnxruntime|libva)" || true
		echo "## git"
		git -C "$INSTALL_DIR" log -3 --format='%h %ad %s' --date=iso || true
		echo "## pip freeze (venv only)"
		"$VENV_PY" -m pip freeze --local 2>&1 || true
		echo "## services"
		for s in frigate_go2rtc frigate frigate_nginx; do service "$s" status 2>&1 || true; done
		echo "## processes"
		# shellcheck disable=SC2009
		ps -auxww | grep -E 'frigate|go2rtc|nginx|ffmpeg|daemon' | grep -v grep || true
		echo "## sockets"
		sockstat -46l || true
		echo "## ifconfig"
		ifconfig || true
		echo "## mounts and space"
		mount; df -h /media/frigate /tmp/cache "$CONFIG_DIR" || true
		echo "## /tmp/cache"
		ls -la /tmp/cache || true
		echo "## sysctl"
		sysctl hw.model hw.ncpu hw.physmem kern.ipc.shm_maxsize 2>/dev/null || true
	} > "$d/system.txt" 2>&1
	for s in frigate go2rtc nginx; do
		tail -n 1000 "/var/log/frigate/$s/current" 2>/dev/null | redact > "$d/$s.log" || true
	done
	tail -n 200 /var/log/messages > "$d/messages.log" 2>/dev/null || true
	redact < "$CONFIG_DIR/config.yml" > "$d/config.yml" 2>/dev/null || true
	redact < /var/run/frigate/go2rtc.yaml > "$d/go2rtc.yaml" 2>/dev/null || true
	cp -R /var/run/frigate_nginx/conf "$d/nginx-conf" 2>/dev/null || true
	echo "[jail] diagnostics in $d"
}

case "${1:-}" in
install)
	setup_pkg
	install_pkgs
	make_users
	get_code
	make_venv
	install_web
	install_models
	setup_storage
	install_services
	write_config
	;;
update)
	get_code
	make_venv
	install_web
	install_models
	install_services
	write_config
	;;
selftest) cmd_selftest ;;
start) start_services ;;
restart) stop_services; start_services ;;
diag) cmd_diag ;;
*) die "usage: $0 install|update|selftest|start|restart|diag" ;;
esac
INNER_EOF
}

# ---------------------------------------------------------------------------

case "${1:-}" in
create) cmd_create ;;
update) cmd_update ;;
selftest) host_check; run_inner selftest ;;
restart) host_check; run_inner restart ;;
collect) cmd_collect ;;
status) cmd_status ;;
*)
	sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
	exit 2
	;;
esac
