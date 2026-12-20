#!/usr/bin/env -S python3 -I
"""Project-local aibox launcher."""

import errno
import fcntl
import os
import random
import re
import signal
import subprocess as sp
import sys
import time
from dataclasses import dataclass
from pathlib import Path


HOST = 'agent@localhost'
USAGE = ('Usage: aibox {init|up [--no-restrict]|down [--skip-pre-down]|repoinit|'
         'ssh [OPTIONS] [-- COMMAND ...]|forward PORT [PORT ...]}')


def read_port(path, default):
    try:
        return path.read_text().rstrip('\n')
    except OSError:
        return default


@dataclass(frozen=True)
class BoxConfig:
    project: Path
    local: Path
    config: Path
    ssh_port: str
    proxy_port: str

    @classmethod
    def from_project(cls):
        project = Path(os.fsdecode(sp.check_output(['git', 'rev-parse', '--show-toplevel'])).rstrip('\n'))
        local = project / '.aibox'
        config = Path(os.environ.get('XDG_CONFIG_HOME') or Path.home() / '.config') / 'aibox'
        return cls(project, local, config, read_port(local / 'ssh_port', '2222'),
                   read_port(local / 'proxy_port', '8888'))

    @property
    def workspace(self):
        return self.local / 'workspace'

    @property
    def ssh_options(self):
        return ['-p', self.ssh_port, '-o', 'StrictHostKeyChecking=no',
                '-o', 'UserKnownHostsFile=/dev/null', '-o', 'ConnectTimeout=30']

    def require_workspace(self):
        if not self.workspace.is_dir() or self.workspace.is_symlink():
            sys.exit('Missing or invalid workspace.')

    def credentials(self):
        # A project file replaces all defaults. A dangling symlink is not an opt-out.
        for directory in (self.local, self.config):
            path = directory / 'credentials.json'
            if not path.exists() and not path.is_symlink():
                continue
            if not path.is_file() or path.is_symlink() or self.local.is_symlink():
                sys.exit(f'Expected a regular credentials file and non-symlink .aibox directory: {path}')
            return path
        return None


def init(box):
    ports = [box.local / 'ssh_port', box.local / 'proxy_port']
    if not box.workspace.exists() and not any(p.exists() for p in ports):
        box.workspace.mkdir()
    box.require_workspace()
    if not all(p.is_file() for p in ports):
        for path, port in zip(ports, random.sample(range(1025, 65536), 2)):
            path.write_text(f'{port}\n')


def proxy_ready(box):
    return sp.run(['nc', '-z', '127.0.0.1', box.proxy_port]).returncode == 0


def start_proxy(box):
    ca = box.config / 'mitmproxy'
    key = ca / 'mitmproxy-ca.pem'
    if not key.exists() or not key.stat().st_size:
        sys.exit(f'Missing signing CA in {ca}; follow the README setup first.')
    if (box.local / 'mitmdump.pid').exists() or proxy_ready(box):
        sys.exit('Proxy PID file exists or port already in use; check .aibox before restarting.')

    args = ['nohup', 'mitmdump']
    credentials = box.credentials()
    if credentials:
        print(f'Using credentials: {credentials}')
        os.environ['AIBOX_CREDENTIALS'] = str(credentials)
        args.extend(['-s', Path(__file__).resolve().with_name('credentials.py'), '--set', 'ssl_insecure=false'])
    else:
        print('No credential file configured.')
    args.extend(['--listen-host', '127.0.0.1', '--listen-port', box.proxy_port,
                 '--set', f'confdir={ca}', '--set', 'flow_detail=0', '--set', 'onboarding=false'])
    with (box.local / 'mitmdump.log').open('ab') as log:
        return sp.Popen(args, stdin=sp.DEVNULL, stdout=log, stderr=sp.STDOUT)


