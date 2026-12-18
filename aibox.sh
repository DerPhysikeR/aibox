#!/usr/bin/env bash
set -euo pipefail

global_config=${XDG_CONFIG_HOME:-$HOME/.config}/aibox
umask 077
project=$(git rev-parse --show-toplevel)
name=$(basename "$project")
local_config=$project/.aibox
proxy_ca_dir=$global_config/mitmproxy
local_qemu_pid=$local_config/qemu.pid
proxy_pidfile=$local_config/mitmdump.pid
proxy_log=$local_config/mitmdump.log
ssh_port=$(cat "$local_config/ssh_port" 2>/dev/null || echo 2222)
proxy_port=$(cat "$local_config/proxy_port" 2>/dev/null || echo 8888)
ssh_opts="-p ${ssh_port} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=30"

workspace=$local_config/workspace

require_workspace() {
    [[ -d $workspace && ! -L $workspace ]] || { echo 'Missing or invalid workspace.' >&2; return 1; }
}

init() {
    if [[ ! -e $workspace && ! -e $local_config/ssh_port && ! -e $local_config/proxy_port ]]; then
        mkdir "$workspace"
    fi
    require_workspace
    [[ ! -f $local_config/ssh_port || ! -f $local_config/proxy_port ]] || return 0
    readarray -t ports < <(shuf -i 1025-65535 -n 2)
    ssh_port=${ports[0]}
    proxy_port=${ports[1]}
    echo $ssh_port > "$local_config/ssh_port"
    echo $proxy_port > "$local_config/proxy_port"
}

