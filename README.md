# aibox

An isolated environment for secure local AI development.

## Quick start guide

Required dependencies:

- qemu-system-x86_64
- ssh
- git
- mitmproxy (`mitmdump`)
- netcat (`nc` with `-z`)

optional dependencies:
- [Nix](https://nixos.org/)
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
3. Build the image with that public CA (or append the path of an already
   configured image to `${XDG_CONFIG_HOME:-$HOME/.config}/aibox/qcowpath`):
   ```bash
   cd flake
   ./build.sh
   ```
4. Adapt the `connect` function in `aibox.sh` to your needs (it currently copies your neovim and tmux configurations into the VM)

From now on you can go into any git repository and run:
 - `aibox init` to set up a local copy for this specific repository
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

For migration, stop any running box with the old launcher first. Existing
project disks are not replaced by `init`: rebuild/update their NixOS trust
configuration, or back them up and recreate them from the new image. To rotate
the CA, stop all proxies, replace the host CA and repeat the public certificate
and image steps above for every guest. No SSH provisioning is needed.

It also offers a NixOS configuration from which you can build a reusable VM
image if you want.

There is no shared directory between the host and the VM to minimize the attack
surface, instead a bare git repo is created inside the VM which acts as a remote
for the host and the working copy of the agent.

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
