"""Exercise the addon hooks without a VM, mitmdump, or a real secret."""
import base64
import importlib.util
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace as NS
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location('addon', Path(__file__).resolve().parents[1] / 'credentials.py')
addon = importlib.util.module_from_spec(spec)
with patch.dict(sys.modules, mitmproxy=NS(http=NS(Response=NS(make=lambda code, body: code)))):
    spec.loader.exec_module(addon)


class Headers(dict):
    def get_all(self, name):
        return [self[name]] if name in self else []


class Injection(unittest.TestCase):
    def setUp(self):
        domain = 'api.example.com'
        addon.token_cache.clear()
        addon.rules = addon.load_rules(Mock(read_text=Mock(return_value='''{
            "api.example.com": {
                "command": ["printf", "test-token"], "basic_auth": true,
                "headers": {
                    "Authorization": ["Bearer AIBOX_AUTH_TOKEN", "token AIBOX_AUTH_TOKEN"],
                    "PRIVATE-TOKEN": ["AIBOX_AUTH_TOKEN"],
                    "X-Api-Key": ["key=AIBOX_AUTH_TOKEN;scope=read"]
                }
            }
        }''')))
        self.req = NS(method='GET', path='/', scheme='https', host=domain, port=443, headers=Headers(host=domain), authority='')
        self.flow = NS(request=self.req, server_conn=NS(address=(domain, 443), tls=True, sni=domain),
                       client_conn=NS(tls=True, sni=domain), response=None)

    def proxmox_request(self):
        addon.rules = addon.load_rules(Mock(read_text=Mock(return_value='''{
            "api.example.com:8006": {
                "command": ["printf", "reader@pve!audit=fictional-secret"],
                "headers": {"Authorization": ["PVEAPIToken=AIBOX_AUTH_TOKEN"]}
            }
        }''')))
        self.req.path = '/api2/json/nodes'
        self.req.port = 8006
        self.req.headers = Headers(host='api.example.com:8006', authorization='PVEAPIToken=AIBOX_AUTH_TOKEN')
        self.flow.server_conn.address = (self.req.host, 8006)

    def test_proxmox_read_only_request(self):
        self.proxmox_request()
        addon.requestheaders(self.flow)
        self.assertIsNone(self.flow.response)
        self.assertEqual((self.req.method, self.req.path), ('GET', '/api2/json/nodes'))
        self.assertEqual(self.req.headers['authorization'], 'PVEAPIToken=reader@pve!audit=fictional-secret')

    def test_proxmox_scope(self):
        self.proxmox_request()
        with patch.object(addon, 'token_for') as lookup:
            for scheme, port in [('http', 8006), ('https', 443), ('https', 8007)]:
                self.req.scheme, self.req.port = scheme, port
                self.req.headers['host'] = f'{self.req.host}:{port}'
                self.flow.server_conn.address = (self.req.host, port)
                addon.requestheaders(self.flow)
                self.assertIsNone(self.flow.response)
                self.assertEqual(self.req.headers['authorization'], 'PVEAPIToken=AIBOX_AUTH_TOKEN')
            lookup.assert_not_called()

    def test_proxmox_destination_mismatch(self):
        self.proxmox_request()
        server, client = self.flow.server_conn, self.flow.client_conn
        for obj, attr, value in [(server, 'address', (self.req.host, 443)),
                                 (server, 'address', ('other.example.com', 8006)),
                                 (server, 'tls', False), (client, 'tls', False),
                                 (server, 'sni', 'other.example.com'), (client, 'sni', 'other.example.com'),
                                 (self.req, 'authority', 'api.example.com:443'),
                                 (self.req, 'authority', 'other.example.com:8006'),
                                 (self.req, 'headers', Headers(self.req.headers, host=self.req.host))]:
            with self.subTest(attr=attr, value=value), patch.object(obj, attr, value), patch.object(addon, 'token_for') as lookup:
                self.flow.response = None
                addon.requestheaders(self.flow)
                self.assertEqual(self.flow.response, 403)
                lookup.assert_not_called()

    def test_inject(self):
        def basic(password):
            return 'Basic ' + base64.b64encode(('my-user:' + password).encode()).decode()

        for header, template in [('authorization', 'Bearer {}'.format), ('authorization', 'token {}'.format),
                                 ('authorization', 'bEaReR {}'.format), ('authorization', basic),
                                 ('private-token', str), ('x-api-key', 'key={};scope=read'.format)]:
            self.req.headers[header] = template(addon.PLACEHOLDER)
            addon.requestheaders(self.flow)
            self.assertEqual(self.req.headers[header], template('test-token'))

    def test_no_implicit_formats(self):
        self.proxmox_request()
        self.req.headers['private-token'] = addon.PLACEHOLDER
        with patch.object(addon, 'token_for') as lookup:
            for auth in ('Basic ' + base64.b64encode(b'user:AIBOX_AUTH_TOKEN').decode(),
                         'Bearer AIBOX_AUTH_TOKEN', 'PVEAPIToken=AIBOX_AUTH_TOKEN-extra'):
                self.req.headers['authorization'] = auth
                addon.requestheaders(self.flow)
            lookup.assert_not_called()

    def test_duplicate_headers(self):
        self.req.headers['private-token'] = addon.PLACEHOLDER
        original = self.req.headers.get_all
        with patch.object(self.req.headers, 'get_all', side_effect=lambda name: original(name) * 2), \
                patch.object(addon, 'token_for') as lookup:
            addon.requestheaders(self.flow)
            lookup.assert_not_called()

    def test_only_exact_credentials(self):
        self.req.path = '/repo/info/refs?service=git-upload-pack'
        self.req.headers['x-note'] = addon.PLACEHOLDER
        self.req.headers['private-token'] = addon.PLACEHOLDER + '-suffix'
        with patch.object(addon, 'token_for') as lookup:
            for auth in (None, 'Bearer existing', 'Basic !!!', 'Basic dXNlcjpwdw==',
                         'PVEAPIToken=AIBOX_AUTH_TOKEN-extra', 'PVEAPIToken AIBOX_AUTH_TOKEN'):
                if auth:
                    self.req.headers['authorization'] = auth
                before = self.req.headers.copy()
                addon.requestheaders(self.flow)
                self.assertEqual(self.req.headers, before)
                self.assertIsNone(self.flow.response)
            lookup.assert_not_called()

    def test_cache_per_endpoint(self):
        addon.rules = addon.load_rules(Mock(read_text=Mock(return_value='''{
            "api.example.com": {"command": ["printf", "default"], "basic_auth": true},
            "api.example.com:8006": {"command": ["printf", "custom"], "basic_auth": true},
            "other.example.com:443": {"command": ["printf", "other"], "basic_auth": true}
        }''')))
        with patch.object(addon.subprocess, 'run', wraps=addon.subprocess.run) as run:
            for _ in range(2):
                self.assertEqual(addon.token_for(('api.example.com', 443)), 'default')
                self.assertEqual(addon.token_for(('api.example.com', 8006)), 'custom')
                self.assertEqual(addon.token_for(('other.example.com', 443)), 'other')
            self.assertEqual(run.call_count, 3)

    def test_cache_ttl(self):
        endpoint = (self.req.host, self.req.port)
        addon.rules[endpoint] = addon.parse_rule({'command': ['cmd'], 'basic_auth': True, 'cache_ttl': 10})
        with patch.object(addon.time, 'monotonic', return_value=100) as clock, \
                patch.object(addon.subprocess, 'run', side_effect=[NS(stdout=b'first'), NS(stdout=b'next')]):
            self.assertEqual(addon.token_for(endpoint), 'first')
            clock.return_value = 109
            self.assertEqual(addon.token_for(endpoint), 'first')
            clock.return_value = 110
            self.assertEqual(addon.token_for(endpoint), 'next')
            self.assertEqual(addon.token_for(endpoint), 'next')

    def test_zero_ttl(self):
        endpoint = (self.req.host, self.req.port)
        addon.rules[endpoint] = addon.parse_rule({'command': ['cmd'], 'basic_auth': True, 'cache_ttl': 0})
        with patch.object(addon.subprocess, 'run', side_effect=[NS(stdout=b'first'), NS(stdout=b'next')]):
            self.assertEqual(addon.token_for(endpoint), 'first')
            self.assertEqual(addon.token_for(endpoint), 'next')
            self.assertNotIn(endpoint, addon.token_cache)

    def test_expired_lookup_fails_closed_and_retries(self):
        endpoint = (self.req.host, self.req.port)
        addon.rules[endpoint] = addon.rules[endpoint]._replace(cache_ttl=10)
        self.req.headers['private-token'] = addon.PLACEHOLDER
        with patch.object(addon.time, 'monotonic', return_value=100) as clock, \
                patch.object(addon.subprocess, 'run', side_effect=[NS(stdout=b'old'), OSError(), NS(stdout=b'new')]):
            self.assertEqual(addon.token_for(endpoint), 'old')
            clock.return_value = 111
            addon.requestheaders(self.flow)
            self.assertEqual(self.flow.response, 502)
            self.assertEqual(self.req.headers['private-token'], addon.PLACEHOLDER)
            self.assertNotIn(endpoint, addon.token_cache)
            self.assertEqual(addon.token_for(endpoint), 'new')

    def test_scope(self):
        self.req.headers['private-token'] = addon.PLACEHOLDER
        with patch.object(addon.subprocess, 'run') as run:
            for scheme, host, port in [('http', self.req.host, 443), ('https', self.req.host, 8443),
                                       ('https', 'sub.api.example.com', 443)]:
                self.req.scheme, self.req.host, self.req.port = scheme, host, port
                addon.requestheaders(self.flow)
                self.assertIsNone(self.flow.response)
            run.assert_not_called()

    def test_spoofed_destination(self):
        self.req.headers['private-token'] = addon.PLACEHOLDER
        self.flow.server_conn.address = ('other.example.com', 443)
        with patch.object(addon.subprocess, 'run') as run:
            addon.requestheaders(self.flow)
            run.assert_not_called()
        self.assertEqual(self.flow.response, 403)

    def test_fail_closed(self):
        self.req.headers['private-token'] = addon.PLACEHOLDER
        for argv in [['false'], ['printf', 'first\nsecond']]:
            endpoint = (self.req.host, self.req.port)
            addon.rules[endpoint] = addon.rules[endpoint]._replace(command=argv)
            addon.requestheaders(self.flow)
            self.assertEqual(self.flow.response, 502)
            self.assertNotIn('authorization', self.req.headers)
            self.assertNotIn((self.req.host, self.req.port), addon.token_cache)

    def test_invalid_config(self):
        valid = {'command': ['cmd'], 'basic_auth': True}
        configs = [[], {'example.com': valid, 'example.com:443': valid}]
        configs.extend({key: valid} for key in ['*.example.com', 'example.com:', 'example.com:0',
                                                'example.com:65536', 'example.com:8006/path'])
        configs.extend({'example.com': entry} for entry in [
            ['cmd'], {'command': ['cmd']}, dict(valid, git_username='user'),
            dict(valid, basic_auth=1), dict(valid, command=[]), dict(valid, headers=[]),
        ])
        configs.extend({'example.com': dict(valid, cache_ttl=ttl)} for ttl in [-1, True, False, None, 1.5, '60'])
        for config in configs:
            with self.subTest(config=config), self.assertRaises(ValueError):
                addon.load_rules(Mock(read_text=Mock(return_value=json.dumps(config))))
        with self.assertRaises(ValueError):
            addon.load_rules(Mock(read_text=Mock(return_value='{"a":{"command":["x"],"basic_auth":true,"basic_auth":true}}')))

    def test_invalid_templates(self):
        token = addon.PLACEHOLDER
        invalid = [{key: [token]} for key in ['Host', 'Connection', 'Proxy-Authorization', 'Content-Length',
                                               'Transfer-Encoding', 'X-Forwarded-Host', 'bad name', ':authority']]
        invalid.extend({'X-Key': values} for values in [token, [], [None], [token, token], ['missing'],
                                                        [token * 2], [token + '\r\nX: bad']])
        invalid.extend([{'X-Key': [token], 'x-key': [token]}, {'Authorization': ['Basic ' + token]}])
        for headers in invalid:
            with self.subTest(headers=headers), self.assertRaises(ValueError):
                addon.parse_rule({'command': ['cmd'], 'headers': headers})


if __name__ == '__main__':
    unittest.main()
