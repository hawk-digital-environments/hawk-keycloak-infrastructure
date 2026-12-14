#!/bin/bash
#
# Extracts the themes baked into the keycloak docker image into the ./theme
# directory, so they can be used as a reference when creating custom themes.
# See: https://www.keycloak.org/ui-customization/themes
#
# Inside the image the themes are bundled as jars in
#   /opt/keycloak/lib/lib/main/org.keycloak.keycloak-themes-<VERSION>.jar
# plus a "vendor" jar that contains the vendored js/css libraries. The
# contents of both are merged into ./theme, the META-INF folder and the jars
# themselves are kept in the repository root.
#
# Usage:
#   ./bin/extract-themes.sh [version]
#
# Without an argument the version is resolved from the KEYCLOAK_VERSION build
# argument of the effective docker compose configuration - so values from .env
# files and docker-compose.override.yml files are inherited as well. If a
# locally built "hawk-keycloak-dev" image exists and contains that version,
# it is used as source. Otherwise the matching upstream image is pulled from
# quay.io automatically.
#
# NOTE: the extracted files are for reference only. Don't edit them to
# customize the server - create a custom theme that extends them instead
# (see the ./themes directory). The results are not tracked by git.
set -euo pipefail

cd "$(dirname "$0")/.."

jar_dir="/opt/keycloak/lib/lib/main"


# Read the target keycloak version from the argument, or resolve it from the
# effective docker compose configuration
version="${1:-}"
if [ -z "$version" ]; then
  if ! compose_config=$(docker compose config 2>/dev/null); then
    echo "ERROR: the docker compose configuration could not be resolved:" >&2
    docker compose config 2>&1 >/dev/null | sed 's/^/       /' >&2
    exit 1
  fi
  version=$(sed -n 's/^[[:space:]]*KEYCLOAK_VERSION:[[:space:]]*//p' <<< "$compose_config" | tr -d "\"'")
fi
if [ -z "$version" ]; then
  echo "ERROR: could not resolve the KEYCLOAK_VERSION from the docker compose configuration" >&2
  echo "       Pass a version as argument, e.g. ./bin/extract-themes.sh 26.8" >&2
  exit 1
fi

# Prefer the locally built image if it contains the wanted version,
# otherwise fall back to the upstream image (docker pulls it if needed)
image="quay.io/keycloak/keycloak:${version}"
if docker image inspect hawk-keycloak-dev >/dev/null 2>&1; then
  if docker run --rm --entrypoint sh hawk-keycloak-dev \
      -c "ls ${jar_dir}/org.keycloak.keycloak-themes-${version}.jar" >/dev/null 2>&1; then
    image="hawk-keycloak-dev"
  fi
fi
echo "Extracting the themes of keycloak ${version} from image: ${image}"

# Find out which theme jars exist in the image
jar_names=$(docker run --rm --entrypoint sh "$image" -c "ls ${jar_dir}" \
  | grep '^org\.keycloak\.keycloak-themes.*\.jar$' || true)
if [ -z "$jar_names" ]; then
  echo "ERROR: no org.keycloak.keycloak-themes*.jar found in image ${image}" >&2
  exit 1
fi
main_jar=$(grep -v vendor <<< "$jar_names" || true)
vendor_jar=$(grep vendor <<< "$jar_names" || true)

# Copy the jars out of the image
tmp_dir=$(mktemp -d)
cid=$(docker create "$image")
cleanup() {
  docker rm -f "$cid" >/dev/null 2>&1 || true
  rm -rf "$tmp_dir"
}
trap cleanup EXIT
for jar in $jar_names; do
  docker cp "${cid}:${jar_dir}/${jar}" "$tmp_dir/"
done

# Extract them (unzip with a python3 fallback)
extract() {
  if command -v unzip >/dev/null; then
    unzip -q -o "$1" -d "$2"
  elif command -v python3 >/dev/null; then
    python3 -m zipfile -e "$1" "$2"
  else
    echo "ERROR: neither unzip nor python3 is available to extract the jars" >&2
    exit 1
  fi
}
extract "$tmp_dir/$main_jar" "$tmp_dir/main"
if [ -n "$vendor_jar" ]; then
  extract "$tmp_dir/$vendor_jar" "$tmp_dir/vendor"
fi

# Remove the previous extraction and outdated jars...
rm -rf theme/base theme/keycloak theme/keycloak.v2 META-INF
rm -f org.keycloak.keycloak-themes-*.jar

# ...and move everything into place: the merged theme files, the META-INF
# folder of the themes jar (keycloak-themes.json lists the registered themes)
# and the jars themselves
mkdir -p theme
cp -a "$tmp_dir/main/theme/." theme/
cp -a "$tmp_dir/main/META-INF" .
if [ -d "$tmp_dir/vendor" ]; then
  cp -a "$tmp_dir/vendor/theme/." theme/
fi
mv "$tmp_dir"/org.keycloak.keycloak-themes-*.jar .

echo ""
echo "Done. Extracted the built-in themes to ./theme:"
ls -1 theme
echo ""
echo "The jars and the META-INF folder were kept in the repository root for reference."
