#!/bin/bash
# drawerctl's commit() retry paths, against a scratch HOME (your real
# shell.json is never touched):
#   1. a snapshot copied mid-save (half a file) is retried, not reported,
#      even when the writer pauses so the half file looks settled; a file
#      that stays invalid is reported (exit 1)
#   2. a file that never stops changing gives up with "kept changing"
#      (exit 75, temporary), leaving shell.json as the other writer left it
#   3. `adopt <json>` as a 1.1.0 widget calls it still parks the widget
#   4. shell.json caught empty mid-save is retried, never replaced by defaults
#   5. a real error on a stable file is reported and the file left alone
#   6. temp files left by a killed run are cleared
#   7. a file mid-save on every attempt is temporary (exit 75)
#   8. with nothing to change, shell.json isn't rewritten
#
#   tests/commit-retries.sh        exit 0 = pass
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
real_jq=$(command -v jq)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export HOME="$work/home"
cfg="$HOME/.config/omarchy/shell.json"
mkdir -p "$(dirname "$cfg")" "$work/bin"
printf '#!/bin/sh\nexit 0\n' >"$work/bin/omarchy-shell"
printf '#!/bin/sh\necho "[]"\n' >"$work/bin/omarchy-plugin-catalog"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

fresh() {
  cat >"$cfg" <<'JSON'
{
  "version": 1,
  "bar": {
    "layout": {
      "left": [{ "id": "example.cpu", "warn": 90 }], "centerBegin": [], "center": [], "centerEnd": [],
      "right": [{ "id": "taylorburke.widget-drawer" }]
    }
  },
  "plugins": []
}
JSON
  rm -f "$work/state"
}

# $1 = what the jq stub does on each write (-S) call, before the real jq runs.
stub() {
  cat >"$work/bin/jq" <<EOF
#!/bin/bash
for a in "\$@"; do
  if [[ \$a == -S ]]; then
    n=\$(( \$(cat "$work/state" 2>/dev/null || echo 0) + 1 )); echo \$n >"$work/state"
    $1
    break
  fi
done
exec "$real_jq" "\$@"
EOF
  chmod +x "$work/bin/jq"
}

fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
check() { if "$real_jq" -e "$1" "$cfg" >/dev/null 2>&1; then ok "$2"; else bad "$2"; fi; }
no_temps() {
  if [[ -z $(find "$(dirname "$cfg")" -mindepth 1 ! -name shell.json) ]]; then ok "$1: no temp files left"; else bad "$1: temp files left"; fi
}

# 1. Torn read: a writer that doesn't rename has written half the file and
# paused (so it reads the same twice); it finishes ~0.4 s later.
fresh
cp "$cfg" "$work/whole"
head -c 60 "$work/whole" >"$cfg"
stub ":"
( sleep 0.4; cp "$work/whole" "$cfg" ) &
if "$here/bin/drawerctl" park example.cpu 2>"$work/err"; then ok "torn read: retried and parked"; else bad "torn read: drawerctl failed: $(cat "$work/err")"; fi
wait
check '.bar.layout.right[0].parked == [{"id":"example.cpu","warn":90}]' "torn read: parked with settings"
check '.bar.layout.left == []' "torn read: removed from the bar"
no_temps "torn read"

# 1b. Still invalid on every attempt: a broken shell.json is a real error.
fresh
echo '{ "version": 1, "bar": ' >"$cfg"
cp "$cfg" "$work/before"
rc=0; "$here/bin/drawerctl" park example.cpu 2>"$work/err" || rc=$?
[[ $rc -eq 1 ]] && grep -q "isn't valid JSON" "$work/err" && ok "invalid file: reported, exit 1" || bad "invalid file: rc=$rc $(cat "$work/err")"
cmp -s "$cfg" "$work/before" && ok "invalid file: left alone" || bad "invalid file: changed"
no_temps "invalid file"

