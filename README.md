# aibox

An isolated environment for secure local AI development.

## Quick start guide

Required dependencies:

- qemu-system-x86_64 with KVM and virtfs (9p) support
- Nix (to build and pin workspace images), a host filesystem with user xattr support
- Python 3.8 or newer (standard library only for the launcher)
- ssh
- git
- mitmproxy (`mitmdump`)
- netcat (`nc` with `-z` and Unix sockets `-U`)

optional dependencies:
- rsync
- Herdr CLI and jq for the optional Herdr example hooks

1. Run `./install.sh`. If upgrading from the Bash launcher, rerun it to point the `aibox` symlink at `aibox.py`.
2. Generate a dedicated signing CA **on the host**, from this repository's root:
   ```bash
   ca_dir="${XDG_CONFIG_HOME:-$HOME/.config}/aibox/mitmproxy"
   (umask 077; mkdir -p "$ca_dir" && mitmdump --set "confdir=$ca_dir" --listen-host 127.0.0.1 --listen-port 0)
   # Once it is listening, press Ctrl-C, then copy ONLY the public certificate:
   cp "$ca_dir/mitmproxy-ca-cert.pem" flake/aibox-ca.pem
   git add flake/aibox-ca.pem  # Git-backed Nix flakes need it in the index
   ```
   `mitmproxy-ca.pem` contains the signing key. Never copy it into the repo,
   Nix store or guest.
3. Build the shared workspace-capable image with that public CA:
   ```bash
   cd flake
   ./build.sh
   ```
