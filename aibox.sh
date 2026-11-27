#!/usr/bin/env bash
set -euo pipefail

global_config=${XDG_CONFIG_HOME:-$HOME/.config}/aibox
global_qcow=$(tail --lines 1 "$global_config/qcowpath")
project=$(git rev-parse --show-toplevel)
name=$(basename "$project")
local_config=$project/.aibox
local_qcow=$local_config/aibox.qcow2
proxy_ca_dir=$global_config/mitmproxy
local_qemu_pid=$local_config/qemu.pid
proxy_pidfile=$local_config/mitmdump.pid
proxy_log=$local_config/mitmdump.log
ssh_port=$(cat "$local_config/ssh_port" 2>/dev/null || echo 2222)
proxy_port=$(cat "$local_config/proxy_port" 2>/dev/null || echo 8888)
ssh_opts="-p ${ssh_port} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=30"

init() {
    mkdir -p "$local_config"
    [ -e "$local_qcow" ] || {
        cp --reflink=auto "$global_qcow" "$local_qcow"
        chmod u+w "$local_qcow"
    }
    readarray -t ports < <(shuf -i 1025-65535 -n 2)
    ssh_port=${ports[0]}
    proxy_port=${ports[1]}
    echo $ssh_port > "$local_config/ssh_port"
    echo $proxy_port > "$local_config/proxy_port"
}

up() {
    local net_restrict="restrict=on,"
    if [[ "${1:-}" == "--no-restrict" ]]; then
        net_restrict=""
        echo "WARNING: network restriction disabled, the VM has full internet access."
    fi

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
    nohup mitmdump --listen-host 127.0.0.1 --listen-port "$proxy_port" \
        --set "confdir=$proxy_ca_dir" --set flow_detail=0 --set onboarding=false \
        </dev/null >>"$proxy_log" 2>&1 &
    local pid=$!
    echo "$pid" > "$proxy_pidfile"
    trap 'kill "$(<"$proxy_pidfile")" 2>/dev/null || :; rm -f "$proxy_pidfile"' EXIT
    for ((i=0; i<100; i++)); do
        kill -0 "$pid" 2>/dev/null || break
        nc -z 127.0.0.1 "$proxy_port" && break
        sleep 0.1
    done
    if ! kill -0 "$pid" 2>/dev/null || ! nc -z 127.0.0.1 "$proxy_port"; then
        echo "Proxy startup failed; see $proxy_log" >&2; exit 1
    fi

    qemu-system-x86_64 \
      -accel kvm \
      -daemonize \
      -pidfile "$local_qemu_pid" \
      -cpu host \
      -display none \
      -m 4G \
      -smp 2 \
      -drive file="$local_qcow",format=qcow2,if=virtio \
      -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:${ssh_port}-:22,${net_restrict}guestfwd=tcp:10.0.2.100:8888-cmd:nc 127.0.0.1 ${proxy_port}"
    trap - EXIT
}

down() {
    echo "Stopping AI box..."
    kill -TERM "$(cat "$local_qemu_pid")"
    kill -TERM "$(cat "$proxy_pidfile")"
    rm -f "$proxy_pidfile"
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

usage() {
    echo "Usage: aibox {init|up [--no-restrict]|down|connect|repoinit}"
}

case "${1:-}" in
    init)
        init
        ;;
    up)
        up "${2:-}"
        ;;
    down)
        down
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
