#!/usr/bin/env bash
set -euo pipefail

global_config=${XDG_CONFIG_HOME:-$HOME/.config}/aibox
umask 077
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

workspace=$local_config/workspace
modefile=$local_config/storage-mode

storage_mode() {
    if [[ -f $modefile && $(<"$modefile") == workspace ]]; then echo workspace
    elif [[ ! -e $modefile && -f $local_qcow ]]; then echo legacy
    else echo 'Unknown/uninitialized storage mode; inspect .aibox first.' >&2; return 1
    fi
}

mark_workspace() {
    printf '%s\n' workspace > "$modefile.new"
    mv -T "$modefile.new" "$modefile"
}

init() {
    if [[ -e $local_qcow || -e $modefile ]]; then
        storage_mode >/dev/null
    else
        mkdir "$workspace"  # never adopt an unknown existing directory
        mark_workspace
    fi
    [[ ! -f $local_config/ssh_port || ! -f $local_config/proxy_port ]] || return 0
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

    local mode disk share= snapshot= base
    local -a devices=()
    mode=$(storage_mode)
    [[ ! -e $local_qemu_pid ]] || { echo 'Check existing qemu.pid before starting.' >&2; return 1; }
    if [[ ${2:-} == migrate ]]; then
        disk=$local_qcow; share=$3; snapshot=,snapshot=on
    elif [[ $mode == workspace ]]; then
        [[ -d $workspace && ! -L $workspace ]] || { echo 'Missing or invalid workspace.' >&2; return 1; }
        base=$(realpath -e "$global_config/workspace-image") || { echo 'Build a workspace-capable image with flake/build.sh.' >&2; return 1; }
        disk=$base/nixos.qcow2; share=$workspace; snapshot=,snapshot=on
        devices+=(-smbios type=1,product=aibox-workspace)
    else
        disk=$local_qcow
    fi
    if [[ -n $share ]]; then
        devices+=(-virtfs "local,path=${share//,/,,},mount_tag=aibox-home,security_model=mapped-xattr,id=home")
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

    if [[ -n ${base:-} ]]; then
        nix-store --add-root "$local_config/running-image" --realise "$base" >/dev/null
    fi
    cd "$local_config"
    qemu-system-x86_64 \
      -monitor unix:monitor.sock,server=on,wait=off \
      -accel kvm \
      -daemonize \
      -pidfile "$local_qemu_pid" \
      -cpu host \
      -display none \
      -m 4G \
      -smp 2 \
      -drive "file=${disk//,/,,},format=qcow2,if=virtio$snapshot" \
      "${devices[@]}" 9>&- \
      -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:${ssh_port}-:22,${net_restrict}guestfwd=tcp:10.0.2.100:8888-cmd:nc 127.0.0.1 ${proxy_port}"
    trap - EXIT
}

down() {
    echo "Stopping AI box..."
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

migrate() {
    [[ $(storage_mode) == legacy && ! -e $workspace && ! -L $workspace && ! -e $local_qemu_pid && ! -e $proxy_pidfile ]] || {
        echo 'Migration requires a stopped legacy box and no workspace.' >&2; return 1
    }
    [[ -f $global_config/workspace-image/nixos.qcow2 ]] || { echo 'Run flake/build.sh first.' >&2; return 1; }
    local stage
    stage=$(mktemp -d "$local_config/workspace.migrate.XXXXXX")
    # Boot the old disk with all writes redirected to a temporary snapshot.
    # Do the copy inside the guest so QEMU encodes guest ownership and links.
    up '' migrate "$stage"
    echo "Waiting for migration VM (on failure: run aibox down and inspect $stage)..."
    for ((i=0; i<90; i++)); do
        ssh $ssh_opts -o BatchMode=yes -o ConnectTimeout=2 agent@localhost true 2>/dev/null && break
        sleep 1
    done
    ssh $ssh_opts agent@localhost 'sudo bash -se' <<'COPY'
set -eu
dst=$(mktemp -d /run/aibox-migrate.XXXXXX)
mount -t 9p -o trans=virtio,version=9p2000.L,cache=mmap aibox-home "$dst"
rsync -aHAX --numeric-ids /home/agent/ "$dst/"
changes=$(rsync -aHAXnci --delete --numeric-ids /home/agent/ "$dst/")
[[ -z $changes ]] || { echo 'Home verification failed' >&2; exit 1; }
umount "$dst"
COPY
    down
    mv -T "$stage" "$workspace"
    mark_workspace
    echo "Migration complete. Original disk retained at $local_qcow"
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
   if [[ ${AIBOX_SYNC_NVIM:-0} == 1 ]]; then
       rsync -av \
       --delete \
       --mkpath \
       -e "ssh $ssh_opts" \
       "$HOME/.config/nvim/" \
       "agent@localhost:.config/nvim/"
   fi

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
    echo "Usage: aibox {init|up [--no-restrict]|down|migrate|connect|repoinit}"
}

case "${1:-}" in
    init|up|down|migrate)
        mkdir -p "$local_config"
        exec 9>"$local_config/launcher.lock"
        flock -n 9 || { echo 'Another launcher operation is in progress.' >&2; exit 1; }
        ;;
esac
case "${1:-}" in
    migrate)
        migrate
        ;;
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