# 2. Never settles: another writer changes the file during every attempt.
fresh
stub "\"$real_jq\" --arg n \"\$n\" '.other = \$n' '$cfg' >'$cfg.w' && mv '$cfg.w' '$cfg'"
rc=0; "$here/bin/drawerctl" park example.cpu 2>"$work/err" || rc=$?
[[ $rc -eq 75 ]] && grep -q "kept changing" "$work/err" && ok "never settles: 'kept changing', exit 75" || bad "never settles: rc=$rc $(cat "$work/err")"
check ".bar.layout.left == [{\"id\":\"example.cpu\",\"warn\":90}] and .other == \"$(cat "$work/state")\"" "never settles: other writer's last edit kept, no park applied"
no_temps "never settles"

# 3. A 1.1.0 widget, still loaded after an upgrade, passes the entry in argv.
fresh
stub ":"
"$here/bin/drawerctl" adopt '{"id":"example.gone","k":1}' </dev/null 2>"$work/err" && ok "1.1.0 adopt: accepted" || bad "1.1.0 adopt: $(cat "$work/err")"
check '.bar.layout.right[0].parked == [{"id":"example.gone","k":1}]' "1.1.0 adopt: parked with settings"
echo '{"id":"example.piped","k":2}' | "$here/bin/drawerctl" adopt 2>"$work/err" && ok "stdin adopt: accepted" || bad "stdin adopt: $(cat "$work/err")"
check '.bar.layout.right[0].parked | map(.id) == ["example.gone","example.piped"]' "stdin adopt: parked"

# 4. Empty mid-save: an in-place writer has truncated shell.json and is about
# to write it back. drawerctl must wait for it, not work from the defaults.
fresh
"$real_jq" '.marker = "mine"' "$cfg" >"$work/whole"
: >"$cfg"
stub ":"
( sleep 0.05; cp "$work/whole" "$cfg" ) &
if "$here/bin/drawerctl" park example.cpu 2>"$work/err"; then ok "empty mid-save: waited and parked"; else bad "empty mid-save: $(cat "$work/err")"; fi
wait
check '.marker == "mine" and .bar.layout.right[0].parked == [{"id":"example.cpu","warn":90}]' "empty mid-save: user's config kept, not defaults"
no_temps "empty mid-save"

# 5. A real error on a stable file: reported, exit non-zero, file untouched.
fresh
cp "$cfg" "$work/before"
rc=0; "$here/bin/drawerctl" park example.missing 2>"$work/err" || rc=$?
[[ $rc -eq 1 ]] && grep -q "example.missing is not on the bar" "$work/err" && ok "stable error: jq's message shown, exit 1" || bad "stable error: rc=$rc $(cat "$work/err")"
cmp -s "$cfg" "$work/before" && ok "stable error: shell.json unchanged" || bad "stable error: shell.json changed"
no_temps "stable error"

# 6. Leftovers from a killed run are cleared once they're over a minute old.
fresh
echo stale >"$(dirname "$cfg")/.shell.json.new.KILLED"
touch -d '2 minutes ago' "$(dirname "$cfg")/.shell.json.new.KILLED"
"$here/bin/drawerctl" park example.cpu 2>"$work/err" || bad "stale temps: park failed: $(cat "$work/err")"
no_temps "stale temps"

# 7. Always mid-save: the file is half-written (differently) on every attempt.
# That's temporary (exit 75, the widget retries), not "fix your JSON".
fresh
cp "$cfg" "$work/whole"
stub ":"
( for i in $(seq 60); do head -c $((40 + i)) "$work/whole" >"$cfg"; sleep 0.03; done; cp "$work/whole" "$cfg" ) &
rc=0; "$here/bin/drawerctl" park example.cpu 2>"$work/err" || rc=$?
wait
[[ $rc -eq 75 ]] && ok "always mid-save: exit 75" || bad "always mid-save: rc=$rc $(cat "$work/err")"
no_temps "always mid-save"

# 8. Nothing to do: park-tray with an empty tray doesn't rewrite the file.
fresh
ino=$(stat -c %i "$cfg")
"$here/bin/drawerctl" park-tray 2>"$work/err" && ok "nothing to do: exit 0" || bad "nothing to do: $(cat "$work/err")"
[[ $(stat -c %i "$cfg") == "$ino" ]] && ok "nothing to do: shell.json not rewritten" || bad "nothing to do: shell.json rewritten"
no_temps "nothing to do"

exit "$fail"
