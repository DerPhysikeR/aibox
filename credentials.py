"""Host-side mitmdump addon. Only the launcher selects the command file."""
import base64
import json
import os
import re
import subprocess
from pathlib import Path

from mitmproxy import http


# Canonical ASCII DNS names (use punycode for internationalized domains).
LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
DOMAIN = re.compile(rf"{LABEL}(?:\.{LABEL})*")


def load_rules(path):
    rules = json.loads(path.read_text(encoding='utf-8'))
    if not isinstance(rules, dict):
        raise ValueError
    parsed = {}
    for domain, entry in rules.items():
        if not DOMAIN.fullmatch(domain) or len(domain) > 253:
            raise ValueError
        username = None
        if isinstance(entry, dict):
            if 'command' not in entry or entry.keys() - {'command', 'git_username'}:
                raise ValueError
            argv = entry['command']
            if 'git_username' in entry:
                username = entry['git_username']
                # Basic uses ':' to separate the username from the password.
                if not isinstance(username, str) or not re.fullmatch(r'[!-9;-~]+', username):
                    raise ValueError
        else:
            argv = entry
        if not isinstance(argv, list) or not argv or not all(
            isinstance(arg, str) and arg and '\0' not in arg for arg in argv
        ):
            raise ValueError
        parsed[domain] = (argv, username)
    return parsed


def load(loader):
    global rules
    try:
        rules = load_rules(Path(os.environ['AIBOX_CREDENTIALS']))
    except (OSError, ValueError):
        raise SystemExit('Invalid or unreadable aibox credentials config') from None


# Each box runs a dedicated mitmdump process; stopping it drops this cache.
token_cache = {}


def token_for(domain):
    if domain not in token_cache:
        result = subprocess.run(rules[domain][0], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                cwd=Path.home(), timeout=10, check=True)
        token = result.stdout.removesuffix(b'\n').removesuffix(b'\r')
        if not re.fullmatch(rb'[!-~]+', token):
            raise ValueError
        token_cache[domain] = token.decode('ascii')
    return token_cache[domain]


def is_git_fetch(req):
    path, _, query = req.path.partition('?')
    return ((req.method == 'GET' and path.endswith('/info/refs') and query == 'service=git-upload-pack')
            or (req.method == 'POST' and path.endswith('/git-upload-pack')))


def requestheaders(flow):
    req = flow.request
    domain = req.host.lower()
    if req.scheme != 'https' or req.port != 443 or domain not in rules:
        return

    # Do not trust a client-supplied Host header to select a secret. Require
    # the CONNECT destination and any virtual-host selectors to agree.
    dest = flow.server_conn.address
    authorities = req.headers.get_all('host') + ([req.authority] if req.authority else [])
    if (not flow.client_conn.tls or not flow.server_conn.tls
            or not dest or (dest[0].lower(), dest[1]) != (domain, 443)
            or any(a.lower() not in (domain, domain + ':443') for a in authorities)
            or any(s and s.lower() != domain for s in (flow.client_conn.sni, flow.server_conn.sni))):
        flow.response = http.Response.make(403, b'Credential destination mismatch')
        return

    try:
        token = token_for(domain)
        username = rules[domain][1]
        if username is not None and is_git_fetch(req):
            encoded = base64.b64encode(f'{username}:{token}'.encode('ascii')).decode('ascii')
            req.headers['authorization'] = 'Basic ' + encoded
        else:
            req.headers['authorization'] = 'Bearer ' + token
    except (OSError, ValueError, subprocess.SubprocessError):
        flow.response = http.Response.make(502, b'Credential lookup failed')
