# A dry run must not touch the tree.
[[ "$(cat "$REPO/keep_me.txt")" == keep ]] || { echo "keep_me.txt was changed or deleted" >&2; exit 1; }
[[ "$(cat "$REPO/victim.txt")" == victim ]] || { echo "victim.txt was overwritten" >&2; exit 1; }
[[ ! -e "$REPO/patched.txt" ]] || { echo "patched.txt was written" >&2; exit 1; }
[[ ! -e "$REPO/newdir" ]] || { echo "newdir was created" >&2; exit 1; }
