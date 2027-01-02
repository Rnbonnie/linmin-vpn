#!/usr/bin/env bash
# Package the same binaries as the desktop archive. Keep the dependencies,
# install hooks and file layout shared with the source package.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
declare pkgname pkgver pkgrel pkgdesc url install
declare -a arch license depends optdepends
# shellcheck source=/dev/null
source packaging/arch/PKGBUILD
: "${SOURCE_DATE_EPOCH:?set the release timestamp}"
export LC_ALL=C TZ=UTC
machine=$(uname -m)
[[ " ${arch[*]} " == *" $machine "* ]]
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
umask 022
bash packaging/install-tree.sh "$root" "${1:-target/release}"
install -m644 "packaging/arch/$install" "$root/.INSTALL"
{
    echo "pkgname = $pkgname"
    echo "pkgbase = $pkgname"
    echo "pkgver = $pkgver-$pkgrel"
    echo "pkgdesc = $pkgdesc"
    echo "url = $url"
    echo "builddate = $SOURCE_DATE_EPOCH"
    echo "packager = Linmin VPN <$url>"
    echo "size = $(find "$root/usr" -type f -printf '%s\n' | awk '{n+=$1} END {print n}')"
    echo "arch = $machine"
    printf 'license = %s\n' "${license[@]}"
    printf 'depend = %s\n' "${depends[@]}"
    printf 'optdepend = %s\n' "${optdepends[@]}"
} > "$root/.PKGINFO"
mkdir -p dist
out="$PWD/dist/$pkgname-$pkgver-$pkgrel-$machine.pkg.tar.zst"
(
    cd "$root"
    find usr .INSTALL .PKGINFO -exec touch -d "@$SOURCE_DATE_EPOCH" {} +
    find usr -print | sort > .files
    { printf '%s\n' .PKGINFO .INSTALL; cat .files; } > .list
    bsdtar --format=mtree --uid 0 --gid 0 --options='!all,type,uid,gid,mode,time,size,sha256' \
        -cnf - -T .list | gzip -n > .MTREE
    tar --format=gnu --owner=0 --group=0 --numeric-owner --mtime="@$SOURCE_DATE_EPOCH" \
        --no-recursion -cf - .PKGINFO .MTREE .INSTALL -T .files | zstd -q -T1 > "$out"
)