herdr_machine() {
    command -v herdr >/dev/null || return 0
    local parent label target="ssh://agent@localhost:$ssh_port" ids id
    parent=$(dirname "$project")
    if [[ $parent == "$HOME" || $parent == "$HOME"/* ]]; then
        parent="~${parent#"$HOME"}"
    fi
    label="$name ($parent)"

    # Herdr allows duplicate labels and removes machines only by profile ID.
    ids=$(timeout 5 herdr machine list --json | jq -r --arg label "$label" --arg target "$target" \
        '.[] | select(.label == $label and .target == $target and .session == "default") | .id') || return 1
    if [[ -n $ids ]]; then
        [[ $1 == down ]] || return 0
        while read -r id; do
            timeout 5 herdr machine remove "$id" || return 1
        done <<<"$ids"
        return 0
    fi
    [[ $1 == up ]] || return 0

    # QEMU opens the forwarded port before sshd or the Herdr service is ready.
    local deadline=$((SECONDS + 30))
    until timeout 3 ssh -n -o BatchMode=yes -p "$ssh_port" agent@localhost \
        'systemctl is-active --quiet herdr.service' 2>/dev/null; do
        (( SECONDS < deadline )) || return 1
        sleep 1
    done
    timeout 30 herdr machine add "$target" --label "$label" --remote-session default </dev/null
}

up() {
    local net_restrict="restrict=on,"
    if [[ "${1:-}" == "--no-restrict" ]]; then
        net_restrict=""
        echo "WARNING: network restriction disabled, the VM has full internet access."
    fi

    local base disk
    require_workspace
    [[ ! -e $local_qemu_pid ]] || { echo 'Check existing qemu.pid before starting.' >&2; return 1; }
    base=$(realpath -e "$global_config/workspace-image") || { echo 'Build the base image with flake/build.sh.' >&2; return 1; }
    disk=$base/nixos.qcow2
    echo "Starting AI box..."

    # -display none -> no GUI
    # -nographic -> serial console directly without ssh

    if [[ ! -s $proxy_ca_dir/mitmproxy-ca.pem ]]; then
        echo "Missing signing CA in $proxy_ca_dir; follow the README setup first." >&2
        return 1
    fi
    if [[ -e $proxy_pidfile ]] || nc -z 127.0.0.1 "$proxy_port"; then
        echo 'Proxy PID file exists or port already in use; check .aibox before restarting.' >&2
        return 1
    fi
    local credentials="$local_config/credentials.json"
    local -a credential_args=()
    if [[ -e $credentials || -L $credentials ]]; then
        [[ -f $credentials && ! -L $credentials && ! -L $local_config ]] || { echo 'Expected a regular .aibox/credentials.json file.' >&2; return 1; }
        export AIBOX_CREDENTIALS="$credentials"
        credential_args=(-s "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/credentials.py" --set ssl_insecure=false)
    fi
    nohup mitmdump "${credential_args[@]}" --listen-host 127.0.0.1 --listen-port "$proxy_port" \
        --set "confdir=$proxy_ca_dir" --set flow_detail=0 --set onboarding=false \
        9>&- </dev/null >>"$proxy_log" 2>&1 &
    local pid=$!
    echo "$pid" > "$proxy_pidfile"
    trap 'kill "$(<"$proxy_pidfile")" 2>/dev/null || :; rm -f "$proxy_pidfile" "$local_config/running-image"' EXIT
    for ((i=0; i<100; i++)); do
        kill -0 "$pid" 2>/dev/null || break
        nc -z 127.0.0.1 "$proxy_port" && break
        sleep 0.1
    done
    if ! kill -0 "$pid" 2>/dev/null || ! nc -z 127.0.0.1 "$proxy_port"; then
        echo "Proxy startup failed; see $proxy_log" >&2; exit 1
    fi

    nix-store --add-root "$local_config/running-image" --realise "$base" >/dev/null
    cd "$local_config"
    # Already-built workspace images use the SMBIOS product to enable the home mount.
    qemu-system-x86_64 \
      -monitor unix:monitor.sock,server=on,wait=off \
      -accel kvm \
      -daemonize \
      -pidfile "$local_qemu_pid" \
      -cpu host \
      -display none \
      -m 4G \
      -smp 2 \
      -drive "file=${disk//,/,,},format=qcow2,if=virtio,snapshot=on" \
      -smbios type=1,product=aibox-workspace \
      -virtfs "local,path=${workspace//,/,,},mount_tag=aibox-home,security_model=mapped-xattr,id=home" 9>&- \
      -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:${ssh_port}-:22,${net_restrict}guestfwd=tcp:10.0.2.100:8888-cmd:nc 127.0.0.1 ${proxy_port}"
    trap - EXIT
}

down() {
    echo "Stopping AI box..."
    [[ -e $local_qemu_pid ]] || return 0
    local pid
    pid=$(<"$local_qemu_pid")
    if [[ -S $local_config/monitor.sock ]]; then
        # ACPI power button: works even if SSH refused to start.
        (cd "$local_config" && printf 'system_powerdown\n' | timeout 2 nc -U monitor.sock >/dev/null) || :
    else
        ssh $ssh_opts agent@localhost 'sudo systemctl --no-block poweroff' || :
    fi
    for ((i=0; i<120; i++)); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
    done
    if kill -0 "$pid" 2>/dev/null; then
        echo 'Guest has not stopped; leaving running state intact.' >&2; return 1
    fi
    kill -TERM "$(<"$proxy_pidfile")" || :
    rm -f "$proxy_pidfile" "$local_qemu_pid" "$local_config/running-image"
}

connect() {
   rsync -avL \
       --delete \
       --mkpath \
       -e "ssh $ssh_opts" \
       "$HOME/.config/tmux/" \
       "agent@localhost:.config/tmux/"
   ssh $ssh_opts agent@localhost \
       "./.config/tmux/plugins/tpm/bin/install_plugins"
   rsync -av \
       --delete \
       --mkpath \
       -e "ssh $ssh_opts" \
       "$HOME/.config/nvim/" \
       "agent@localhost:.config/nvim/"

    git_name=$(git config --get user.name)
    git_email=$(git config --get user.email)
    
    printf -v quoted_name '%q' "$git_name"
    printf -v quoted_email '%q' "$git_email"
    
    ssh $ssh_opts agent@localhost "
        git config --global --get user.name >/dev/null 2>&1 ||
            git config --global user.name $quoted_name
    
        git config --global --get user.email >/dev/null 2>&1 ||
            git config --global user.email $quoted_email

        git config --global credential.helper store
        git config --global credential.useHttpPath true
        git config --global core.commentChar '*'
    "

    if [[ -n "${TMUX:-}" ]]; then
        ssh $ssh_opts agent@localhost
    else
        kitty +kitten ssh --kitten interpreter=sh $ssh_opts agent@localhost
    fi
}

repoinit() {
    local remote_url="ssh://agent@localhost:${ssh_port}/home/agent/.remotes/$name.git"

    ssh $ssh_opts agent@localhost \
        "mkdir -p ~/.remotes && git init --bare --initial-branch=main ~/.remotes/${name}.git"
    git remote set-url aibox "$remote_url" 2>/dev/null || git remote add aibox "$remote_url"
    git push aibox main
    ssh $ssh_opts agent@localhost \
        "cd ~ && git clone ~/.remotes/${name}.git $name"
}

vm_ssh() {
    local -a options=()
    while (( $# )) && [[ $1 != -- ]]; do
        options+=("$1")
        shift
    done
    if (( $# )); then shift; fi
    exec ssh $ssh_opts "${options[@]}" agent@localhost "$@"
}

forward() {
    local port
    local -a options=(-N -o ExitOnForwardFailure=yes)
    if (( $# == 0 )); then
        echo 'Usage: aibox forward PORT [PORT ...]' >&2
        return 1
    fi
    for port in "$@"; do
        if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
            echo "Invalid port: $port (expected 1-65535)" >&2
            return 1
        fi
        options+=(-L "127.0.0.1:$port:127.0.0.1:$port")
    done
    vm_ssh "${options[@]}"
}

usage() {
    echo "Usage: aibox {init|up [--no-restrict]|down|connect|repoinit|ssh [OPTIONS] [-- COMMAND ...]|forward PORT [PORT ...]}"
}

case "${1:-}" in
    init|up|down)
        mkdir -p "$local_config"
        exec 9>"$local_config/launcher.lock"
        flock -n 9 || { echo 'Another launcher operation is in progress.' >&2; exit 1; }
        ;;
esac
case "${1:-}" in
    init)
        init
        ;;
    up)
        up "${2:-}"
        herdr_machine up 9>&- || echo 'Warning: VM started, but Herdr registration failed. Check jq, SSH access and the Herdr server.' >&2
        ;;
    down)
        down
        herdr_machine down || echo 'Warning: could not clean up Herdr registration.' >&2
        ;;
    ssh)
        shift
        vm_ssh "$@"
        ;;
    forward)
        shift
        forward "$@"
        ;;
    connect)
        connect
        ;;
    repoinit)
        repoinit
        ;;
    *)
        usage
        exit 1
        ;;
esac
