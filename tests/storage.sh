#!/usr/bin/env bash
# Workspace and QEMU argument regression tests. No VM or Nix build needed.
set -euo pipefail
launcher=$(realpath "$(dirname "$0")/../aibox.sh")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp XDG_CONFIG_HOME=$tmp/config PATH=$tmp/bin:$PATH
config=$XDG_CONFIG_HOME/aibox
mkdir -p "$tmp/bin" "$config/mitmproxy" "$config/workspace-image"
printf test > "$config/mitmproxy/mitmproxy-ca.pem"
touch "$config/workspace-image/nixos.qcow2"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/nix-store"
printf '#!/bin/sh\nexec sleep 60\n' > "$tmp/bin/mitmdump"
printf '#!/bin/sh\ntest -f .aibox/mitmdump.pid\n' > "$tmp/bin/nc"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > args\necho 99999999 > qemu.pid\n' > "$tmp/bin/qemu-system-x86_64"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$HOME/ssh-args"\n' > "$tmp/bin/ssh"
printf '[]\n' > "$tmp/machines"
cat > "$tmp/bin/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
case "$2" in
    list) cat "$HOME/machines" ;;
    add)
        [[ $4 == --label && $6 == --remote-session && $7 == default ]] || exit 1
        jq --arg target "$3" --arg label "$5" \
            '. + [{id:"new",target:$target,label:$label,session:"default"}]' "$HOME/machines" > "$HOME/next"
        mv "$HOME/next" "$HOME/machines" ;;
    remove)
        jq --arg id "$3" 'map(select(.id != $id))' "$HOME/machines" > "$HOME/next"
        mv "$HOME/next" "$HOME/machines" ;;
    *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/"*

cd "$tmp"
git init -q 'projects/examples/my project'
cd 'projects/examples/my project'
"$launcher" init
[[ -d .aibox/workspace && ! -e .aibox/aibox.qcow2 ]]
"$launcher" ssh
[[ $(head -2 "$tmp/ssh-args") == $'-p\n'"$(<.aibox/ssh_port)" ]]
[[ $(tail -1 "$tmp/ssh-args") == agent@localhost ]]
"$launcher" ssh -t -- echo 'two words'
[[ $(tail -4 "$tmp/ssh-args") == $'-t\nagent@localhost\necho\ntwo words' ]]
"$launcher" forward 5173 8080
diff -u - <(tail -8 "$tmp/ssh-args") <<'ARGS'
-N
-o
ExitOnForwardFailure=yes
-L
127.0.0.1:5173:127.0.0.1:5173
-L
127.0.0.1:8080:127.0.0.1:8080
agent@localhost
ARGS
rm "$tmp/ssh-args"
if "$launcher" forward 2>/dev/null; then exit 1; fi
for invalid in 0 65536 -1 abc 80:90; do
    if "$launcher" forward 8000 "$invalid" 2>/dev/null; then exit 1; fi
done
[[ ! -e $tmp/ssh-args ]]

echo original > .aibox/workspace/keep
ports=$(cksum .aibox/*_port)
"$launcher" init
[[ $(cksum .aibox/*_port) == "$ports" && $(<.aibox/workspace/keep) == original ]]
printf '{}\n' > .aibox/credentials.json
"$launcher" up
grep -Fxq "file=$config/workspace-image/nixos.qcow2,format=qcow2,if=virtio,snapshot=on" .aibox/args
grep -Fxq 'type=1,product=aibox-workspace' .aibox/args
grep -Fq "path=$PWD/.aibox/workspace," .aibox/args
jq -e '.[0].label == "my project (~/projects/examples)"' "$tmp/machines" >/dev/null
jq '.[0].id = "manual"' "$tmp/machines" > "$tmp/manual"
"$launcher" down
[[ $(<"$tmp/machines") == '[]' ]]
"$launcher" down

# Reuse a matching manual registration without duplicating it, then remove it.
mv "$tmp/manual" "$tmp/machines"
"$launcher" up
jq -e 'map(.id) == ["manual"]' "$tmp/machines" >/dev/null
"$launcher" down
[[ $(<"$tmp/machines") == '[]' ]]

# Only the executable host hook runs, after SSH and before registration.
mkdir -p "$config/hooks" .aibox/hooks .aibox/workspace/hooks
for dir in .aibox/hooks .aibox/workspace/hooks "$config/hooks"; do
    printf '#!/bin/sh\ntouch "$HOME/untrusted"\n' > "$dir/post-up"
    chmod +x "$dir/post-up"
done
chmod -x "$config/hooks/post-up"
"$launcher" up
"$launcher" down
[[ ! -e $tmp/untrusted ]]

cat > "$config/hooks/post-up" <<'SH'
#!/usr/bin/env bash
set -eu
[[ $PWD == "$XDG_CONFIG_HOME/aibox" && $(tail -1 "$HOME/ssh-args") == true ]]
[[ $(<"$HOME/machines") == '[]' ]]
printf '%s:%s:%s\n' "$AIBOX_PROJECT" "$AIBOX_SSH_HOST" "$AIBOX_SSH_PORT" >> "$HOME/boots"
SH
chmod +x "$config/hooks/post-up"
for count in 1 2; do
    "$launcher" up
    jq -e 'length == 1' "$tmp/machines" >/dev/null
    TMUX='test' "$launcher" connect
    [[ $(tail -1 "$tmp/ssh-args") == agent@localhost ]]
    [[ $(wc -l < "$tmp/boots") == "$count" ]]
    grep -Fxq "$PWD:agent@localhost:$(<.aibox/ssh_port)" "$tmp/boots"
    "$launcher" down
done

printf '#!/bin/sh\nexit 1\n' > "$config/hooks/post-up"
if "$launcher" up 2> "$tmp/error"; then exit 1; fi
grep -q 'Post-up hook failed.*VM still running' "$tmp/error"
[[ -f .aibox/qemu.pid && $(<"$tmp/machines") == '[]' ]]
"$launcher" down

# Opt in to exercising the real readiness deadline.
if [[ ${TEST_SSH_TIMEOUT:-0} == 1 ]]; then
    printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/ssh"
    if "$launcher" up 2> "$tmp/error"; then exit 1; fi
    grep -q 'Timed out waiting for SSH.*VM still running' "$tmp/error"
    "$launcher" down
fi
rm "$config/hooks/post-up"

# Herdr errors must not break the VM lifecycle.
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/herdr"
"$launcher" up
"$launcher" down
rm -rf .aibox/workspace
if "$launcher" up; then exit 1; fi # never silently use a disposable home

if "$launcher" init; then exit 1; fi # don't recreate a missing home for an existing box
ln -s "$tmp" .aibox/workspace
if "$launcher" up; then exit 1; fi # don't export a symlink target
