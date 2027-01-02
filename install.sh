#!/usr/bin/env bash
# Linmin VPN installer: downloads the latest release, verifies its
# checksum and installs it for the current user. System packages and the service need authorization.
#
#   curl -fsSL https://raw.githubusercontent.com/LinCastr/linmin-vpn/main/install.sh | bash
#
# Environment:
#   LINMIN_VERSION  release tag to install (default: latest), v0.2.0 or later
#   LINMIN_USER_ONLY=1  skip package and service installation
#   PREFIX          install prefix for the programs (default: ~/.local)
set -euo pipefail

REPO="LinCastr/linmin-vpn"
PREFIX="${PREFIX:-$HOME/.local}"
VERSION="${LINMIN_VERSION:-latest}"

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Only use fixed package names and commands. Never run this script as root.
as_admin() {
  if command -v sudo >/dev/null; then
    sudo -- "$@" </dev/null
  elif command -v pkexec >/dev/null; then
    pkexec "$@" </dev/null
  else
    die "Install the listed packages as administrator, then run this installer again."
  fi
}

install_dependencies() {
  local manager package clipboard
  local -a packages missing=()
  if [[ ${XDG_SESSION_TYPE:-} == wayland || ( ${XDG_SESSION_TYPE:-} != x11 && -n ${WAYLAND_DISPLAY:-} ) ]]; then
    clipboard=wl-clipboard
  else
    clipboard=xclip
  fi

  case "$distro" in
    debian|ubuntu|linuxmint|pop)
      manager=apt-get
      packages=(libgcc-s1 libfontconfig1 libxkbcommon0 libxkbcommon-x11-0
        libx11-6 libx11-xcb1 libxcursor1 libxi6 libxrandr2 libwayland-client0
        dbus polkitd pkexec iproute2)
      ;;
    fedora)
      manager=dnf
      packages=(libgcc fontconfig libxkbcommon libxkbcommon-x11 libX11 libX11-xcb
        libXcursor libXi libXrandr libwayland-client dbus-common polkit iproute)
      ;;
    arch|manjaro|endeavouros)
      manager=pacman
      packages=(fontconfig libxkbcommon libxkbcommon-x11 libx11 libxcursor libxi
        libxrandr wayland dbus polkit iproute2)
      ;;
    *)
      warn "No automatic package setup for $distro. Installing user files only."
      user_only=1
      return
      ;;
  esac
  packages+=(hicolor-icon-theme "$clipboard")
  # Keep the existing firewall backend and its configuration.
  if ! command -v nft >/dev/null && ! command -v iptables >/dev/null &&
     [[ ! -x /usr/sbin/nft && ! -x /usr/sbin/iptables ]]; then
    packages+=(nftables)
  fi
  command -v "$manager" >/dev/null || die "Expected $manager on $distro. Use LINMIN_USER_ONLY=1 for manual setup."
  local dpkg_arch=''
  if [[ $manager == apt-get ]]; then
    dpkg_arch=$(dpkg --print-architecture 2>/dev/null || true)
  fi
  for package in "${packages[@]}"; do
    case "$manager" in
      apt-get)
        if [[ -n $dpkg_arch ]]; then
          dpkg-query -W -f='${db:Status-Status} ${Architecture}\n' "$package" 2>/dev/null |
            grep -Eq "^installed (${dpkg_arch}|all)$" && continue
        else
          dpkg-query -W -f='${db:Status-Status}\n' "$package" 2>/dev/null |
            grep -qx installed && continue
        fi
        ;;
      dnf) rpm -q "$package" >/dev/null 2>&1 && continue ;;
      pacman) pacman -Q "$package" >/dev/null 2>&1 && continue ;;
    esac
    missing+=("$package")
  done
  if (( ${#missing[@]} )); then
    say "Installing missing packages with $manager: ${missing[*]}"
    case "$manager" in
      apt-get)
        as_admin /usr/bin/apt-get update
        as_admin /usr/bin/apt-get install -y --no-remove --no-install-recommends "${missing[@]}"
        ;;
      dnf) as_admin /usr/bin/dnf install -y "${missing[@]}" ;;
      pacman) as_admin /usr/bin/pacman -S --needed --noconfirm "${missing[@]}" ;;
    esac
  fi
}

