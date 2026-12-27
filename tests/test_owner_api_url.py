"""Tests for the owner API url: the host and port libexec/ck/owner-api.py's fetch hands to the connection
class, and which hosts it and libexec/crewkit-status read at all.

A url with no port must connect to the scheme's default port, and an IPv6 literal must reach the
connection class as the bare address: http.client otherwise reads the last ":1" of "::1" as a port.
No network is touched: the connection class is a recorder that raises.
"""
import importlib.util
import pathlib
import subprocess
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


# A host is a name of letters, digits, ".", "_" and "-", or in brackets a real IPv6 address. The url carries a
# bearer token, so nothing else is read as a host.
ODD_HOSTS = (
    "good.example\\evil.example", "h;x", "h,evil.example", "a$(id)b", "a*b", "a!b", "a|b",
    "[:]", "[a:b]", "[evil.example:80]", "[v1.a:b]", "[:::]", "[1:2:3]", "[1::2::3]", "[::g]", "[::1.2.3]",
)
PLAIN_HOSTS = ("a_b-c.example", "example.invalid.", "[::1]", "[2001:db8::1]:8443", "[::ffff:192.0.2.1]", "[FE80::1]")


def status_tool_reads(authority):
    """Whether libexec/crewkit-status's two host checks take AUTHORITY, run by bash as it runs them."""
    lines = (ROOT / "libexec" / "crewkit-status").read_text().splitlines()
    pattern = next(line.strip() for line in lines if line.strip().startswith("re_owner_auth="))
    colons = next(line.strip() for line in lines if line.strip().startswith("[[ $owner_host != '['*"))
    script = (pattern + '\n[[ $1 =~ $re_owner_auth ]] || exit 1\nowner_host=$1\n'
              + 'if [[ $1 == "["* ]]; then owner_host=${1%%]*}]; fi\n' + colons.split(" || ck_die")[0])
    return subprocess.run(["bash", "-c", script, "bash", authority], env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"}).returncode == 0


class Hosts(unittest.TestCase):
    def test_the_brief_refuses_a_host_that_is_no_name_and_no_address(self):
        mod = load()
        for host in ODD_HOSTS:
            with self.subTest(host=host), self.assertRaises(BaseException):
                mod.read_base("https://" + host)

    def test_the_brief_refuses_a_zone_in_brackets(self):
        mod = load()
        for host in ("[::1%lo]", "[::1%25lo]"):
            with self.subTest(host=host), self.assertRaises(BaseException):
                mod.read_base("https://" + host)

    def test_the_brief_reads_names_and_addresses(self):
        mod = load()
        for host in PLAIN_HOSTS:
            with self.subTest(host=host):
                mod.read_base("https://" + host)

    def test_status_refuses_a_host_that_is_no_name_and_no_address(self):
        for host in ODD_HOSTS:
            with self.subTest(host=host):
                self.assertFalse(status_tool_reads(host))

    def test_status_reads_names_and_addresses(self):
        for host in PLAIN_HOSTS:
            with self.subTest(host=host):
                self.assertTrue(status_tool_reads(host))


if __name__ == "__main__":
    unittest.main()
