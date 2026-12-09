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
PLACEHOLDER = 'AIBOX_AUTH_TOKEN'


def load_rules(path):
    rules = json.loads(path.read_text(encoding='utf-8'))
    if not isinstance(rules, dict):
        raise ValueError
    parsed = {}
    for domain, entry in rules.items():
        if not DOMAIN.fullmatch(domain) or len(domain) > 253:
            raise ValueError
        if isinstance(entry, dict):
            if 'command' not in entry or entry.keys() - {'command', 'git_username'}:
                raise ValueError
            argv = entry['command']
            if 'git_username' in entry:
                username = entry['git_username']
                # Accept legacy configs; Basic now uses the client-supplied username.
                if not isinstance(username, str) or not re.fullmatch(r'[!-9;-~]+', username):
                    raise ValueError
        else:
            argv = entry
        if not isinstance(argv, list) or not argv or not all(
            isinstance(arg, str) and arg and '\0' not in arg for arg in argv
        ):
            raise ValueError
        parsed[domain] = argv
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
        result = subprocess.run(rules[domain], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                cwd=Path.home(), timeout=10, check=True)
        token = result.stdout.removesuffix(b'\n').removesuffix(b'\r')
        if not re.fullmatch(rb'[!-~]+', token):
            raise ValueError
        token_cache[domain] = token.decode('ascii')
    return token_cache[domain]


def replace_authorization(value, domain):
    scheme, _, credential = value.partition(' ')
    if scheme.lower() in ('bearer', 'token') and credential == PLACEHOLDER:
        return f'{scheme} {token_for(domain)}'
    if scheme.lower() == 'basic':
        try:
            decoded = base64.b64decode(credential, validate=True)
        except ValueError:
            return None
        username, _, password = decoded.partition(b':')
        if password == PLACEHOLDER.encode('ascii'):
            pair = username + b':' + token_for(domain).encode('ascii')
            return scheme + ' ' + base64.b64encode(pair).decode('ascii')
    return None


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
        auth = req.headers.get_all('authorization')
        if len(auth) == 1:
            replacement = replace_authorization(auth[0], domain)
            if replacement is not None:
                req.headers['authorization'] = replacement
        if req.headers.get_all('private-token') == [PLACEHOLDER]:
            req.headers['private-token'] = token_for(domain)
    except (OSError, ValueError, subprocess.SubprocessError):
        flow.response = http.Response.make(502, b'Credential lookup failed')
