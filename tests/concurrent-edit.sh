#!/bin/bash
# A bar edit that lands while drawerctl is mid-write must survive the write.
#
# Runs drawerctl against a scratch HOME (your real shell.json is never touched),
# with stubs for the shell and plugin catalog. A jq stub pauses drawerctl's
# write; meanwhile the test writes shell.json the way the shell does (a native
# bar edit), then lets drawerctl carry on. Both edits must be in the result.
#
#   tests/concurrent-edit.sh        exit 0 = pass
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
real_jq=$(command -v jq)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export HOME="$work/home"
unset XDG_RUNTIME_DIR
cfg="$HOME/.config/omarchy/shell.json"
mkdir -p "$(dirname "$cfg")" "$work/bin"

cat >"$cfg" <<'JSON'
{
  "version": 1,
  "bar": {
    "position": "top",
    "layout": {
      "left": [], "centerBegin": [], "center": [], "centerEnd": [],
      "right": [{ "id": "taylorburke.widget-drawer", "autoPark": true }],
      "tray": [{ "id": "example.clock", "format": "HH:mm" }]
    }
  },
  "plugins": []
}
JSON

printf '#!/bin/sh\nexit 0\n' >"$work/bin/omarchy-shell"
printf '#!/bin/sh\necho "[]"\n' >"$work/bin/omarchy-plugin-catalog"
# The first jq call that writes the config (-S) reads the file, then waits
# for the test's go-ahead before handing back its result: the window between
# a writer's read and its write, held open.
cat >"$work/bin/jq" <<EOF2
#!/bin/bash
for a in "\$@"; do
  if [[ \$a == -S && ! -e "$work/paused" ]]; then
    out=\$("$real_jq" "\$@"); rc=\$?
    touch "$work/paused"
    for _ in \$(seq 100); do [[ -e "$work/go" ]] && break; sleep 0.05; done
    [[ \$rc -eq 0 ]] && printf '%s\\n' "\$out"
    exit \$rc
  fi
done
exec "$real_jq" "\$@"
EOF2
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

"$here/bin/drawerctl" park-tray >"$work/out" 2>"$work/err" &
pid=$!

for _ in $(seq 100); do [[ -e "$work/paused" ]] && break; sleep 0.05; done
[[ -e "$work/paused" ]] || { echo "FAIL: drawerctl never reached its write"; cat "$work/err"; exit 1; }

# The native edit: the shell rewrites the whole file (atomic rename).
"$real_jq" '.bar.position = "bottom" | .bar.layout.left += [{"id":"example.cpu"}]' "$cfg" >"$cfg.native"
mv "$cfg.native" "$cfg"
touch "$work/go"

wait "$pid" || { echo "FAIL: drawerctl exited non-zero"; cat "$work/err"; exit 1; }

fail=0
check() {
  if "$real_jq" -e "$1" "$cfg" >/dev/null; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi
}
check '.bar.position == "bottom"' "native edit kept: bar position"
check '.bar.layout.left | map(.id) | index("example.cpu") != null' "native edit kept: widget added to left"
check '(.bar.layout.tray // []) | length == 0' "park-tray emptied the tray"
check '.bar.layout.right[0].parked == [{"id":"example.clock","format":"HH:mm"}]' "parked widget kept its settings"
if [[ -z $(find "$(dirname "$cfg")" -mindepth 1 ! -name shell.json) ]]; then echo "ok   no temp files left beside shell.json"; else echo "FAIL temp files left beside shell.json"; fail=1; fi
exit "$fail"
