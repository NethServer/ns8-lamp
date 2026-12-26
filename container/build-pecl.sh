#!/bin/bash

#
# Copyright (C) 2026 Nethesis S.r.l.
# SPDX-License-Identifier: GPL-3.0-or-later
#

# Build PECL extensions that the PPA does not ship yet for a PHP version.
# Runs in the "pecl" stage of the Containerfile. The result is in /pecl-out.
# A version without a pecl-php<version>.sha256 list gets an empty /pecl-out.

set -euo pipefail

php_version="${1:?usage: build-pecl.sh <php version>}"
src_dir="$(dirname "$0")"
list="${src_dir}/pecl-php${php_version}.sha256"
out=/pecl-out

mkdir -p "${out}"
if [[ ! -f "${list}" ]]; then
    echo "No PECL list for PHP ${php_version}, nothing to build."
    exit 0
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get -y install --no-install-recommends \
    "php${php_version}-dev" "php${php_version}-xml" \
    build-essential pkg-config patch ca-certificates curl \
    libmagickwand-dev libmemcached-dev libsasl2-dev zlib1g-dev \
    libssl-dev libkrb5-dev libc-client2007e-dev

work=$(mktemp -d)
cd "${work}"

while read -r _ file; do
    curl --fail --silent --show-error --location --retry 5 --retry-delay 3 \
        --output "${file}" "https://pecl.php.net/get/${file}"
done < "${list}"
# Check every download before any of them is unpacked
cp "${list}" SHA256SUMS
sha256sum --check --strict SHA256SUMS

ini_dir="${out}/etc/php/${php_version}/mods-available"
mkdir -p "${ini_dir}"

# name  configure-flags...
build_ext() {
    local name="$1"; shift
    local tarball dir
    tarball=$(awk -v n="${name}-" 'index($2, n) == 1 {print $2}' "${list}")
    tar xzf "${tarball}"
    dir="${tarball%.tgz}"
    (
        cd "${dir}"
        if [[ -f "${src_dir}/${name}-php${php_version}.patch" ]]; then
            patch -p1 < "${src_dir}/${name}-php${php_version}.patch"
        fi
        "phpize${php_version}"
        ./configure --with-php-config="/usr/bin/php-config${php_version}" "$@"
        # A PHP API break must stop the build, not end as a warning. The flags
        # go to make only, so the configure probes keep their result.
        make -j"$(nproc)" \
            EXTRA_CFLAGS="-Werror=implicit-function-declaration -Werror=incompatible-pointer-types -Werror=int-conversion"
        make install
        make install INSTALL_ROOT="${out}"
    )
}

# memcached needs the headers of igbinary and msgpack, so they go first and
# stay in the build stage. Their priority makes them load before memcached.
write_ini() {
    printf '; priority=%s\nextension=%s.so\n' "$2" "$1" > "${ini_dir}/$1.ini"
}

# apcu first: igbinary and msgpack look for its headers to add the APCu serializer
build_ext apcu
build_ext igbinary
build_ext msgpack
build_ext imagick
build_ext imap --with-kerberos --with-imap-ssl
build_ext memcached --enable-memcached-json --enable-memcached-igbinary \
    --enable-memcached-msgpack

# Load each extension on its own with all symbols resolved at once. PHP loads
# lazily, so an undefined symbol would otherwise show up only at run time.
load_check() {
    local ext output
    local -a deps
    for ext in "$@"; do
        # memcached needs the two serializers loaded first
        deps=()
        if [[ "${ext}" == memcached ]]; then
            deps=(-d extension=igbinary -d extension=msgpack)
        fi
        # shellcheck disable=SC2016
        output=$(LD_BIND_NOW=1 "php${php_version}" -n \
            -d display_errors=1 -d display_startup_errors=1 -d error_reporting=-1 \
            "${deps[@]}" -d "extension=${ext}" \
            -r 'exit(extension_loaded($argv[1]) ? 0 : 1);' "${ext}" 2>&1) \
            || { echo "Extension ${ext} does not load: ${output}" >&2; exit 1; }
        if [[ -n "${output}" ]]; then
            echo "Extension ${ext} loads with a warning: ${output}" >&2
            exit 1
        fi
        echo "Extension ${ext}: loads with all symbols resolved"
    done
}
load_check igbinary msgpack apcu imagick imap memcached

write_ini apcu 20
write_ini igbinary 20
write_ini msgpack 20
write_ini imagick 20
write_ini imap 20
write_ini memcached 25

# Headers are for the build stage only
rm -rf "${out}/usr/include"
find "${out}" -name '*.h' -delete
