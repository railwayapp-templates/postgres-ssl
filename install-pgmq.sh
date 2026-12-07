#!/bin/sh
# install-pgmq.sh <pgmq-source-tarball> <output-dir>
#
# Lays out pgmq's extension files the way its own `make install` does, with
# no build toolchain: pgmq is SQL and PL/pgSQL only (no shared library), so
# installing it is copying the control file, the install script for the
# version the control file names, and the upgrade scripts between versions.
# The output directory is then copied into the image's extension directory.
set -eu

tarball=$1
out=$2

src=$(mktemp -d)
tar -xzf "$tarball" -C "$src" --strip-components=1
ext="$src/pgmq-extension"

version=$(sed -n "s/^default_version *= *'\([^']*\)'.*/\1/p" "$ext/pgmq.control")
[ -n "$version" ] || { echo "install-pgmq: no default_version in pgmq.control" >&2; exit 1; }

mkdir -p "$out"
cp "$ext/pgmq.control" "$out/"
cp "$ext"/sql/pgmq--*--*.sql "$out/"
cp "$ext/sql/pgmq.sql" "$out/pgmq--$version.sql"
chmod 644 "$out"/*
rm -rf "$src"
echo "install-pgmq: pgmq $version, $(ls "$out" | wc -l) files"
