"""Host-side mitmdump addon. Only the launcher selects the command file."""
import base64
import json
import os
import re
import subprocess
import time
from pathlib import Path
from typing import NamedTuple

from mitmproxy import http


# Canonical ASCII DNS names (use punycode for internationalized domains).
LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
DOMAIN = re.compile(rf"{LABEL}(?:\.{LABEL})*")
PLACEHOLDER = 'AIBOX_AUTH_TOKEN'


# Never inject credentials into routing, proxy or message framing fields.
RESERVED = {
    'host', 'connection', 'keep-alive', 'content-length', 'transfer-encoding',
    'te', 'trailer', 'upgrade', 'expect', 'forwarded', 'via', 'http2-settings',
    'x-real-ip', 'x-original-url', 'x-rewrite-url',
}


class Rule(NamedTuple):
    command: list[str]
    headers: dict[str, set[str]]
    basic_auth: bool
    cache_ttl: int | None


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError
    return obj


def normalize(name, value):
    # HTTP auth schemes are case-insensitive, credentials are not.
    scheme, space, rest = value.partition(' ')
    if name == 'authorization' and space and re.fullmatch(r'[A-Za-z0-9.-]+', scheme):
        return scheme.lower() + space + rest
    return value


def parse_rule(entry):
    if not isinstance(entry, dict) or entry.keys() - {'command', 'headers', 'basic_auth', 'cache_ttl'}:
        raise ValueError
    ttl = entry.get('cache_ttl')
    if 'cache_ttl' in entry and (type(ttl) is not int or ttl < 0):
        raise ValueError
    argv = entry.get('command')
    if not isinstance(argv, list) or not argv or not all(
        isinstance(arg, str) and arg and '\0' not in arg for arg in argv
    ):
        raise ValueError
    basic = entry.get('basic_auth', False)
    headers = entry.get('headers', {})
    if not isinstance(basic, bool) or not isinstance(headers, dict) or not (basic or headers):
        raise ValueError
    parsed = {}
    for key, templates in headers.items():
        name = key.lower()
        if (not re.fullmatch(r'[A-Za-z0-9-]+', key) or name in RESERVED or name in parsed
                or name.startswith(('proxy-', 'x-forwarded-'))
                or not isinstance(templates, list) or not templates):
            raise ValueError
        parsed[name] = set()
        for template in templates:
            if (not isinstance(template, str) or not re.fullmatch(r'[ -~]+', template)
                    or template.strip() != template or template.count(PLACEHOLDER) != 1):
                raise ValueError
            value = normalize(name, template)
            if value in parsed[name] or (name == 'authorization' and value.startswith('basic ')):
                raise ValueError
            parsed[name].add(value)
    if basic:
        parsed.setdefault('authorization', set())
    return Rule(argv, parsed, basic, ttl)


def load_rules(path):
    rules = json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique_object)
    if not isinstance(rules, dict):
        raise ValueError
    parsed = {}
    for key, entry in rules.items():
        domain, sep, port = key.partition(':')
        if not DOMAIN.fullmatch(domain) or len(domain) > 253:
            raise ValueError
        if sep and (not re.fullmatch(r'[1-9][0-9]{0,4}', port) or int(port) > 65535):
            raise ValueError
        endpoint = (domain, int(port) if sep else 443)
        if endpoint in parsed:  # Bare hostname and explicit :443 are the same endpoint.
            raise ValueError
        parsed[endpoint] = parse_rule(entry)
    return parsed


def load(loader):
    global rules
    try:
        rules = load_rules(Path(os.environ['AIBOX_CREDENTIALS']))
    except (OSError, ValueError):
        raise SystemExit('Invalid or unreadable aibox credentials config. Each endpoint needs '
                         'a command and explicit headers or basic_auth; see README.md.') from None


# Each box runs a dedicated mitmdump process; stopping it drops this cache.
token_cache = {}


def token_for(endpoint):
    rule = rules[endpoint]
    if endpoint in token_cache:
        token, cached_at = token_cache[endpoint]
        if rule.cache_ttl is None or time.monotonic() - cached_at < rule.cache_ttl:
            return token
        del token_cache[endpoint]

    result = subprocess.run(rule.command, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            cwd=Path.home(), timeout=10, check=True)
    raw = result.stdout.removesuffix(b'\n').removesuffix(b'\r')
    if not re.fullmatch(rb'[!-~]+', raw):
        raise ValueError
    token = raw.decode('ascii')
    if rule.cache_ttl != 0:
        token_cache[endpoint] = (token, time.monotonic())
    return token


def replace_basic(value, endpoint):
    scheme, _, credential = value.partition(' ')
    if scheme.lower() == 'basic':
        try:
            decoded = base64.b64decode(credential, validate=True)
        except ValueError:
            return None
        username, _, password = decoded.partition(b':')
        if password == PLACEHOLDER.encode('ascii'):
            pair = username + b':' + token_for(endpoint).encode('ascii')
            return scheme + ' ' + base64.b64encode(pair).decode('ascii')
    return None


def requestheaders(flow):
    req = flow.request
    domain = req.host.lower()
    endpoint = (domain, req.port)
    if req.scheme != 'https' or endpoint not in rules:
        return

    # Do not trust a client-supplied Host header to select a secret. Require
    # the CONNECT destination and any virtual-host selectors to agree.
    dest = flow.server_conn.address
    authorities = req.headers.get_all('host') + ([req.authority] if req.authority else [])
    allowed = {f'{domain}:{req.port}'}
    if req.port == 443:
        allowed.add(domain)
    if (not flow.client_conn.tls or not flow.server_conn.tls
            or not dest or (dest[0].lower(), dest[1]) != endpoint
            or not authorities or any(a.lower() not in allowed for a in authorities)
            or any(s and s.lower() != domain for s in (flow.client_conn.sni, flow.server_conn.sni))):
        flow.response = http.Response.make(403, b'Credential destination mismatch')
        return

    try:
        rule = rules[endpoint]
        for name, templates in rule.headers.items():
            values = req.headers.get_all(name)
            if len(values) != 1:
                continue
            value = values[0]
            if normalize(name, value) in templates:
                req.headers[name] = value.replace(PLACEHOLDER, token_for(endpoint))
            elif name == 'authorization' and rule.basic_auth:
                replacement = replace_basic(value, endpoint)
                if replacement is not None:
                    req.headers[name] = replacement
    except (OSError, ValueError, subprocess.SubprocessError):
        flow.response = http.Response.make(502, b'Credential lookup failed')
