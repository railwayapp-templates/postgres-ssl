#!/bin/sh
# postgis-newest-loadable.sh <major> [version-pattern]
#
# Installs, and prints, the newest PostGIS build matching the pattern (a shell
# glob, default "*") that the installed Postgres server can actually load:
# CREATE EXTENSION postgis in a throwaway single-user cluster.
#
# apt-newest-installable.sh is not enough for PostGIS. PGDG's PostGIS packages
# depend on postgresql-<major> with no minor bound, yet a build made against a
# newer minor can call server symbols an older minor lacks: on 2026-12-04
# postgresql-17-postgis-3 3.7.0+dfsg-2.pgdg13+1 (built for 17.12) installed on
# 17.11 and then failed with "undefined symbol: heap_datum_check", while the
# earlier build 3.7.0+dfsg-1.pgdg13+1 loaded. The image build of an older
# minor tag therefore tries each build, newest first, until one loads.
#
# The build that loads may have left PGDG's index, so the pick needs PGDG's
# archive (pgdg-archive-source.sh). The image build adds it before its picks;
# run on its own (the upgrade image), this script adds it for the length of
# the pick.
set -eu

major=$1
pattern=${2:-*}
pkg=postgresql-$major-postgis-3
bindir=/usr/lib/postgresql/$major/bin

scratch=$(mktemp -d)
archive_list=/etc/apt/sources.list.d/pgdg-archive.list
added_archive=""
if [ ! -e "$archive_list" ]; then
  pgdg-archive-source.sh
  added_archive=$archive_list
fi
trap 'rm -rf "$scratch" $added_archive' EXIT
chown postgres "$scratch"
gosu postgres "$bindir/initdb" -D "$scratch/data" >/dev/null

tried=""
for version in $(apt-cache madison "$pkg" | awk -F'|' '{ gsub(/ /, "", $2); if (!seen[$2]++) print $2 }'); do
  # shellcheck disable=SC2254  # the pattern is a glob on purpose
  case "$version" in
    $pattern) ;;
    *) continue ;;
  esac
  tried="$tried $version"
  apt-get install -y --allow-downgrades "$pkg=$version" "$pkg-scripts=$version" >/dev/null 2>&1 || continue
  out=$(echo "CREATE EXTENSION postgis;" | gosu postgres "$bindir/postgres" --single -D "$scratch/data" postgres 2>&1) || true
  case "$out" in
    *ERROR*|*FATAL*) echo "$pkg=$version does not load:$(printf '%s' "$out" | grep -E 'ERROR|FATAL' | head -1)" >&2 ;;
    *) printf '%s\n' "$version"; exit 0 ;;
  esac
done

echo "no build of $pkg matching '$pattern' loads on this server (tried:$tried)" >&2
apt-get purge -y "$pkg" "$pkg-scripts" >/dev/null 2>&1 || true
exit 1
