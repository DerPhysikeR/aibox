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
cat > "$tmp/bin/mitmdump" <<'SH'
#!/bin/sh
if [ "$1" = -s ]; then
    echo "${AIBOX_CREDENTIALS:?}" > "$HOME/selected"
else
    echo none > "$HOME/selected"
fi
exec sleep 60
SH
printf '#!/bin/sh\ntest -f .aibox/mitmdump.pid && test -s "$HOME/selected"\n' > "$tmp/bin/nc"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > args\necho 99999999 > qemu.pid\n' > "$tmp/bin/qemu-system-x86_64"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "$HOME/ssh-args"\n' > "$tmp/bin/ssh"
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

# Exercise the installed entry point and both repoinit remote paths without a VM.
(cd "${launcher%/*}" && ./install.sh)
cd "$tmp"
git init -q sample
(
    cd sample
    REAL_GIT=$(command -v git)
    export REAL_GIT
    cat > "$tmp/bin/git" <<'SH'
#!/bin/sh
if [ "$1" = push ]; then echo "$*" >> "$HOME/pushes"; exit 0; fi
exec "$REAL_GIT" "$@"
SH
    chmod +x "$tmp/bin/git"
    "$HOME/.local/bin/aibox" repoinit
    [[ $(git remote get-url aibox) == ssh://agent@localhost:2222/home/agent/.remotes/sample.git ]]
    "$launcher" init
    "$launcher" repoinit
    [[ $(git remote get-url aibox) == "ssh://agent@localhost:$(<.aibox/ssh_port)/home/agent/.remotes/sample.git" ]]
    [[ $(<"$HOME/pushes") == $'push aibox main\npush aibox main' ]]
    [[ $(tail -1 "$HOME/ssh-args") == 'cd ~ && git clone ~/.remotes/sample.git sample' ]]
    rm "$tmp/bin/git"
)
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

# A concurrent lifecycle command must not modify the project.
if flock .aibox/launcher.lock "$launcher" init 2> "$tmp/error"; then exit 1; fi
grep -Fxq 'Another launcher operation is in progress.' "$tmp/error"
if "$launcher" down --unknown 2> "$tmp/error"; then exit 1; fi
grep -q '^Usage: aibox' "$tmp/error"

echo original > .aibox/workspace/keep
ports=$(cksum .aibox/*_port)
"$launcher" init
[[ $(cksum .aibox/*_port) == "$ports" && $(<.aibox/workspace/keep) == original ]]
# Check the path passed to the proxy, not just the startup message.
check_credentials() {
    rm -f "$tmp/selected"
    "$launcher" up > "$tmp/startup"
    [[ ! -e $tmp/ssh-args && $(<"$tmp/machines") == '[]' ]]
    "$launcher" down
    rm -f "$tmp/ssh-args"
    [[ $(<"$tmp/selected") == "$1" ]]
    if [[ $1 != none ]]; then grep -Fxq "Using credentials: $1" "$tmp/startup"; fi
}
check_credentials none
printf '{}\n' > "$config/credentials.json"
check_credentials "$config/credentials.json"
ln -s missing .aibox/credentials.json
if "$launcher" up 2>/dev/null; then exit 1; fi
rm .aibox/credentials.json
printf '{}\n' > .aibox/credentials.json
check_credentials "$PWD/.aibox/credentials.json"
rm "$config/credentials.json"
if "$launcher" connect 2>/dev/null; then exit 1; fi
check_credentials "$PWD/.aibox/credentials.json"

# A failed launch releases the proxy and image root and preserves QEMU's status.
cat > "$tmp/bin/nix-store" <<'SH'
#!/bin/sh
touch "$2"
SH
mv "$tmp/bin/qemu-system-x86_64" "$tmp/qemu"
printf '#!/bin/sh\nexit 42\n' > "$tmp/bin/qemu-system-x86_64"
chmod +x "$tmp/bin/qemu-system-x86_64"
status=0
"$launcher" up || status=$?
[[ $status == 42 && ! -e .aibox/mitmdump.pid && ! -e .aibox/running-image ]]
mv "$tmp/qemu" "$tmp/bin/qemu-system-x86_64"
"$launcher" up --no-restrict
grep -Fq 'hostfwd=tcp:' .aibox/args
if grep -Fq 'restrict=on' .aibox/args; then exit 1; fi
"$launcher" down
[[ ! -e .aibox/running-image ]]

# Herdr integration is entirely opt-in.
mkdir "$config/hooks"
cp "${launcher%/*}/examples/"{post-up,post-down,herdr-machine} "$config/hooks/"
"$launcher" up
grep -Fxq "file=$config/workspace-image/nixos.qcow2,format=qcow2,if=virtio,snapshot=on" .aibox/args
grep -Fxq 'type=1,product=aibox-workspace' .aibox/args
grep -Fq 'restrict=on,guestfwd=' .aibox/args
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

# Herdr errors are warnings in the examples.
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/herdr"
"$launcher" up
"$launcher" down
rm "$config/hooks/"{post-up,post-down,herdr-machine}

# Only the executable host hook runs, after SSH readiness.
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
    "$launcher" ssh
    [[ $(tail -1 "$tmp/ssh-args") == agent@localhost ]]
    [[ $(wc -l < "$tmp/boots") == "$count" ]]
    grep -Fxq "$PWD:agent@localhost:$(<.aibox/ssh_port)" "$tmp/boots"
    "$launcher" down
done

# Model a live VM until the shutdown SSH command terminates it.
cat >> "$tmp/bin/ssh" <<'SH'
if [[ ${!#} == *poweroff && -f "$HOME/live" ]]; then kill "$(<"$HOME/live")"; fi
SH
cat > "$config/hooks/pre-down" <<'SH'
#!/usr/bin/env bash
set -eu
[[ -f $AIBOX_PROJECT/.aibox/qemu.pid ]]
echo pre >> "$HOME/events"
[[ ! -f $HOME/abort ]]
SH
cat > "$config/hooks/post-down" <<'SH'
#!/usr/bin/env bash
set -eu
[[ ! -f $AIBOX_PROJECT/.aibox/qemu.pid && ! -f $AIBOX_PROJECT/.aibox/mitmdump.pid ]]
echo post >> "$HOME/events"
[[ ! -f $HOME/fail-cleanup ]]
SH
chmod +x "$config/hooks/"{pre-down,post-down}
for mode in normal bypass; do
    "$launcher" up
    sleep 60 &
    echo $! > "$tmp/live"
    cp "$tmp/live" .aibox/qemu.pid
    : > "$tmp/events"
    if [[ $mode == bypass ]]; then
        touch "$tmp/abort"
        if "$launcher" down 2> "$tmp/error"; then exit 1; fi
        grep -q 'shutdown aborted' "$tmp/error"
        kill -0 "$(<"$tmp/live")"
        [[ -f .aibox/mitmdump.pid && $(<"$tmp/events") == pre ]]
        "$launcher" down --skip-pre-down
    else
        "$launcher" down
    fi
    rm "$tmp/live"
    [[ $(<"$tmp/events") == $'pre\npost' ]]
done
touch "$tmp/fail-cleanup"
if "$launcher" down 2> "$tmp/error"; then exit 1; fi
grep -q 'post-down failed. VM stopped' "$tmp/error"
rm "$tmp/fail-cleanup"
"$launcher" down
[[ $(<"$tmp/events") == $'pre\npost\npost\npost' ]]
rm "$config/hooks/"{pre-down,post-down}

printf '#!/bin/sh\nexit 1\n' > "$config/hooks/post-up"
if "$launcher" up 2> "$tmp/error"; then exit 1; fi
grep -q 'Post-up hook failed.*VM still running' "$tmp/error"
[[ -f .aibox/qemu.pid && $(<"$tmp/machines") == '[]' ]]
"$launcher" down

# Opt in to exercising the real readiness deadline.
if [[ ${TEST_SSH_TIMEOUT:-0} == 1 ]]; then
    printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/ssh"
    if "$launcher" up 2> "$tmp/error"; then exit 1; fi
    grep -q 'Timed out waiting for SSH' "$tmp/error"
    "$launcher" down
fi
rm "$config/hooks/post-up"

rm -rf .aibox/workspace
if "$launcher" up; then exit 1; fi # never silently use a disposable home

if "$launcher" init; then exit 1; fi # don't recreate a missing home for an existing box
ln -s "$tmp" .aibox/workspace
if "$launcher" up; then exit 1; fi # don't export a symlink target
