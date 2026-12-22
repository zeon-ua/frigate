# Shared settings for Frigate's FreeBSD rc.d scripts and helpers.
#
# Sourced, not run. Every setting can be overridden in rc.conf(5) or
# /etc/rc.conf.d/frigate; see freebsd/README.md for what each one means.
# shellcheck shell=sh disable=SC2034

. /etc/rc.subr
load_rc_config frigate

: "${frigate_user:=frigate}"
: "${frigate_go2rtc_user:=go2rtc}"
: "${frigate_install_dir:=/usr/local/frigate}"
: "${frigate_python:=${frigate_install_dir}/venv/bin/python3}"
: "${frigate_web_dir:=${frigate_install_dir}/web/dist}"
: "${frigate_config_dir:=/var/db/frigate}"
: "${frigate_model_dir:=/usr/local/share/frigate/models}"
# runtime files the image keeps in /dev/shm; frame buffers are kernel POSIX
# shared memory on FreeBSD and do not live here
: "${frigate_shm_dir:=/var/run/frigate}"
: "${frigate_log_dir:=/var/log/frigate}"
: "${frigate_ffmpeg_dir:=/usr/local}"
: "${frigate_go2rtc_bin:=/usr/local/bin/go2rtc}"
: "${frigate_nginx_bin:=/usr/local/sbin/nginx}"
# space-separated dynamic modules to load; www/nginx-full builds vod as one
: "${frigate_nginx_modules:=/usr/local/libexec/nginx/ngx_http_vod_module.so}"
: "${frigate_nginx_mime_types:=/usr/local/etc/nginx/mime.types}"
: "${frigate_letsencrypt_dir:=/usr/local/etc/letsencrypt}"

frigate_libexec="${frigate_install_dir}/freebsd/libexec"
frigate_rootfs="${frigate_install_dir}/docker/main/rootfs"
frigate_nginx_runtime="/var/run/frigate_nginx"
frigate_started_marker="/var/run/frigate.started"
frigate_go2rtc_child_pidfile="/var/run/frigate_go2rtc_child.pid"

# what the Dockerfile sets for the Python app
export FRIGATE_INSTALL_DIR="${frigate_install_dir}"
export FRIGATE_CONFIG_DIR="${frigate_config_dir}"
export FRIGATE_MODEL_DIR="${frigate_model_dir}"
export FRIGATE_SHM_DIR="${frigate_shm_dir}"
export FRIGATE_LOG_DIR="${frigate_log_dir}"
export FRIGATE_FFMPEG_DIR="${frigate_ffmpeg_dir}"
export DEFAULT_FFMPEG_VERSION="8.0"
export INCLUDED_FFMPEG_VERSIONS="8.0"
export TOKENIZERS_PARALLELISM=true
export TRANSFORMERS_NO_ADVISORY_WARNINGS=1
export OPENCV_FFMPEG_LOGLEVEL=8
export PYTHONWARNINGS="ignore:::numpy.core.getlimits"
export ORT_DISABLE_TELEMETRY=1
export TF_CPP_MIN_LOG_LEVEL=3
export TF_CPP_MIN_VLOG_LEVEL=3
export TF_ENABLE_ONEDNN_OPTS=0
export AUTOGRAPH_VERBOSITY=0
export GLOG_minloglevel=3
export GLOG_logtostderr=0
export PATH="${frigate_install_dir}/venv/bin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

# Print the libavformat major version of an ffmpeg binary, probed as USER.
# usage: frigate_libavformat_major USER FFMPEG
frigate_libavformat_major()
{
	"${frigate_libexec}/run-as" "$1" / "$2" -version |
	    sed -n 's/^libavformat[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1
}