# linmin-vpnd writes its binary before the integration files. A matching
# binary alone can therefore be left behind by an interrupted installation.
service_complete() {
  local installed=/usr/local/libexec/linmin-vpn/linmin-vpnd
  local policy=polkit-1/actions/io.github.lincastr.linmin-vpn.policy
  local rules=/etc/polkit-1/rules.d
  local legacy=/etc/polkit-1/localauthority
  local want_sum have_sum
  [[ -x $installed ]] || return 1
  read -r want_sum _ < <(sha256sum "$1")
  read -r have_sum _ < <(sha256sum "$installed")
  [[ $want_sum == "$have_sum" ]] || return 1
  [[ -s /etc/systemd/system/linmin-vpnd.service &&
     -s /usr/local/share/dbus-1/system-services/io.github.lincastr.LinminVpn1.service &&
     -s /etc/dbus-1/system.d/io.github.lincastr.LinminVpn1.conf &&
     -s /etc/NetworkManager/conf.d/90-linmin-vpn.conf &&
     ( -s /usr/share/$policy || -s /usr/local/share/$policy ) ]] || return 1
  # Some distributions restrict access to Polkit rules. Do not repeatedly
  # prompt for authorization just because the user cannot inspect them.
  if [[ -x $rules ]]; then
    [[ -s $rules/50-linmin-vpn.rules ]] || return 1
  elif [[ ! -d /etc/polkit-1 || ( -x /etc/polkit-1 && ! -d $rules ) ]]; then
    return 1
  fi
  if [[ -x $legacy/50-local.d ]]; then
    [[ -s $legacy/50-local.d/linmin-vpn.pkla ]] || return 1
  elif [[ -x $legacy && ! -d $legacy/50-local.d ]]; then
    return 1
  fi
  return 0
}

# Desktop entries decode string escapes before parsing the quoted Exec
# argument. Keep the path out of sed replacement syntax and escape both layers.
write_launcher() {
  local template=$1 executable=$2 line char i
  local escaped='' launcher=''
  # GIO checks the executable path before expanding %% to a literal %.
  # Pass such paths as an argument so that check sees a fixed executable.
  if [[ $executable == *%* ]]; then
    launcher='/usr/bin/env '
  fi
  for ((i=0; i<${#executable}; i++)); do
    char=${executable:i:1}
    case "$char" in
      \\) escaped+="$char$char$char$char" ;;
      '"'|'$'|'`') escaped+="\\\\$char" ;;
      '%') escaped+='%%' ;;
      $'\n') escaped+='\n' ;;
      $'\r') escaped+='\r' ;;
      $'\t') escaped+='\t' ;;
      *) escaped+=$char ;;
    esac
  done
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == Exec=* ]]; then
      printf 'Exec=%s"%s"\n' "$launcher" "$escaped"
    else
      printf '%s\n' "$line"
    fi
  done <"$template"
}

