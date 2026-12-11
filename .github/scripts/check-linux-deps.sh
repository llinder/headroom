#!/usr/bin/env bash
# Fails unless every shared library the given binaries load comes from glibc, libstdc++6, libgcc-s1 or libsqlite3-0:
# the runtime contract for the Linux release binaries. They link the Swift runtime and Foundation statically, but the
# toolchain's static-stdlib-args.lnk links libstdc++ (for Foundation's ICU) dynamically, and libgcc_s comes with it.
# Every Ubuntu 24.04 has both, because apt depends on them.
#
# usage: check-linux-deps.sh <binary>...
set -euo pipefail

allowed='^(linux-vdso\.so\.1|ld-linux-(aarch64|x86-64)\.so\.[0-9]+|libc\.so\.6|libm\.so\.6|libpthread\.so\.0|libdl\.so\.2|librt\.so\.1|libutil\.so\.1|libresolv\.so\.2|libstdc\+\+\.so\.6|libgcc_s\.so\.1|libsqlite3\.so\.0)$'

status=0
for bin in "$@"; do
  echo "== ldd $bin"
  deps=$(ldd "$bin")
  echo "$deps"
  while read -r name _; do
    name=${name##*/}
    if ! [[ $name =~ $allowed ]]; then
      echo "::error::$bin loads $name, which is outside glibc, libstdc++6, libgcc-s1 and libsqlite3-0" >&2
      status=1
    fi
  done <<<"$deps"
  if grep -q 'not found' <<<"$deps"; then
    echo "::error::$bin has an unresolved library" >&2
    status=1
  fi
done
exit "$status"
