#!/usr/bin/env bash
# Run the example twice against a local directory instead of an SSH server.
set -euo pipefail
hook=$(realpath "$(dirname "$0")/../examples/post-up")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp/host GUEST=$tmp/guest PATH=$tmp/bin:$PATH
export XDG_CONFIG_HOME=$HOME/.config AIBOX_SSH_PORT=2222 AIBOX_SSH_HOST=agent@localhost
unset GIT_CONFIG_GLOBAL
mkdir -p "$tmp/bin" "$GUEST" "$XDG_CONFIG_HOME"/{tmux/plugins/tpm/bin,nvim}
cd "$HOME"
# rsync also invokes ssh, passing the user separately and the server command as argv.
cat > "$tmp/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [[ $1 == -* ]]; do shift 2; done
[[ $1 == localhost || $1 == agent@localhost ]]
shift
export HOME=$GUEST XDG_CONFIG_HOME=$GUEST/.config
cd "$HOME"
if [[ $1 == rsync ]]; then exec "$@"; fi
exec sh -c "$1"
SH
chmod +x "$tmp/bin/ssh"
installer=$XDG_CONFIG_HOME/tmux/plugins/tpm/bin/install_plugins
printf '#!/bin/sh\ntouch plugins-installed\n' > "$installer"
chmod +x "$installer"
touch "$XDG_CONFIG_HOME/nvim/init.lua"
git config --global user.name 'Example $(exit 1) User'
export AIBOX_PROJECT="$HOME/team/my project"
git init -q "$AIBOX_PROJECT"
git config --global user.email default@example.com
git config --global "includeIf.gitdir:$HOME/team/.path" "$HOME/team.gitconfig"
git config --file "$HOME/team.gitconfig" user.email team@example.com
git -C "$AIBOX_PROJECT" config --local user.email local@example.com
"$hook"
[[ -f $GUEST/plugins-installed && -f $GUEST/.config/nvim/init.lua ]]
[[ $(git config --file "$GUEST/.gitconfig" user.name) == 'Example $(exit 1) User' ]]
[[ $(git config --file "$GUEST/.gitconfig" user.email) == team@example.com ]]
[[ $(git config --file "$GUEST/.gitconfig" credential.helper) == store ]]
[[ $(git config --file "$GUEST/.gitconfig" credential.useHttpPath) == true ]]
[[ $(git config --file "$GUEST/.gitconfig" core.commentChar) == '*' ]]
git config --file "$GUEST/.gitconfig" user.name 'Guest User'

# The optional overlay wins over the mirrors without pruning the guest home.
overlay=$XDG_CONFIG_HOME/aibox/agent
mkdir -p "$overlay"/{.local/bin,.config/nvim}
printf 'new\n' > "$overlay/.zshrc"
printf 'old\n' > "$GUEST/.zshrc"
touch -r "$overlay/.zshrc" "$GUEST/.zshrc"
printf 'guest\n' > "$overlay/.config/nvim/init.lua"
printf '#!/bin/sh\n' > "$HOME/tool"
chmod +x "$HOME/tool"
ln -s "$HOME/tool" "$overlay/.local/bin/tool"
touch "$GUEST/keep"
"$hook"
cmp "$overlay/.zshrc" "$GUEST/.zshrc"
cmp "$overlay/.config/nvim/init.lua" "$GUEST/.config/nvim/init.lua"
[[ -f $GUEST/keep && -x $GUEST/.local/bin/tool && ! -L $GUEST/.local/bin/tool ]]
cmp "$HOME/tool" "$GUEST/.local/bin/tool"
[[ $(git config --file "$GUEST/.gitconfig" user.name) == 'Guest User' ]]
