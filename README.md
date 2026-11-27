# aibox

An isolated environment for secure local AI development.

## Quick start guide

Required dependencies:

- qemu-system-x86_64 with KVM and virtfs (9p) support
- Nix (to build and pin workspace images), `flock`, a host filesystem with user xattr support
- ssh
- git
- mitmproxy (`mitmdump`)
- netcat (`nc` with `-z` and Unix sockets `-U`)

optional dependencies:
- rsync

1. Run `./install.sh`
2. Generate a dedicated signing CA **on the host**, from this repository's root:
   ```bash
   ca_dir="${XDG_CONFIG_HOME:-$HOME/.config}/aibox/mitmproxy"
   (umask 077; mkdir -p "$ca_dir" && mitmdump --set "confdir=$ca_dir" --listen-host 127.0.0.1 --listen-port 0)
   # Once it is listening, press Ctrl-C, then copy ONLY the public certificate:
   cp "$ca_dir/mitmproxy-ca-cert.pem" flake/aibox-ca.pem
   git add flake/aibox-ca.pem  # Git-backed Nix flakes need it in the index
   ```
   `mitmproxy-ca.pem` contains the signing key. Never copy it into the repo,
   Nix store or guest. If using Comin, its configured remote must provide the
   same public certificate and trust configuration on subsequent rebuilds.
3. Build the shared workspace-capable image with that public CA:
   ```bash
   cd flake
   ./build.sh
   ```
4. Adapt `connect` in `aibox.sh` to your needs. It syncs tmux; set `AIBOX_SYNC_NVIM=1` to also sync Neovim.

From now on you can go into any git repository and run:
 - `aibox init` to create a private `.aibox/workspace` and assign project ports (existing boxes keep their storage and ports)
 - `aibox up` to start the VM
 - `aibox up --no-restrict` to start the VM with full network access (useful to work around tools that cannot fetch through a proxy)
 - `aibox down` to gracefully stop the VM and its proxy
 - `aibox repoinit` to set up the git remote inside the VM and a working copy for the agent
 - `aibox connect` to connect to the VM over SSH to work on your project

## Architecture

This project only consists of a few wrapper scripts which run the agent inside
a VM using QEMU. In restricted mode, the guest's only network exit is a local
`mitmdump` process. Each project has its own port, PID and diagnostic log
(`.aibox/mitmdump.log`), but all instances sign with the same host-only CA.
HTTPS interception is enabled; there is no domain allowlist or credential
injection yet. Clients that ignore system roots or pin certificates may not work.

### Storage and updates

New boxes boot the last image built by `flake/build.sh` in QEMU snapshot mode.
Root writes go to a temporary overlay and disappear when QEMU exits. `/home/agent`
persists in `.aibox/workspace`; nothing else is exported. `repoinit` still creates
both the agent checkout and its bare Git remote there. You can inspect ordinary
files at `.aibox/workspace/<repo>` from the host. Avoid concurrent edits and treat
the checkout, Git config, hooks and editor plugins as untrusted. Ignore `.aibox/`
in every host repository: home can contain credentials. QEMU's `mapped-xattr`
stores guest permissions in extended attributes and encodes symlinks as files;
host Git mode/link diffs can be misleading. Preserve xattrs in workspace backups.

Run `flake/build.sh` from `flake/` to publish an updated base. The next `up`
uses it; running boxes keep their pinned base until `down`. Comin is installed
but no longer started at boot. In an updated legacy guest, `sudo systemctl start
comin.service` resumes polling the signed remote (`journalctl -fu comin` for
progress). System changes in disposable guests won't survive shutdown. To rotate
the CA, stop the proxies, replace the host CA, rebuild with the new public
certificate, and update trust on any remaining legacy disks.

### Existing boxes

Stop running VMs before changing launchers. An unmarked `.aibox/aibox.qcow2`
continues booting as a **persistent legacy disk**, even if a workspace directory
exists. `init` never replaces it. To migrate:

1. Back up the legacy disk, stop the box, and build the new base. Save anything
   important outside `/home/agent` separately (including Nix store paths that
   home symlinks or profiles depend on).
2. Run `aibox migrate`. It boots a temporary snapshot of the old disk, uses SSH
   and guest rsync to copy the home (including dotfiles, links and `.remotes`)
   into a fresh staging share, and checks contents and metadata. Don't connect
   to the guest or change its home during migration. It shuts down before
   publishing `workspace` and setting `storage-mode`. On failure the legacy
   disk stays unchanged; stop any migration VM and move aside the staging
   directory (or unpublished `workspace`) before retrying.
3. Run `aibox up`, check your files, then `aibox down`. Delete the old disk
   **only after verification** to reclaim space. To roll back while you still
   have the disk, stop the VM and remove `.aibox/storage-mode`. Changes made
   since migration stay in `workspace`; they aren't merged into the old disk.

## Why not just run it directly

Even if you turned off all abilities of the AI agent to modify your system in
any way, which depending on the harness might not even be possible, they can
still read all your files and exfiltrate them.

Repeatedly clicking "accept" to prompts, which might contain code you don't
fully understand, is not a good way to ensure security.

A good development process also works, when you are tired on a Friday evening
and just want to get your work done.
If it only works, when you are fully alert and focused, it is not a good
process.

## Why VMs and not containers

 - To develop container images, the agent needs to be able to build them, which
   is not always possible inside a container.
 - Nix, the best tool to ensure an identical development environment inside
   the sandbox, requires a systemd service which doesn't run inside a container.
 - VMs without a GUI are pretty light.
 - If your VM needs a GUI for the agent, it should definitely run inside a VM.
   That being said, if you need a GUI but the agent doesn't, you can always
   just use web based GUIs instead of installing a desktop environment inside
   the VM.
