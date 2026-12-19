#!/usr/bin/env bash
# Real rsync, with a temporary guest home in place of SSH.
set -euo pipefail
hook=$(realpath "$(dirname "$0")/../examples/pre-down")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp/host GUEST=$tmp/guest PATH=$tmp/bin:$PATH
export XDG_DATA_HOME="$HOME/private data" AIBOX_PROJECT="$HOME/team/my project"
export AIBOX_SSH_HOST=agent@localhost AIBOX_SSH_PORT=2222
mkdir -p "$tmp/bin" "$GUEST"
cat > "$tmp/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [[ $1 == -* ]]; do shift 2; done
[[ $1 == localhost ]]
shift
cd "$GUEST"
"$@"
if [[ -f fail-transfer ]]; then exit 1; fi
SH
chmod +x "$tmp/bin/ssh"

# Neither client has been used yet.
"$hook"
archives=("$XDG_DATA_HOME/aibox/sessions/my project-"*)
archive=${archives[0]}
[[ -d $archive && $(stat -c %a "$archive") == 700 ]]
pi='.pi/agent/sessions/my project/session.jsonl'
claude='.claude/projects/app/id/subagents/agent.jsonl'
mkdir -p "$GUEST/${pi%/*}" "$GUEST/${claude%/*}"
printf '%s\n' '{"turn":1}' > "$GUEST/$pi"
printf '%s\n' '{"turn":2}' > "$GUEST/$claude"
touch "$GUEST/.pi/agent/auth.json" "$GUEST/.claude/.credentials.json" \
    "$GUEST/.claude/history.jsonl" "$GUEST/.pi/agent/sessions/other.txt"
ln -s "$GUEST/.pi/agent/auth.json" "$GUEST/.claude/projects/link.jsonl"
ln -s "$GUEST/.claude" "$GUEST/.pi/agent/sessions/link"
"$hook"
"$hook"
[[ $(find "$archive" ! -type d | wc -l) == 2 ]]
[[ $(stat -c %a "$archive/$pi") == 600 ]]
cmp "$GUEST/$claude" "$archive/$claude"

# Failure after transmission must not publish the new version.
printf '%s\n' '{"turn":3}' >> "$GUEST/$pi"
touch "$GUEST/fail-transfer"
if "$hook" >/dev/null 2>&1; then exit 1; fi
[[ $(wc -l < "$archive/$pi") == 1 ]]
rm "$GUEST/fail-transfer"
"$hook"
cmp "$GUEST/$pi" "$archive/$pi"
[[ ! -e $archive/$pi.~1~ ]]

# Identically named projects must not share an archive.
AIBOX_PROJECT="$HOME/other/my project" "$hook"
[[ $(find "$XDG_DATA_HOME/aibox/sessions" -mindepth 1 -maxdepth 1 -type d | wc -l) == 2 ]]
rm "$GUEST/$claude"
printf '%s\n' '{"turn":4}' > "$GUEST/$pi"
"$hook"
rm -rf "$GUEST"
[[ $(<"$archive/$claude") == '{"turn":2}' ]]
[[ $(<"$archive/$pi") == '{"turn":4}' ]]
[[ $(wc -l < "$archive/$pi.~1~") == 2 ]]
