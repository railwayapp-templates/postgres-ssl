#!/bin/sh
# pgdg-archive-source.sh
#
# Adds PGDG's archive repository to apt's sources and refreshes the package
# lists, so the picks of the image build (apt-newest-installable.sh,
# postgis-newest-loadable.sh) see every build PGDG ever published.
#
# PGDG's index keeps the three newest builds of a package and prunes the rest.
# An older minor tag needs the last build made before the package was tied to
# a newer minor, and that build leaves the index three builds later. By
# 2026-12-10 the index listed PostGIS 3.7.0+dfsg-3, dfsg-2 and dfsg-1.pgdg13+2,
# none of which loads on an older minor. By 2026-12-11 it listed pgvector
# 1.0.0-1, 0.8.7-2 and 0.8.7-1.pgdg13+2, none of which installs on an older
# minor of 15, 16 or 18, and those tags stopped building. The archive
# repository keeps every build.
#
# The caller removes /etc/apt/sources.list.d/pgdg-archive.list once its picks
# and their installs are done, so the image does not carry the source. If the
# archive cannot be added or read, the picks see the live index alone.
set -eu

live_list=/etc/apt/sources.list.d/pgdg.list
archive_list=/etc/apt/sources.list.d/pgdg-archive.list

# The archive is served over https and the base image has no CA certificates.
if [ ! -e /etc/ssl/certs/ca-certificates.crt ]; then
  apt-get install -y ca-certificates >/dev/null 2>&1 \
    || echo "could not install ca-certificates; PGDG's archive will not be readable" >&2
fi

# Same key and release as the base image's own PGDG source.
if sed -E 's#https?://apt\.postgresql\.org#https://apt-archive.postgresql.org#; s#-pgdg main.*#-pgdg-archive main#' \
     "$live_list" > "$archive_list" 2>/dev/null \
   && grep -q 'apt-archive\.postgresql\.org.*-pgdg-archive main$' "$archive_list"; then
  apt-get update >/dev/null 2>&1 || echo "could not refresh the package lists with PGDG's archive; using the live index" >&2
else
  rm -f "$archive_list"
  echo "no PGDG source to derive the archive from in $live_list; using the live index" >&2
fi
