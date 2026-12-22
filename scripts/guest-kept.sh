#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# The guest's test programs (tests/guest, tests/abi) that CI takes instead of building them on a
# Mac runner of GitHub's, of which there are too few: built on a developer's Mac, run on its XNU
# against the kept records, and kept on the prerelease `ci-guest` under a key of all they are
# made from (.github/workflows/test.yml).
#   scripts/guest-kept.sh key             that key, of the commit checked out
#   scripts/guest-kept.sh fetch           the programs kept under it -> build/guest; fails with none
#   scripts/guest-kept.sh publish         on a Mac: builds, tests and keeps them (needs gh)
set -e
cd "$(dirname "$0")/.."
repo=${GITHUB_REPOSITORY:-everettjf/carryseed}

key() {
  # git's own list of those files (path, mode, content), so that a renamed source is another key
  # as a changed one is: a program is named after its source. The installer's headers are what
  # tests/guest/installtxn.m tests, and it includes them; a test that includes a file from
  # elsewhere needs that file named here.
  inputs=$(git ls-tree -r HEAD -- tests/guest tests/abi guest/installer scripts/build-guest.sh \
    scripts/test-abi.sh scripts/abi-compare.py | awk -F'\t' '$2 !~ /^guest\/installer\// || $2 ~ /\.h$/')
  [ -n "$inputs" ]
  echo "guest-$(printf '%s\n' "$inputs" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)"
}

case "$1" in
key) key ;;
fetch)
  k=$(key)
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  gh release download ci-guest --repo "$repo" --pattern "$k.tgz" --dir "$dir"
  mkdir -p build/guest
  tar xzf "$dir/$k.tgz" -C build/guest
  echo "took $k"
  ;;
publish)
  [ "$(uname -sm)" = "Darwin arm64" ] || { echo "guest-kept.sh publish: needs a Mac with Apple silicon" >&2; exit 1; }
  dirty=$(git status --porcelain -- tests/guest tests/abi guest/installer scripts)
  [ -z "$dirty" ] || { echo "guest-kept.sh publish: commit these first:" >&2; echo "$dirty" >&2; exit 1; }
  k=$(key)
  if gh release view ci-guest --repo "$repo" --json assets -q '.assets[].name' 2>/dev/null | grep -qx "$k.tgz"; then
    echo "$k is kept already"
    exit 0
  fi
  mkdir -p build/host
  xcrun --sdk macosx clang -w -fobjc-arc -framework Foundation tests/guest/installtxn.m -o build/host/install-transaction
  build/host/install-transaction 2>/dev/null
  rm -rf build/guest
  scripts/build-guest.sh
  rm -rf build/guest/*.dSYM
  scripts/test-abi.sh xnu
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  tar czf "$dir/$k.tgz" -C build/guest .
  gh release view ci-guest --repo "$repo" >/dev/null 2>&1 ||
    gh release create ci-guest --repo "$repo" --prerelease --latest=false --title "CI: the guest's test programs" \
      --notes "Carryseed's own test programs (tests/guest, tests/abi), built and run on a Mac by scripts/guest-kept.sh for the Test workflow. Nothing to install: Carryseed itself is at https://github.com/everettjf/carryseed/releases/latest"
  gh release upload ci-guest "$dir/$k.tgz" --repo "$repo"
  ;;
*) sed -n '4,13p' "$0" >&2; exit 2 ;;
esac