# Parse the whole installer before changing anything when piped into bash.
main() {
  case "$(uname -s)" in
    Linux) ;;
    Darwin) die "Use the macOS app bundle. See https://github.com/$REPO#macos-experimental" ;;
    *) die "This installer requires Linux." ;;
  esac
  user_only=${LINMIN_USER_ONLY:-0}
  [[ $user_only == 0 || $user_only == 1 ]] || die "LINMIN_USER_ONLY must be 0 or 1."
  distro=unknown
  if [[ -r /etc/os-release ]]; then
    # shellcheck source=/dev/null
    distro=$(source /etc/os-release; printf '%s' "${ID:-unknown}")
  fi
  case "$distro" in
    nixos) die "Enable programs.linmin-vpn in the NixOS module. See https://github.com/$REPO#nix-and-nixos" ;;
    openwrt) die "Use the OpenWrt musl build. See https://github.com/$REPO/tree/main/packaging/openwrt" ;;
  esac
  glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null || true)
  if [[ ! $glibc =~ ^glibc[[:space:]]+([0-9]+)\.([0-9]+) ]] ||
     (( BASH_REMATCH[1] < 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] < 35) )); then
    die "The desktop archive requires glibc 2.35 or later."
  fi
  [[ $(getconf LONG_BIT) == 64 ]] || die "A 64-bit userspace is required."
  arch=$(uname -m)
  case "$arch" in
    x86_64|aarch64) ASSET="linmin-vpn-$arch.tar.gz" ;;
    *) die "only x86_64 and aarch64 builds are published." ;;
  esac
  [ "$(id -u)" -ne 0 ]          || die "run as your normal user, not root."
  command -v curl >/dev/null    || die "curl is required."
  command -v sha256sum >/dev/null || die "sha256sum is required."
  command -v tar >/dev/null     || die "tar is required."

  if [ "$VERSION" = "latest" ]; then
    BASE="https://github.com/${REPO}/releases/latest/download"
  else
    BASE="https://github.com/${REPO}/releases/download/${VERSION}"
  fi

  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT

  say "Downloading Linmin VPN (${VERSION})"
  curl --proto =https --proto-redir =https -fsSL "${BASE}/${ASSET}" -o "${tmp}/${ASSET}" ||
    die "could not download ${BASE}/${ASSET}"
  curl --proto =https --proto-redir =https -fsSL "${BASE}/${ASSET}.sha256" -o "${tmp}/${ASSET}.sha256" ||
    die "could not download ${BASE}/${ASSET}.sha256"

  say "Verifying checksum"
  read -r digest filename < "${tmp}/${ASSET}.sha256"
  [[ $filename == "$ASSET" && $digest =~ ^[[:xdigit:]]{64}$ ]] || die "unexpected checksum file"
  (cd "$tmp" && printf '%s  %s\n' "$digest" "$ASSET" | sha256sum -c - >/dev/null) || die "checksum mismatch, aborting."
  tar --extract --gzip --no-same-owner --file "${tmp}/${ASSET}" --directory "$tmp"
  new="${tmp}/linmin-vpn"

  say "Detected $distro ($arch)"
  if [[ $user_only == 0 ]]; then
    if [[ -e /run/ostree-booted ]]; then
      warn "Immutable system detected. Use the Flatpak instructions for host integration."
      user_only=1
    else
      install_dependencies
    fi
  fi

  bin_dir="${PREFIX}/bin"
  app_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
  icon_dir="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps"
  lib_dir="${PREFIX}/lib/linmin-vpn"
  mkdir -p "$bin_dir" "$lib_dir" "$app_dir" "$icon_dir"

  say "Installing to ${PREFIX}"
  install -m 0755 "${new}/lib/linmin-vpn/linmin-supervisor" "${new}/lib/linmin-vpn/linmin-vpnd" "$lib_dir/"
  install -m 0755 "${new}/bin/linmin-vpn" "${bin_dir}/linmin-vpn"
  install -m 0644 "${new}/share/icons/hicolor/256x256/apps/linmin-vpn.png" "$icon_dir/"
  write_launcher "$new/share/applications/linmin-vpn.desktop" "$bin_dir/linmin-vpn" >"$tmp/linmin-vpn.desktop"
  install -m 0644 "$tmp/linmin-vpn.desktop" "$app_dir/"
  if command -v update-desktop-database >/dev/null; then
    update-desktop-database "$app_dir" 2>/dev/null || true
  fi
  if command -v gtk-update-icon-cache >/dev/null; then
    gtk-update-icon-cache -q "${icon_dir%/256x256/apps}" 2>/dev/null || true
  fi

  if [[ $user_only == 1 ]]; then
    warn "Manage dependencies and the network service manually."
    command -v pkexec >/dev/null || warn "Missing pkexec (Polkit)."
    command -v ip >/dev/null || warn "Missing ip (iproute2)."
    command -v wl-copy >/dev/null || command -v xclip >/dev/null || warn "Missing wl-clipboard or xclip."
  elif [[ ! -d /run/systemd/system || ! -c /dev/net/tun ]]; then
    warn "VPN connections require systemd and /dev/net/tun. Service setup deferred."
  elif [[ -e /usr/lib/linmin-vpn/linmin-vpnd ]]; then
    say "Keeping the network service managed by your distribution."
  elif ! service_complete "$lib_dir/linmin-vpnd"; then
    say "Installing the network service with Polkit"
    "$bin_dir/linmin-vpn" install-service </dev/null ||
      die "Client installed. Run '$bin_dir/linmin-vpn install-service' with a graphical Polkit agent."
  fi

  case ":$PATH:" in
    *":${bin_dir}:"*) ;;
    *) warn "${bin_dir} is not in your PATH; add it to run 'linmin-vpn' from a terminal." ;;
  esac

  say "Done. Run 'linmin-vpn' (or open it from your app menu)."
}

main