def start_vm(box, base, restrict):
    disk = str(base / 'nixos.qcow2').replace(',', ',,')
    workspace = str(box.workspace).replace(',', ',,')
    network = (f'user,model=virtio,hostfwd=tcp:127.0.0.1:{box.ssh_port}-:22,'
               + ('restrict=on,' if restrict else '')
               + f'guestfwd=tcp:10.0.2.100:8888-cmd:nc 127.0.0.1 {box.proxy_port}')
    sp.run([
        'qemu-system-x86_64', '-monitor', 'unix:monitor.sock,server=on,wait=off',
        '-accel', 'kvm', '-daemonize', '-pidfile', box.local / 'qemu.pid',
        '-cpu', 'host', '-display', 'none', '-m', '4G', '-smp', '2',
        '-drive', f'file={disk},format=qcow2,if=virtio,snapshot=on',
        # Already-built workspace images use the SMBIOS product to enable the home mount.
        '-smbios', 'type=1,product=aibox-workspace',
        '-virtfs', f'local,path={workspace},mount_tag=aibox-home,security_model=mapped-xattr,id=home',
        '-nic', network,
    ], cwd=box.local, check=True)


def up(box, restrict):
    if not restrict:
        print('WARNING: network restriction disabled, the VM has full internet access.')
    box.require_workspace()
    if (box.local / 'qemu.pid').exists():
        sys.exit('Check existing qemu.pid before starting.')
    try:
        base = (box.config / 'workspace-image').resolve(strict=True)
    except (OSError, RuntimeError):
        sys.exit('Build the base image with flake/build.sh.')
    print('Starting AI box...')
    pidfile = box.local / 'mitmdump.pid'
    root = box.local / 'running-image'
    proxy = start_proxy(box)
    try:
        pidfile.write_text(f'{proxy.pid}\n')
        for _ in range(100):
            if proxy.poll() is not None or proxy_ready(box):
                break
            time.sleep(0.1)
        if proxy.poll() is not None or not proxy_ready(box):
            sys.exit(f"Proxy startup failed; see {box.local / 'mitmdump.log'}")
        sp.run(['nix-store', '--add-root', root, '--realise', base], stdout=sp.DEVNULL, check=True)
        start_vm(box, base, restrict)
    except BaseException:
        proxy.terminate()
        pidfile.unlink(missing_ok=True)
        root.unlink(missing_ok=True)
        raise

    # Once QEMU has daemonized, hook failure must leave the VM and proxy running.
    if not run_hook(box, 'post-up'):
        sys.exit('Post-up hook failed. VM still running; inspect with aibox ssh, then run aibox down and retry.')


def signal_pid(pid, sig):
    if not re.fullmatch(r'[1-9][0-9]*', pid):
        return False
    try:
        os.kill(int(pid), sig)
        return True
    except (OSError, OverflowError, ValueError):
        return False


def stop_vm(box, skip_pre_down):
    pidfile = box.local / 'qemu.pid'
    if not pidfile.exists():
        return
    pid = pidfile.read_text().strip()
    if not skip_pre_down and signal_pid(pid, 0) and not run_hook(box, 'pre-down'):
        sys.exit('pre-down failed; shutdown aborted. Fix the hook or run aibox down --skip-pre-down.')
    if (box.local / 'monitor.sock').is_socket():
        # ACPI power button works even if SSH refused to start.
        sp.run(['timeout', '2', 'nc', '-U', 'monitor.sock'], cwd=box.local,
               input=b'system_powerdown\n', stdout=sp.DEVNULL)
    else:
        sp.run(['ssh', *box.ssh_options, HOST, 'sudo systemctl --no-block poweroff'])
    for _ in range(120):
        if not signal_pid(pid, 0):
            break
        time.sleep(0.5)
    if signal_pid(pid, 0):
        sys.exit('Guest has not stopped; leaving running state intact.')
    proxy = box.local / 'mitmdump.pid'
    if proxy.exists():
        signal_pid(proxy.read_text().strip(), signal.SIGTERM)
    for path in (proxy, pidfile, box.local / 'running-image'):
        path.unlink(missing_ok=True)


