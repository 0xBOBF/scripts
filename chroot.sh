#!/bin/bash
# This script will set up the bind mounts and overlayfs for the chroot 
# environment and chroot you into said environment. When you exit the 
# chroot this script will also clean up the binds and overlayfs behind it.
#
# Starting with a fresh build environment is as simple as wiping the
# "changes" directory and starting over. This can be done manually,
# or with the '-r' command line switch.
#
# Updates:
#
# Added functionality to auto check and update the rootfs layer, if 
# an update is available on the mirror (at the user's prompting). This
# eases maintenance of the clean base layer.
#
# Added functionality to use a common/shared home directory for root.
# This shared directory is called "root-home", and gets bind mounted
# to the chroot directory. This allows keeping a persistent home dir
# for root between wipes of the changes directory.
#
# Added functionality for namespace separation of commands, and processing
# of command line switches. This allows one script to manage a number of
# various Slackware chroot environments.
#
# NOTE: This script expects to have separate rootfs installs of Slackware
# in the same directory that this script is run from. If these are empty or
# missing, this script will check the local mirror supplied at MIRROR_BASE
# for a Slackware tree that can be used to install a rootfs and ask to set
# one up for the user if a mirror is found. This means you should have a 
# local mirror available to run this script, as it's not set up to use remote
# mirrors. Also note that a default is already set in this script on the 
# MIRROR_BASE line. Feel free to adjust to your system.

set -euo pipefail

# These *could* be set to make a default option. Left unset for now,
# forcing these to be specified on the command line options:
SLACK_TYPE="${SLACK_TYPE:-}"
SLACK_VERSION="${SLACK_VERSION:-}"

# A local Slackware mirror for installing/updating the Slackware rootfs.
# This is the base directory. Below this should be Slackware trees in the 
# standard format and names, e.g. 'slackware64-current' or 'slackware64-15.0':
MIRROR_BASE="${MIRROR_BASE:-/mnt/nfs/mirror}"

# Clears the upper layer of the overlayfs if this is set: 
RESET_CHANGES="${RESET_CHANGES:-0}"

# Error/Help text:
usage() {
  cat << EOF
Usage: $(basename "$0") -t <type> -v <version> [OPTIONS]

Required Arguments:
  -t, --type <type>       Architecture type: 'slackware' (32-bit) or 'slackware64' (64-bit)
  -v, --version <ver>     Slackware version: '15.0' or 'current'

Optional Arguments:
  -m, --mirror <path>     Base directory containing Slackware mirrors (default: $MIRROR_BASE)
                          The target '<type>-<ver>' directory will be appended automatically
  -r, --reset-changes     Wipe the OverlayFS upper/work directories before entering
  -h, --help              Show this help message

Valid Combinations:
  $(basename "$0") -t slackware   -v 15.0
  $(basename "$0") -t slackware64 -v 15.0
  $(basename "$0") -t slackware   -v current
  $(basename "$0") -t slackware64 -v current
EOF
  exit "${1:-0}"
}

# Only parse CLI arguments on initial invocation (before entering user namespace):
if [[ "${IN_USERNS:-0}" != "1" ]]; then
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--type)          SLACK_TYPE="${2:-}"; shift 2 ;;
      -v|--version)       SLACK_VERSION="${2:-}"; shift 2 ;;
      -m|--mirror)        MIRROR_BASE="${2:-}"; shift 2 ;;
      -r|--reset-changes) RESET_CHANGES=1; shift ;;
      -h|--help)          usage 0 ;;
      *) echo "Error: Unknown option '$1'" >&2; usage 1 ;;
    esac
  done

  # Enforce that both -t and -v are explicitly supplied
  if [[ -z "$SLACK_TYPE" || -z "$SLACK_VERSION" ]]; then
    echo "Error: Both -t (--type) and -v (--version) must be specified." >&2
    usage 1
  fi

  # Validate against the 4 allowed combinations. These will need updating 
  # once newer mirrors come along, e.g. '16.0':
  case "$SLACK_TYPE" in
    slackware|slackware64) ;;
    *)
      echo "Error: Invalid type '$SLACK_TYPE'. Must be 'slackware' or 'slackware64'." >&2
      usage 1
      ;;
  esac

  case "$SLACK_VERSION" in
    15.0|current) ;;
    *)
      echo "Error: Invalid version '$SLACK_VERSION'. Must be '15.0' or 'current'." >&2
      usage 1
      ;;
  esac

  # Strip any trailing slash from MIRROR_BASE:
  MIRROR_BASE="${MIRROR_BASE%/}"

  export SLACK_TYPE SLACK_VERSION MIRROR_BASE RESET_CHANGES

  # Re-launch inside an unprivileged user + mount + PID namespace:
  exec env IN_USERNS=1 unshare \
    --user \
    --map-auto \
    --map-root-user \
    --mount \
    --pid \
    --fork \
    --propagation private \
    "$0"