4. Optional: install [lifecycle hooks](#lifecycle-hooks) to customize startup and shutdown.

From now on you can go into any git repository and run:
 - `aibox init` to create a private `.aibox/workspace` and assign project ports (existing boxes keep their storage and ports)
 - `aibox up` to start the VM
 - `aibox up --no-restrict` to start the VM with full network access (useful to work around tools that cannot fetch through a proxy)
 - `aibox down [--skip-pre-down]` to gracefully stop the VM and its proxy
 - `aibox repoinit` to set up the git remote inside the VM and a working copy for the agent
 - `aibox ssh [OPTIONS] [-- COMMAND ...]` to open a plain SSH session or run a command
 - `aibox forward PORT [PORT ...]` to access VM services from the host

### Lifecycle hooks

**Migration:** use `aibox ssh` instead of the removed `aibox connect` command.
Dotfile setup and Herdr registration are now opt-in examples, not launcher behavior.

Install trusted executable scripts in `${XDG_CONFIG_HOME:-$HOME/.config}/aibox/hooks/`.
Missing or non-executable hooks are skipped. All run **on the host** in the
aibox configuration directory (the parent of `hooks/`), not in the project.

| Script | When it runs | If it fails |
| --- | --- | --- |
| `post-up` | Once per boot after SSH is ready, not on reconnect | `up` fails, leaving the VM running for inspection with `aibox ssh`. The same applies if SSH times out after about 30 seconds. |
| `pre-down` | Before requesting shutdown of a running VM | Shutdown is aborted. Fix the hook and retry, or use `aibox down --skip-pre-down` to bypass only this step. |
| `post-down` | After shutdown and proxy cleanup, including repeated `down` calls when already stopped | `down` fails but the VM stays stopped. Retry cleanup with `aibox down`. |

Make cleanup repeatable. For example, a `pre-down` script can run a guest command
with `ssh -o BatchMode=yes -p "$AIBOX_SSH_PORT" "$AIBOX_SSH_HOST" ...` using
your host's [SSH settings](#using-the-aibox-git-remote-across-restarts). Each hook receives:

- `AIBOX_PROJECT`: absolute path to the host repository root
- `AIBOX_SSH_HOST`: `agent@localhost`
- `AIBOX_SSH_PORT`: the box's forwarded SSH port

For the former tmux, Neovim and Git identity setup, review and adapt
[`examples/post-up`](examples/post-up), then install it from this repository:

```sh
install -Dm700 examples/post-up "${XDG_CONFIG_HOME:-$HOME/.config}/aibox/hooks/post-up"
```

The example mirrors tmux and Neovim with `rsync --delete` (including tmux symlink
targets), runs TPM if installed and fills missing guest Git identity fields
from the host's global Git config. Like the former `connect` command, it sets
`credential.helper=store`, `credential.useHttpPath=true` and `core.commentChar=*`
in the guest on each run. **Git stores credentials in plaintext** in the persistent
guest home. Use placeholders only, or remove the `store` setting from the hook
and unset it in any guest where it was already applied.

To provision guest-specific files, create `agent/` alongside `hooks/` in
`${XDG_CONFIG_HOME:-$HOME/.config}/aibox/`. For example, `agent/.zshrc` becomes
`/home/agent/.zshrc`, and `agent/.local/bin/tool` becomes `/home/agent/.local/bin/tool`.
The example overlays this directory after the mirrors and before Git setup and
Herdr registration. It replaces matching files and preserves executable bits.
Unlike the mirrors, the overlay doesn't delete unrelated files. Removing a file
from `agent/` won't remove an existing guest copy.

**Symlinks are followed on the host.** Check their targets before sharing;
don't include credentials or link entire profiles containing tokens.

The same hook runs for **every project**. Keep it outside checkouts and guest
workspaces. Only share data with intended boxes: the guest can read and copy
anything you send, and its home directory persists across boots.

### Optional session archive

To keep Pi and Claude Code transcripts after deleting a workspace, install
[`examples/pre-down`](examples/pre-down) on the host. It uses `rsync` over SSH,
GNU coreutils and `cmp`. If you already have a `pre-down` hook, call the example
from it instead of overwriting it.

```sh
install -Dm700 examples/pre-down "${XDG_CONFIG_HOME:-$HOME/.config}/aibox/hooks/pre-down"
```

Finish your agent sessions before `aibox down`: the hook copies files **before**
shutdown and cannot capture later writes. It prints the host archive directory,
`${XDG_DATA_HOME:-$HOME/.local/share}/aibox/sessions/<project>-<hash>/`. The hash
uses the absolute host project path, so same-named checkouts stay separate and
moving a project starts a new archive. Under that directory the hook mirrors
only regular `*.jsonl` files from the default guest paths `.pi/agent/sessions/`
and `.claude/projects/`, including nested sessions. Missing directories are fine;
symlinks and custom session locations are not followed.

Unchanged sessions are skipped. Appends update the same file. If a transcript
is shortened or rewritten, its prior version is kept with a `.~N~` suffix.
Deleting guest files never removes archived copies. A failed transfer aborts
shutdown before publishing changes. Fix the problem and retry `aibox down`;
`--skip-pre-down` skips the archive. Verify the expected files on the host
before deleting a workspace, especially after a crash or a skipped hook.

**Treat transcripts as private, untrusted data.** They can contain source code,
secrets and tool output. The hook creates private directories and files but does
not encrypt, redact or expire them. Keep the archive outside the guest workspace
and remove old copies manually when no longer needed.

### Accessing VM services

If a web server is listening on `127.0.0.1:8000` inside the VM, run
`aibox forward 8000` on the host and open http://127.0.0.1:8000 in your browser.
The tunnel listens only on host loopback. Keep it running and press Ctrl+C to
stop it. To forward several ports at once, use `aibox forward 5173 8080`.

For more control, `aibox ssh` accepts SSH options before `--` and a remote
command after it. The launcher supplies the VM address and project SSH port.

```sh
aibox ssh -- uptime
aibox ssh -N -L 127.0.0.1:9000:127.0.0.1:8000
```

### Herdr

Herdr starts at boot as `agent` after the workspace is mounted. For automatic
registration, install Herdr and `jq` on the host. Review the examples before
installing them together (this replaces existing hooks and enables dotfile sync):

```sh
hooks="${XDG_CONFIG_HOME:-$HOME/.config}/aibox/hooks"
install -d "$hooks"
install -m700 examples/post-up examples/post-down examples/herdr-machine "$hooks/"
```

For Herdr alone, install only `herdr-machine` and call `./hooks/herdr-machine up`
from your `post-up` script and `./hooks/herdr-machine down` from `post-down`.

The example `post-up` waits for the guest service and adds the default
session to your Herdr sidebar. Labels show the project name first, followed by
the parent directory, e.g. `app (~/projects)`.
Paths outside your home stay absolute. Herdr 0.9.5 limits
labels to 128 bytes. Registration requires noninteractive SSH access, including
host key verification (see below). Failure only produces a warning; the VM stays up.

The helper reuses a saved machine matching the path label, SSH URL and default
session. The example `post-down` removes all such matches, including manually added ones,
even if the VM is already stopped. Entries with other labels are left alone.

You can also attach directly from the project directory using the existing SSH forward:

```sh
herdr --remote "ssh://agent@localhost:$(cat .aibox/ssh_port)"
```

Start your coding agent in a Herdr pane to control it from the host. Detaching
leaves the pane running until the VM shuts down. No extra port is required.

### Using the `aibox` Git remote across restarts

The VM generates a fresh SSH host key after each `aibox down` / `aibox up`.
Unlike `aibox ssh`, Herdr, `git push aibox` and `git pull aibox` use your host's
normal SSH settings, so they may report that the host key has changed.

On a trusted workstation, you can skip host authentication for `agent@localhost`
by adding this to `~/.ssh/config` before any `Host *` defaults:

```sshconfig
Match originalhost localhost user agent
    NoHostAuthenticationForLocalhost yes
    ForwardAgent no
```

This covers all project ports without changing the remote URL. It also covers
any other SSH connection to `agent@localhost`, not just aibox. QEMU binds the
port to loopback, but if another local process takes the port while the VM is
down, SSH won't detect the impersonation and a push could send it your code.

## Architecture

This project only consists of a few wrapper scripts which run the agent inside
a VM using QEMU. In restricted mode, the guest's only network exit is a local
`mitmdump` process. Each project has its own port, PID and diagnostic log
(`.aibox/mitmdump.log`), but all instances sign with the same host-only CA.
HTTPS interception is enabled; there is no domain allowlist. Clients that ignore
system roots or pin certificates may not work.

### Optional HTTPS tokens

`aibox up` reports which host-side credential file it selects:

1. `.aibox/credentials.json` in the project root, if present.
2. Otherwise, `${XDG_CONFIG_HOME:-$HOME/.config}/aibox/credentials.json`, if present.
3. Otherwise, credential injection is disabled.

Files are **never merged**. To opt a project out of global credentials, put
`{}` in its `.aibox/credentials.json`. Deleting that file restores the fallback.
Use regular files, not symlinks. An invalid or unreadable project file fails
startup instead of falling back to global credentials.

**Every box without a project file can use the global rules.** Only configure
credentials there that you trust all such guests to use. Keep both files under
host control: their commands run on the host.

Both files use the same format. Map each
exact HTTPS destination to a host-side command and the authentication formats
that may use its output. A hostname
alone means port 443 only. Use `hostname:port` for any other port. Rules and
cached tokens are separate for each hostname and port:

```json
{
  "api.github.com": {
    "command": ["gopass", "show", "-o", "development/github/token"],
    "headers": {"Authorization": ["Bearer AIBOX_AUTH_TOKEN", "token AIBOX_AUTH_TOKEN"]}
  },
  "gitlab.example.com": {
    "command": ["gopass", "show", "-o", "development/gitlab/token"],
    "headers": {
      "Authorization": ["Bearer AIBOX_AUTH_TOKEN"],
      "PRIVATE-TOKEN": ["AIBOX_AUTH_TOKEN"]
    },
    "basic_auth": true
  },
  "pve.example.com:8006": {
    "command": ["gopass", "show", "-o", "development/proxmox/reader"],
    "headers": {"Authorization": ["PVEAPIToken=AIBOX_AUTH_TOKEN"]}
  }
}
```

**Migration:** Bare command arrays and `git_username` are no longer accepted.
Move each array into `command`, remove `git_username`, and enable `headers`,
`basic_auth`, or both. No authentication formats are enabled implicitly.
Restart the box to reload rules and clear cached credentials.

By default, the proxy caches each credential until it stops. Add `"cache_ttl": 900`
to an endpoint rule to reuse the result for 900 seconds after lookup. The next
matching request after expiry runs the command again. Set `cache_ttl` to `0`
to run the command for every matching header. Only nonnegative integer seconds
are accepted. For expiring tokens, choose a TTL shorter than the minimum remaining
lifetime guaranteed by the command. If lookup fails, the proxy returns HTTP 502
instead of reusing an expired token.

Each header maps to a nonempty list of complete values containing exactly one
`AIBOX_AUTH_TOKEN`. For example, `"X-API-Key": ["AIBOX_AUTH_TOKEN"]` enables
an API key header. Use printable ASCII without surrounding whitespace. Header
names and HTTP authorization schemes are case-insensitive; the rest of the
value must match exactly. Duplicate request fields are skipped. Use only
credential headers, never routing, proxy or framing fields. `basic_auth: true`
separately enables replacement of an exact placeholder password in HTTP Basic.

Inside the VM, use the public placeholder
`AIBOX_AUTH_TOKEN` for any configured host. For example:

```sh
curl -H 'Authorization: Bearer AIBOX_AUTH_TOKEN' https://api.github.com/user
GITLAB_TOKEN=AIBOX_AUTH_TOKEN glab api --hostname gitlab.example.com user
```

For Proxmox, the host command must print the **full token value**, for example
`reader@pve!audit=fictional-secret`, without the `PVEAPIToken=` prefix. Keep the
value on the host. Use a read-only token with permission to list nodes and a
server certificate trusted by the host proxy. To verify authentication from the
VM, run this read-only request and check for HTTP 200 and the expected nodes:

```sh
curl --fail --show-error --silent --write-out '\nHTTP %{http_code}\n' \
  -H 'Authorization: PVEAPIToken=AIBOX_AUTH_TOKEN' \
  https://pve.example.com:8006/api2/json/nodes
```

For Git over HTTPS, supply the usual username (`oauth2` for GitLab OAuth) and
`AIBOX_AUTH_TOKEN` as the password. For noninteractive Git commands, configure
Git **inside the VM** once per HTTPS host (replace `gitlab.example.com`):

```sh
git config --global credential.https://gitlab.example.com.username oauth2
git config --global credential.https://gitlab.example.com.helper \
  '!f() { if test "$1" = get; then echo password=AIBOX_AUTH_TOKEN; fi; }; f'
```

Then use a plain HTTPS remote URL, with no username or password embedded. Git
asks its credential helpers when the server challenges it; without a helper or
interactive credentials, it can fail before sending any Basic header. The
client supplies the username.

The proxy selects the secret by verified HTTPS destination, not by placeholder.
Configure Git and API endpoints separately if they differ. URLs, bodies and
unconfigured headers are never searched. The agent can use the configured credentials on those hosts,
so keep the host tokens narrowly scoped.

### Storage and updates

All boxes boot the last image built by `flake/build.sh` in QEMU snapshot mode.
Root writes go to a temporary overlay and disappear when QEMU exits. `/home/agent`
persists in `.aibox/workspace`; nothing else is exported. `repoinit` still creates
both the agent checkout and its bare Git remote there. You can inspect ordinary
files at `.aibox/workspace/<repo>` from the host. Avoid concurrent edits and treat
the checkout, Git config, hooks and editor plugins as untrusted. Ignore `.aibox/`
in every host repository: home can contain credentials. QEMU's `mapped-xattr`
stores guest permissions in extended attributes and encodes symlinks as files;
host Git mode/link diffs can be misleading. Preserve xattrs in workspace backups.

Run `flake/build.sh` from `flake/` to publish an updated base. The next `up`
uses it; running boxes keep their pinned base until `down`. To rotate the CA,
stop the boxes, replace the host CA, and rebuild with the new public certificate
before starting them again.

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
