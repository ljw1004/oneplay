#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
counter_file=deploy-counter.txt
if [[ ! $(<"$counter_file") =~ ^CURRENT_PROJECT_VERSION\ =\ ([1-9][0-9]*)$ ]]; then
    echo "ERROR: Expected CURRENT_PROJECT_VERSION = <positive integer> in $counter_file" >&2
    exit 1
fi
build_number=$((BASH_REMATCH[1] + 1))

npm run build
for file in dist/index.js sw.js; do
    if ! grep -q __DEPLOY_COUNTER__ "$file"; then
        echo "ERROR: __DEPLOY_COUNTER__ not found in $file" >&2
        exit 1
    fi
done

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -R dist assets "$stage/"
cp sw.js index.html manifest.json theme.css index.css privacy.html support.html "$stage/"
sed -i '' "s/__DEPLOY_COUNTER__/$build_number/g" "$stage/dist/index.js" "$stage/sw.js"
chmod -R a+rX "$stage"

# Reserve the number before the first upload so a partial deploy cannot reuse it.
sed -i '' "s/^CURRENT_PROJECT_VERSION = .*/CURRENT_PROJECT_VERSION = $build_number/" "$counter_file"
rsync --recursive --times --compress --progress --delete --perms --chmod=Du=rwx,Dgo=rx,Fu=rw,Fgo=r \
    --rsync-path="mkdir -p /mnt/disks/pod7disk/www/untome/oneplay/music && rsync" \
    "$stage/" lu@unto.me:/mnt/disks/pod7disk/www/untome/oneplay/music
# Publish the legacy redirects after their destinations are available.
rsync --times --perms --chmod=Fu=rw,Fgo=r scripts/legacy-links/{privacy,support}.html \
    lu@unto.me:/mnt/disks/pod7disk/www/untome/oneplay/