fi

SLACK_STRING="$SLACK_TYPE-$SLACK_VERSION"
SLACK_MIRROR="$MIRROR_BASE/$SLACK_STRING"

# Use linux32 for 32-bit Slackware on 64-bit hosts:
if [[ "$SLACK_TYPE" == "slackware" ]]; then
  ARCH_WRAP="linux32"
else
  ARCH_WRAP=""
fi

# The base directory where we keep the overlayfs structure. 
# Default is pwd, so run this script in the same directory where you 
# want your rootfs/changes/work/chroot/root-home directories stored:
BASEDIR="$(pwd)"

ROOTFS="$BASEDIR/$SLACK_STRING-rootfs"
CHANGES="$BASEDIR/$SLACK_STRING-changes"
WORKDIR="$BASEDIR/.$SLACK_STRING-work"
CHROOT="$BASEDIR/.$SLACK_STRING-chroot"
LOCAL_MIRROR="/mnt/local-mirror"
SHARED_ROOT_HOME_DIR="$BASEDIR/$SLACK_STRING-root-home"

# Mount a private writable tmpfs over /run/lock:
mount -t tmpfs tmpfs /run/lock

# Set a cleanup function trap for exits from here on out.
# Note that mounts should be automatically cleaned up when
# the mount namespace is exited, so that isnt 'trapped':
cleanup() {
  rm -f "$ROOTFS/upgradepkg.sh"
}
trap cleanup EXIT

# For user convenience, we can clean up the upper directory of the overlayfs
# for them, with additional options to back out if needed:
if [[ "$RESET_CHANGES" -eq 1 ]]; then
  echo "WARNING: You requested to reset OverlayFS changes for '$SLACK_STRING'."
  echo "  Target upperdir: $CHANGES"
  echo "  Target workdir:  $WORKDIR"
  read -rp "Are you sure you want to permanently delete these directories? (y/n): " CONFIRM_RESET
  if [[ "$CONFIRM_RESET" =~ ^[Yy]$ ]]; then
    rm -rf "$CHANGES" "$WORKDIR"
    echo "OverlayFS changes reset."
  else
    echo "Reset aborted. Exiting."
    exit 1
  fi
fi

# Make all the directories for the overlayfs, chroot, and root-home:
for dir in "$BASEDIR" "$ROOTFS" "$CHANGES" "$WORKDIR" "$CHROOT" "$CHANGES/root" "$SHARED_ROOT_HOME_DIR"; do
  mkdir -p "$dir"
done

# Install the rootfs if empty:
if [[ -z "$(ls -A "$ROOTFS")" ]]; then
  echo "The root filesystem '$ROOTFS' is empty."
  if [[ -d "$SLACK_MIRROR" ]]; then
    echo "Local mirror found at: '$SLACK_MIRROR'"
    ls "$SLACK_MIRROR"
    read -rp "Install base system ($SLACK_STRING) from this mirror? (y/n): " ANSWER
    if [[ "$ANSWER" =~ ^[Yy]$ ]]; then
      /sbin/installpkg --terse --root "$ROOTFS" "${SLACK_MIRROR}/*/*.t?z" || true
      /sbin/ldconfig -r "$ROOTFS"
    else
      exit 0
    fi
  else
    echo "Slackware mirror '$SLACK_MIRROR' not found." >&2
    exit 1
  fi
fi

# Exit if the root filesystem isn't installed properly for chroot:
for req in bin etc usr var; do
  if [[ ! -d "$ROOTFS/$req" ]]; then
    echo "Error: '$ROOTFS' does not appear to be a valid root filesystem." >&2
    exit 1
  fi
done
mkdir -p "$ROOTFS"/{dev,sys,proc}

# Check for updates on the mirror for the rootfs. We do this by
# passing scripts written using heredocs and running them from
# withing the chroot environment:
mkdir -p "$ROOTFS$LOCAL_MIRROR"
echo "Checking for rootfs updates ($SLACK_STRING)..."
mount --bind "$SLACK_MIRROR" "$ROOTFS$LOCAL_MIRROR"

