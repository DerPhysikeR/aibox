"""Host-side mitmdump addon. Only the launcher selects the command file."""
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
    for domain, argv in rules.items():
        if not DOMAIN.fullmatch(domain) or len(domain) > 253:
            raise ValueError
        if not isinstance(argv, list) or not argv or not all(
            isinstance(arg, str) and arg and '\0' not in arg for arg in argv
        ):
            raise ValueError
    return rules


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
        req.headers['authorization'] = 'Bearer ' + token_for(domain)
    except (OSError, ValueError, subprocess.SubprocessError):
        flow.response = http.Response.make(502, b'Credential lookup failed')
