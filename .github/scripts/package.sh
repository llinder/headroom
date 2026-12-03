#!/usr/bin/env bash
# Packs headroom and headroomd into headroom-<version>-<platform>.tar.gz, the release asset bento's Ansible installs.
# The archive is reproducible: sorted entries, owner and group 0, every mtime set to SOURCE_DATE_EPOCH, and a gzip
# header without a name or timestamp.
#
# usage: SOURCE_DATE_EPOCH=<unix time> package.sh <version> <platform> <bin dir> <out dir>
# TAR names a GNU tar (gtar on macOS).
set -euo pipefail

if [ $# -ne 4 ]; then
  echo "usage: SOURCE_DATE_EPOCH=<unix time> $0 <version> <platform> <bin dir> <out dir>" >&2
  exit 2
fi
version=$1
platform=$2
bindir=$3
outdir=$4
epoch=${SOURCE_DATE_EPOCH:?SOURCE_DATE_EPOCH must be set}
tar=${TAR:-tar}

if ! "$tar" --version 2>/dev/null | grep -q 'GNU tar'; then
  echo "$0: $tar is not GNU tar; set TAR" >&2
  exit 1
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
for bin in headroom headroomd; do
  cp "$bindir/$bin" "$stage/$bin"
  chmod 0755 "$stage/$bin"
done

mkdir -p "$outdir"
archive="$outdir/headroom-$version-$platform.tar.gz"
"$tar" -C "$stage" --format=ustar --sort=name --mtime="@$epoch" --owner=0 --group=0 --numeric-owner \
  -cf - headroom headroomd | gzip -9 -n >"$archive"

listing=$("$tar" -tzf "$archive" | LC_ALL=C sort | tr '\n' ' ')
if [ "$listing" != "headroom headroomd " ]; then
  echo "$0: $archive holds '$listing', expected exactly headroom and headroomd" >&2
  exit 1
fi
echo "$archive"
