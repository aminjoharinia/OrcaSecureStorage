#!/bin/bash
# Usage: tool/build.sh <version name> <dependency> <output folder> [flutter build web options]
#   tool/build.sh 2.7.1 2.7.1 build/old
#   tool/build.sh new "{path: $(cd .. && pwd)}" build/new --wasm
# Builds the app on a version of the package, in a copy of this folder.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$1 dependency=$2 out=$3; shift 3
copy=$(mktemp -d); trap 'rm -rf "$copy"' EXIT
cp -R lib web analysis_options.yaml "$copy/"
sed "s|^  orca_secure_storage:.*|  orca_secure_storage: $dependency|" pubspec.yaml > "$copy/pubspec.yaml"
(cd "$copy" && flutter pub get > /dev/null &&
  grep -A7 '^  orca_secure_storage:' pubspec.lock | grep -E 'source|version|path:' | tr -d '\n' && echo &&
  flutter build web --no-web-resources-cdn --no-wasm-dry-run --dart-define=VERSION="$version" "$@" | tail -1)
rm -rf "$out"; mkdir -p "$(dirname "$out")"; cp -R "$copy/build/web" "$out"