run_upgrade_check() {
  local pkg_glob="$1"
  local label="$2"

  cat << EOF > "$ROOTFS/upgradepkg.sh"
#!/bin/bash
shopt -s globstar nullglob extglob
pkgs=($pkg_glob)
[[ \${#pkgs[@]} -eq 0 ]] && exit 0
/sbin/upgradepkg --install-new --dry-run "\${pkgs[@]}" 2>&1 | grep -E 'would (upgrade|install)|^(Upgrading|Installing) ' || true
EOF
  chmod +x "$ROOTFS/upgradepkg.sh"

  local pending
  pending=$($ARCH_WRAP chroot "$ROOTFS" /upgradepkg.sh)
  local count
  count=$(echo "$pending" | sed '/^$/d' | wc -l)

  if [[ "$count" -gt 0 ]]; then
    echo "There are $count $label available."
    read -rp "Update rootfs now? (y/n): " ANSWER
    if [[ "$ANSWER" =~ ^[Yy]$ ]]; then
      cat << EOF > "$ROOTFS/upgradepkg.sh"
#!/bin/bash
shopt -s globstar nullglob extglob
#pkgs=($pkg_glob)
#/sbin/upgradepkg --install-new --terse "${pkgs[@]}" || true
/sbin/upgradepkg --install-new --terse $pkg_glob || true
EOF
      $ARCH_WRAP chroot "$ROOTFS" /upgradepkg.sh
    fi
  else
    echo "No $label found."
  fi
}

# If there are packages in the /patches directory on the mirror, check if 
# any patches should be applied, i.e. keep a slackware-stable rootfs up to date:
if [[ -d "$SLACK_MIRROR/patches/packages" ]]; then
  run_upgrade_check "$LOCAL_MIRROR/patches/packages/*.t?z $LOCAL_MIRROR/patches/packages/!(old-linux-*)/*.t?z" "patches"
fi

# Also check if upgradepkg can update anything against the main package tree,
# i.e. keep slackware-current rootfs up to date:
if [[ "$SLACK_VERSION" == "current" ]]; then
  run_upgrade_check "$LOCAL_MIRROR/$SLACK_TYPE/*/*.t?z" "package upgrades"
fi

rm -f "$ROOTFS/upgradepkg.sh"
umount "$ROOTFS$LOCAL_MIRROR"

# Mount the overlayfs.
# Note: we are in the user/pid/mount namespace at this point:
mount -t overlay overlay \
  -o "lowerdir=$ROOTFS,upperdir=$CHANGES,workdir=$WORKDIR,userxattr" \
  "$CHROOT"

# Mount /proc:
mount -t proc proc "$CHROOT/proc"

# Bind mount /sys and /dev with recursive bind and
# rslave to prevent umounts from propegating back:
for fs in sys dev; do
  mount --rbind "/$fs" "$CHROOT/$fs"
  mount --make-rslave "$CHROOT/$fs"
done

# Mount /dev/shm in case it's needed:
mount -t tmpfs tmpfs "$CHROOT/dev/shm"

# Copy resolv.conf for network connections:
cp -L /etc/resolv.conf "$CHROOT/etc/resolv.conf" 2>/dev/null || true

# Mount the local mirror so it's accessible in the chroot:
mount --bind "$SLACK_MIRROR" "$CHROOT$LOCAL_MIRROR"

# Mount a persistent /root directory to carry scripts/tools through
# overlayfs/upper directory in root's $HOME directory:
mount --bind "$SHARED_ROOT_HOME_DIR" "$CHROOT/root"

# Set a color-coded PS1 prompt inside the chroot via /etc/profile.d/:
mkdir -p "$CHROOT/etc/profile.d"
if [[ "$SLACK_VERSION" == "current" ]]; then
  PROMPT_COLOR='\[\033[01;35m\]' # Bold Magenta for -current
else
  PROMPT_COLOR='\[\033[01;32m\]' # Bold Green for 15.0
fi

cat << EOF > "$CHROOT/etc/profile.d/chroot-prompt.sh"
export PS1="${PROMPT_COLOR}[${SLACK_STRING}]\[\033[00m\] \[\033[01;34m\]\w\[\033[00m\] # "
EOF
chmod +x "$CHROOT/etc/profile.d/chroot-prompt.sh"

# Enter the chroot environment:
printf "You are now in the '%s' rootless chroot build environment.\nType 'exit' when you are done.\n" "$SLACK_STRING"
env -i HOME=/root TERM="$TERM" PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin \
  $ARCH_WRAP chroot "$CHROOT" /bin/bash -c 'cd "$HOME" && exec /bin/bash -l' 

# All done. Grab packages from the changes/tmp directory, or wherever they are built under
# the changes directory, clean up 'changes' and start fresh again as needed.
