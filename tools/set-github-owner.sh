#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# set-github-owner.sh OWNER
#
# Point the submodule URLs and the README links of this umbrella repository at
# github.com/OWNER instead of the current owner, then sync the submodule
# configuration. Run from anywhere inside the umbrella checkout. The changes
# are left uncommitted for review.
set -eu
NEW="${1:?usage: set-github-owner.sh OWNER}"
case "$NEW" in
*[!A-Za-z0-9-]* | -*) echo "invalid GitHub owner name: $NEW" >&2; exit 2 ;;
esac
TOP="$(git rev-parse --show-toplevel)"
cd "$TOP"
OLD="$(git config -f .gitmodules --get-regexp '^submodule\..*\.url$' |
	sed -n 's#.*https://github\.com/\([^/]*\)/.*#\1#p' | head -n 1)"
[ -n "$OLD" ] || { echo "no github.com submodule URL found in .gitmodules" >&2; exit 1; }
[ "$OLD" != "$NEW" ] || { echo "owner is already $NEW"; exit 0; }

for f in .gitmodules README.md; do
	sed -i "s#github\.com/$OLD/#github.com/$NEW/#g" "$f"
done
git submodule sync --recursive
echo "owner changed: $OLD -> $NEW (in .gitmodules and README.md; review with git diff)"
echo "The READMEs inside the submodules link to github.com/$OLD as well; update them in each submodule."
