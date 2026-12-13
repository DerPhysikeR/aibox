"""Exercise the addon hooks without a VM, mitmdump, or a real secret."""
import base64
import importlib.util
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
        addon.rules = addon.load_rules(Mock(read_text=Mock(return_value='{"api.example.com":["printf","test-token"]}')))
        self.req = NS(method='GET', path='/', scheme='https', host=domain, port=443, headers=Headers(host=domain), authority='')
        self.flow = NS(request=self.req, server_conn=NS(address=(domain, 443), tls=True, sni=domain),
                       client_conn=NS(tls=True, sni=domain), response=None)

    def proxmox_request(self):
        addon.rules = addon.load_rules(Mock(read_text=Mock(return_value='''{
            "api.example.com:8006": ["printf", "reader@pve!audit=fictional-secret"]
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
                                 ('authorization', basic), ('private-token', str)]:
            self.req.headers[header] = template(addon.PLACEHOLDER)
            addon.requestheaders(self.flow)
            self.assertEqual(self.req.headers[header], template('test-token'))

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
            "api.example.com": ["printf", "default"],
            "api.example.com:8006": ["printf", "custom"],
            "other.example.com:443": ["printf", "other"]
        }''')))
        with patch.object(addon.subprocess, 'run', wraps=addon.subprocess.run) as run:
            for _ in range(2):
                self.assertEqual(addon.token_for(('api.example.com', 443)), 'default')
                self.assertEqual(addon.token_for(('api.example.com', 8006)), 'custom')
                self.assertEqual(addon.token_for(('other.example.com', 443)), 'other')
            self.assertEqual(run.call_count, 3)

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
            addon.rules[(self.req.host, self.req.port)] = argv
            addon.requestheaders(self.flow)
            self.assertEqual(self.flow.response, 502)
            self.assertNotIn('authorization', self.req.headers)
            self.assertNotIn((self.req.host, self.req.port), addon.token_cache)

    def test_invalid_config(self):
        for content in ['[]', '{"*.example.com":["cmd"]}', '{"example.com":"cmd"}',
                        '{"example.com":["cmd"],"example.com:443":["other"]}',
                        '{"example.com:":["cmd"]}', '{"example.com:0":["cmd"]}',
                        '{"example.com:65536":["cmd"]}', '{"example.com:8006/path":["cmd"]}',
                        '{"example.com":{"command":["cmd"],"git_username":"user:name"}}']:
            with self.assertRaises(ValueError):
                addon.load_rules(Mock(read_text=Mock(return_value=content)))


if __name__ == '__main__':
    unittest.main()