def run_hook(box, name):
    hook = box.config / 'hooks' / name
    # Never resolve a hook relative to the project or its workspace.
    if not hook.is_absolute() or not hook.is_file() or not os.access(hook, os.X_OK):
        return True
    if name == 'post-up':
        deadline = time.monotonic() + 30
        probe = ['timeout', '3', 'ssh', '-n', '-o', 'BatchMode=yes', *box.ssh_options, HOST, 'true']
        while sp.run(probe, stderr=sp.DEVNULL).returncode:
            if time.monotonic() >= deadline:
                print('Timed out waiting for SSH before post-up.', file=sys.stderr)
                return False
            time.sleep(1)
    env = dict(os.environ, AIBOX_PROJECT=str(box.project), AIBOX_SSH_HOST=HOST,
               AIBOX_SSH_PORT=box.ssh_port, PWD=str(box.config))
    try:
        return sp.run([hook], cwd=box.config, env=env).returncode == 0
    except OSError as error:
        # Bash also runs executable text hooks without a shebang.
        if error.errno == errno.ENOEXEC:
            return sp.run(['bash', hook], cwd=box.config, env=env).returncode == 0
        print(error, file=sys.stderr)
        return False


def repoinit(box):
    name = box.project.name
    url = f'ssh://{HOST}:{box.ssh_port}/home/agent/.remotes/{name}.git'
    ssh = ['ssh', *box.ssh_options, HOST]
    sp.run([*ssh, f'mkdir -p ~/.remotes && git init --bare --initial-branch=main ~/.remotes/{name}.git'],
           check=True)
    if sp.run(['git', 'remote', 'set-url', 'aibox', url], stderr=sp.DEVNULL).returncode:
        sp.run(['git', 'remote', 'add', 'aibox', url], check=True)
    sp.run(['git', 'push', 'aibox', 'main'], check=True)
    sp.run([*ssh, f'cd ~ && git clone ~/.remotes/{name}.git {name}'], check=True)


def forward_options(ports):
    if not ports:
        sys.exit('Usage: aibox forward PORT [PORT ...]')
    options = ['-N', '-o', 'ExitOnForwardFailure=yes']
    for port in ports:
        if not re.fullmatch('[1-9][0-9]{0,4}', port) or int(port) > 65535:
            sys.exit(f'Invalid port: {port} (expected 1-65535)')
        options.extend(['-L', f'127.0.0.1:{port}:127.0.0.1:{port}'])
    return options


def interrupted(signum, frame):
    # Unwind startup cleanup like the Bash launcher's EXIT trap.
    sys.exit(128 + signum)


def main(command='', *args):
    os.umask(0o077)
    box = BoxConfig.from_project()
    if command == 'repoinit':
        return repoinit(box)
    if command in ('ssh', 'forward'):
        if command == 'forward':
            args = forward_options(args)
        split = args.index('--') if '--' in args else len(args)
        os.execvp('ssh', ['ssh', *box.ssh_options, *args[:split], HOST, *args[split + 1:]])
    if command not in ('init', 'up', 'down'):
        print(USAGE)
        sys.exit(1)

    box.local.mkdir(exist_ok=True)
    # Python file descriptors are non-inheritable, including for hooks and daemons.
    with (box.local / 'launcher.lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit('Another launcher operation is in progress.')
        if command == 'init':
            init(box)
        elif command == 'up':
            for sig in (signal.SIGHUP, signal.SIGTERM):
                if signal.getsignal(sig) != signal.SIG_IGN:
                    signal.signal(sig, interrupted)
            up(box, restrict=not args or args[0] != '--no-restrict')
        else:
            if args and args != ('--skip-pre-down',):
                sys.exit(USAGE)
            print('Stopping AI box...')
            stop_vm(box, skip_pre_down=bool(args))
            if not run_hook(box, 'post-down'):
                sys.exit('post-down failed. VM stopped; run aibox down again to retry cleanup.')


if __name__ == '__main__':
    sys.stdout.reconfigure(line_buffering=True)
    try:
        main(*sys.argv[1:])
    except sp.CalledProcessError as error:
        sys.exit(error.returncode if error.returncode > 0 else 128 - error.returncode)
    except OSError as error:
        sys.exit(str(error))
    except KeyboardInterrupt:
        sys.exit(130)
