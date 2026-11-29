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

    def test_inject(self):
        self.req.headers['authorization'] = 'old'
        addon.requestheaders(self.flow)
        self.assertEqual(self.req.headers['authorization'], 'Bearer test-token')

    def test_git_default_is_bearer(self):
        self.req.path = '/repo/info/refs?service=git-upload-pack'
        addon.requestheaders(self.flow)
        self.assertEqual(self.req.headers['authorization'], 'Bearer test-token')

    def test_git_username(self):
        config = '{"api.example.com":{"command":["printf","test-token"],"git_username":"my-user"}}'
        addon.rules = addon.load_rules(Mock(read_text=Mock(return_value=config)))
        basic = 'Basic ' + base64.b64encode(b'my-user:test-token').decode()
        bearer = 'Bearer test-token'
        for method, path, expected in [
            ('GET', '/group/project.git/info/refs?service=git-upload-pack', basic),
            ('POST', '/group/project.git/git-upload-pack', basic),
            ('GET', '/api/v4/user', bearer),
            ('GET', '/other/project/info/refs?service=git-upload-pack', basic),
            ('GET', '/other/project/git-upload-pack', bearer),
            ('POST', '/group/project.git/git-receive-pack', bearer),
            ('GET', '/group/project.git/info/refs?service=git-receive-pack', bearer),
        ]:
            self.req.method, self.req.path = method, path
            addon.requestheaders(self.flow)
            self.assertEqual(self.req.headers['authorization'], expected)

    def test_cache_per_domain(self):
        first, second = self.req.host, 'other.example.com'
        addon.rules[second] = (['printf', 'another-token'], None)
        with patch.object(addon.subprocess, 'run', wraps=addon.subprocess.run) as run:
            for domain in (first, second, first, second):
                self.assertEqual(addon.token_for(domain), 'test-token' if domain == first else 'another-token')
            self.assertEqual(run.call_count, 2)

    def test_scope(self):
        with patch.object(addon.subprocess, 'run') as run:
            for scheme, host, port in [('http', self.req.host, 443), ('https', self.req.host, 8443),
                                       ('https', 'sub.api.example.com', 443)]:
                self.req.scheme, self.req.host, self.req.port = scheme, host, port
                addon.requestheaders(self.flow)
                self.assertIsNone(self.flow.response)
            run.assert_not_called()

    def test_spoofed_destination(self):
        self.flow.server_conn.address = ('other.example.com', 443)
        with patch.object(addon.subprocess, 'run') as run:
            addon.requestheaders(self.flow)
            run.assert_not_called()
        self.assertEqual(self.flow.response, 403)

    def test_fail_closed(self):
        for argv in [['false'], ['printf', 'first\nsecond']]:
            addon.rules[self.req.host] = (argv, None)
            addon.requestheaders(self.flow)
            self.assertEqual(self.flow.response, 502)
            self.assertNotIn('authorization', self.req.headers)
            self.assertNotIn(self.req.host, addon.token_cache)

    def test_invalid_config(self):
        for content in ['[]', '{"*.example.com":["cmd"]}', '{"example.com":"cmd"}',
                        '{"example.com":{"command":["cmd"],"git_username":"user:name"}}']:
            with self.assertRaises(ValueError):
                addon.load_rules(Mock(read_text=Mock(return_value=content)))


if __name__ == '__main__':
    unittest.main()
