"""Tests for libexec/ck/owner-api.py: the host and port fetch hands to the connection class.

A url with no port must connect to the scheme's default port, and an IPv6 literal must reach the
connection class as the bare address: http.client otherwise reads the last ":1" of "::1" as a port.
No network is touched: the connection class is a recorder that raises.
"""
import importlib.util
import pathlib
import sys
import unittest
import unittest.mock

sys.dont_write_bytecode = True

ROOT = pathlib.Path(__file__).resolve().parent.parent
PATH = ROOT / "libexec" / "ck" / "owner-api.py"


def load():
    spec = importlib.util.spec_from_file_location("owner_api_under_test", PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Stop(Exception):
    pass


def connected_to(url):
    """The (host, port) fetch passes to the connection class for URL."""
    mod = load()
    seen = []

    def recorder(host, port=None, *args, **kwargs):
        seen.append((host, port))
        raise Stop

    base = mod.read_base(url)
    with unittest.mock.patch.object(mod.http.client, "HTTPConnection", recorder), \
            unittest.mock.patch.object(mod.http.client, "HTTPSConnection", recorder):
        with unittest.TestCase().assertRaises(Stop):
            mod.fetch(base, "/api/v1/meta", "t")
    return seen[0]


class DefaultPort(unittest.TestCase):
    def test_http_ipv6_literal_without_a_port_connects_to_the_address_on_port_80(self):
        self.assertEqual(connected_to("http://[::1]"), ("::1", 80))

    def test_https_name_without_a_port_connects_on_port_443(self):
        self.assertEqual(connected_to("https://example.invalid"), ("example.invalid", 443))

    def test_an_explicit_port_is_kept(self):
        self.assertEqual(connected_to("http://[::1]:8080"), ("::1", 8080))


if __name__ == "__main__":
    unittest.main()
