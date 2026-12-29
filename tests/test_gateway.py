"""Offline gateway tests. Build and read a disposable ISO, never boot or mount it."""
import argparse
import gzip
import hashlib
import io
import json
import os
import re
from pathlib import Path
import posixpath
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "gateway"))
import build


def unpack_cpio(blob):
    """Read the actual newc headers and files, including links and mode bits."""
    result = {}
    offset = 0
    while True:
        if blob[offset:offset+6] != b"070701":
            raise ValueError("Invalid newc magic")
        fields = [int(blob[i:i+8], 16) for i in range(offset + 6, offset + 110, 8)]
        offset += 110
        name = blob[offset:offset + fields[11] - 1].decode("ascii")
        offset = (offset + fields[11] + 3) & ~3
        if name == "TRAILER!!!":
            return result
        if name in result or name.startswith("/") or ".." in name.split("/"):
            raise ValueError("Unsafe or duplicate cpio path")
        result[name] = (fields[1], blob[offset:offset + fields[6]])
        offset = (offset + fields[6] + 3) & ~3


def elf_sections(binary):
    """Read sections in a 64-bit little-endian ELF without executing it."""
    if binary[:6] != b"\x7fELF\x02\x01" or struct.unpack_from("<H", binary, 18)[0] != 62:
        raise ValueError("Wrong guest binary architecture")
    start, = struct.unpack_from("<Q", binary, 40)
    size, count = struct.unpack_from("<HH", binary, 58)
    return [struct.unpack_from("<IIQQQQIIQQ", binary, start + i*size) for i in range(count)]


def needed_libraries(binary):
    sections = elf_sections(binary)
    for section in sections:
        if section[1] == 6:  # SHT_DYNAMIC
            strings = sections[section[6]][4]
            data = binary[section[4]:section[4]+section[5]]
            for tag, val in struct.iter_unpack("<QQ", data):
                if tag == 1:
                    yield binary[strings+val:binary.index(0, strings+val)].decode("ascii")


def symbols(binary, *, imports):
    sections = elf_sections(binary)
    for section in sections:
        if section[1] == 11:  # SHT_DYNSYM
            strings = sections[section[6]][4]
            data = binary[section[4]:section[4]+section[5]]
            for val, info, _, index, _, _ in struct.iter_unpack("<IBBHQQ", data):
                if val and (index == 0) == imports and info >> 4 in (1, 2):
                    yield binary[strings+val:binary.index(0, strings+val)].decode("ascii")


def run_builder(output, data=None):
    cmd = [sys.executable, "-I", "-B", str(ROOT / "gateway/build.py"),
           "--cache", str(CACHE), "--out", str(output)]
    if data is None:
        cmd.append("--demo")
    return subprocess.run(cmd, input=b"" if data is None else json.dumps(data).encode("utf-8"),
                          capture_output=True, timeout=180, check=False)


class GatewayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture = build.demo_request()
        cls.node = build.parse_uri(cls.fixture["uri"], demo=True)
        cls.params = build.parameters(cls.fixture, cls.node)
        cls.roles = build.locked_files(CACHE)
        sys.path.insert(0, str(cls.roles["iso"][0]))
        import pycdlib
        cls.image = WORK / "fixture.iso"
        cls.report = run_builder(cls.image)
        if cls.report.returncode:
            raise RuntimeError("Fixture build failed")
        cls.iso = pycdlib.PyCdlib()
        cls.iso.open(str(cls.image))
        cls.addClassCleanup(cls.iso.close)
        cls.files = unpack_cpio(gzip.decompress(cls.read_iso("INIT.GZ")))

    @classmethod
    def read_iso(cls, filename):
        buffer = io.BytesIO()
        cls.iso.get_file_from_iso_fp(buffer, iso_path="/" + filename + ";1")
        return buffer.getvalue()

    def test_digest_and_output_privacy(self):
        with self.image.open("rb") as stream:
            sha = hashlib.file_digest(stream, "sha256").hexdigest()
        self.assertEqual(json.loads(self.report.stdout), {"demo": True, "sha256": sha})
        self.assertEqual(self.report.stderr, b"")

    def test_input_and_overwrite_guards(self):
        bad = dict(self.fixture, uri=self.fixture["uri"] + "#sensitive-label")
        target = WORK / "bad.iso"
        failed = run_builder(target, bad)  # demo endpoint forbidden in normal mode
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse(target.exists())
        for value in (b"sensitive-label", self.node["server"].encode(), self.node["uuid"].encode()):
            self.assertNotIn(value, failed.stdout + failed.stderr)
        target.write_bytes(b"keep")
        self.assertNotEqual(run_builder(target).returncode, 0)
        self.assertEqual(target.read_bytes(), b"keep")
        self.assertNotEqual(run_builder(ROOT / "never-create.iso", bad).returncode, 0)

    def test_bad_cache_is_rejected(self):
        broken = WORK / "broken"
        broken.mkdir()
        entry = json.loads(build.LOCK.read_text("utf-8-sig"))[0]
        with self.assertRaises(build.Invalid):
            build.locked_files(broken)
        (broken / entry["name"]).write_bytes(bytes(entry["size"]))
        with self.assertRaisesRegex(build.Invalid, "digest"):
            build.locked_files(broken)

    def test_invalid_uri_options_and_endpoints(self):
        uri = self.fixture["uri"]
        for bad in [uri + "&fp=chrome", uri + "&unknown=yes", uri + "\r", uri.replace("tcp", "ws"),
                    uri.replace("443", "65536"), uri.replace("443", "0"), uri.replace("reality", "tls"),
                    uri.replace("abcd", "abc"), uri.replace("demo.example", "a%0ab.example"),
                    uri.replace("pbk=", "pbk=x"), uri.replace("xtls-rprx-vision", "unsupported")]:
            with self.assertRaises(build.Invalid):
                build.parse_uri(bad, demo=True)
        for host in ("localhost", "192.0.2.11", "127.0.0.1", "10.1.2.3", "224.0.0.1", "169.254.1.1",
                     "100.64.0.1", "0.0.0.0", "192.168.1.2", "[::1]"):
            with self.assertRaises(build.Invalid):
                build.parse_uri(uri.replace(self.node["server"], host).replace(self.node["uuid"],
                                str(build.uuid.UUID(int=2))))

    def test_bad_private_network(self):
        for patch in ({"client": self.fixture["wan"]}, {"wan": "bad"}, {"subnet": "10.0.0.0/8"},
                      {"subnet": "192.168.0.0/24"}, {"subnet": "10.1.1.1/24"}):
            with self.assertRaises((ValueError, build.Invalid)):
                build.parameters({**self.fixture, **patch}, self.node)

    def test_bios_boot_catalog_and_linux(self):
        cat = self.read_iso("BOOT.CAT")
        self.assertEqual(sum(struct.unpack_from("<16H", cat)) % 65536, 0)
        self.assertEqual(cat[:2], b"\x01\x00")
        self.assertEqual(cat[30:34], b"\x55\xaa\x88\x00")
        lba = self.iso.get_record(iso_path="/ISOLINUX.BIN;1").extent_location()
        self.assertEqual(struct.unpack_from("<HI", cat, 38), (4, lba))
        loader = self.read_iso("ISOLINUX.BIN")
        self.assertEqual(struct.unpack_from("<III", loader, 8), (16, lba, len(loader)))
        self.assertTrue(self.read_iso("LDLINUX.C32").startswith(b"\x7fELF"))
        self.assertEqual(self.read_iso("KERNEL")[514:518], b"HdrS")
        cfg = self.read_iso("ISOLINUX.CFG")
        for arg in (b"KERNEL kernel", b"initrd=init.gz", b"rdinit=/init", b"ipv6.disable=1", b"console=tty0"):
            self.assertIn(arg, cfg)

    def test_helpers_and_linked_libraries(self):
        files = self.files
        for name, (mode, data) in files.items():
            if stat.S_ISLNK(mode):
                target = posixpath.join(posixpath.dirname(name), data.decode())
                self.assertIn(posixpath.normpath(target).lstrip("/"), files.keys())
            elif data.startswith(b"\x7fELF"):
                start, = struct.unpack_from("<Q", data, 32)
                size, count = struct.unpack_from("<HH", data, 54)
                for i in range(count):
                    kind, _, off, _, _, length, _, _ = struct.unpack_from("<IIQQQQQQ", data, start+i*size)
                    if kind == 3:  # PT_INTERP
                        interp = data[off:off+length-1].decode().lstrip("/")
                        self.assertIn(interp, files.keys())
                for lib in needed_libraries(data):
                    self.assertTrue(any(f"{prefix}/{lib}" in files for prefix in ("lib", "usr/lib")), lib)
        for name in ("bin/sh", "sbin/init", "sbin/modprobe", "sbin/udhcpc", "sbin/ip", "bin/ipcalc",
                     "bin/kmod", "bin/busybox", "bin/mount", "bin/grep", "bin/stty", "bin/sleep", "bin/touch",
                     "bin/rm", "bin/cat", "usr/bin/cut", "usr/bin/basename",
                     "usr/sbin/dnsmasq", "usr/sbin/nft", "usr/bin/sing-box"):
            self.assertTrue(files[name][0] & stat.S_IXUSR, name)
        self.assertIn(b"BEGIN CERTIFICATE", files["etc/ssl/certs/ca-certificates.crt"][1])
        for tag in (b"with_gvisor", b"with_utls"):
            self.assertTrue(tag in files["usr/bin/sing-box"][1])

    def test_engine_imports_have_musl_exports(self):
        engine = self.files["usr/bin/sing-box"][1]
        loader = self.files["lib/ld-musl-x86_64.so.1"][1]
        required = set(symbols(engine, imports=True))
        self.assertIn("pthread_create", required)
        self.assertEqual(required.difference(symbols(loader, imports=False)), set())

    def test_kernel_and_modules(self):
        kernel = next(p for p in self.roles["alpine"] if p.name.startswith("linux-virt-"))
        with tarfile.open(kernel, "r:gz") as archive:
            config = archive.extractfile(next(e for e in archive if e.name.startswith("boot/config-"))).read()
        for symbol in ("HYPERV", "HYPERV_VMBUS", "HYPERV_NET", "DEVTMPFS", "RD_GZIP", "VGA_CONSOLE",
                       "IP_MULTIPLE_TABLES", "NF_TABLES_INET", "SERIAL_8250", "SERIAL_8250_PNP",
                       "SERIAL_8250_CONSOLE", "PROC_FS"):
            self.assertTrue(("CONFIG_" + symbol + "=y\n").encode() in config, symbol)
        base = next(name[:-len("modules.dep")] for name in self.files if name.endswith("/modules.dep"))
        self.assertTrue(self.files[base + "modules.dep.bin"][1])
        deps = self.files[base + "modules.dep"][1].decode().splitlines()
        for mod in ("tun", "nf_tables", "nf_conntrack", "nft_ct", "hv_utils"):
            line = next(s for s in deps if s.split(":")[0].endswith("/" + mod + ".ko.gz"))
            for name in line.replace(":", "").split():
                self.assertTrue(self.files[base + name][1].startswith(b"\x1f\x8b"), name)

    def test_boot_order_and_drop_route(self):
        self.assertIn("etc/offline-demo", self.files.keys())
        for script in ("init", "boot-gateway", "lease"):
            mode, data = self.files[script]
            self.assertEqual(mode & 0o777, 0o700)
            self.assertTrue(data.startswith(b"#!/bin/sh\n"))
            self.assertNotRegex(data, br"@[A-Z_]+@|\r")
        boot = self.files["boot-gateway"][1].decode()
        marks = ("echo 0 >/proc/sys/net/ipv4/ip_forward", "/etc/offline-demo", "nft -f /etc/guard.nft",
                 "ip link set wan0 up", "ip -4 route add unreachable default metric 900 table 172",
                 "ip -4 rule add pref 110 iif lan0 lookup 172", "ip -4 rule add pref 120 iif lan0 unreachable",
                 "sing-box check", "/sbin/udhcpc", "sing-box run",
                 "ip route replace default dev tunnel0 metric 10 table 172", "echo 1 >/proc/sys/net/ipv4/ip_forward")
        positions = [boot.index(mark) for mark in marks]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("echo 0 >/proc/sys/net/ipv4/ip_forward", boot[positions[-1]:])
        self.assertIn("--dhcp-host=" + self.params["CLIENT_MAC"] + "," + self.params["CLIENT"], boot)
        self.assertIn("/run/subnet-conflict", self.files["lease"][1].decode())


    def test_com1_and_lease_guards(self):
        boot = self.files["boot-gateway"][1].decode()
        lease = self.files["lease"][1].decode()
        cfg = self.read_iso("ISOLINUX.CFG")
        self.assertEqual(cfg.count(b"console="), 1)
        self.assertNotIn(b"ttyS", cfg)
        self.assertNotIn(b"ttyS", self.files["etc/inittab"][1])
        self.assertNotIn(b"ttyS", self.files["init"][1])
        self.assertIn("stty -F /dev/ttyS0 115200 raw -echo clocal", boot)
        self.assertEqual(boot.count(">/dev/ttyS0"), 1)
        self.assertIn("printf 'HVI1 %s\\n' \"$1\" >/dev/ttyS0", boot)
        self.assertRegex(boot, r"status \"BLOCKED \$1\"\s+sleep 4")
        self.assertRegex(boot, r"status 'WAIT DHCP'\s+sleep 4")
        self.assertIn("while heartbeat; do sleep 4; done", boot)
        self.assertIn("trap 'shutdown_path INTERNAL' EXIT HUP INT TERM", boot)
        self.assertLess(boot.index("shutdown_path OFFLINE_DEMO"), boot.index("ip link set lo up"))
        self.assertLess(boot.index("echo 0 >/proc/sys/net/ipv4/ip_forward"), boot.index('status "BLOCKED $1"'))
        self.assertLess(boot.rindex("echo 0 >/proc/sys/net/ipv4/ip_forward"), boot.rindex("status DOWN"))
        self.assertEqual(set(re.findall(r'shutdown_path ([A-Z_]+)', boot)), {
            "OFFLINE_DEMO", "MODULES", "FIREWALL", "WAN", "LAN", "POLICY", "CONFIG",
            "DHCP_SERVER", "DHCP_CLIENT", "SUBNET_CONFLICT", "TUNNEL_ROUTE", "INTERNAL"})
        self.assertIn("trap withdraw EXIT", lease)
        self.assertIn("deconfig|nak) withdraw", lease)
        self.assertIn("rm -f /run/wan-ready", lease)
        self.assertIn("echo 0 >/proc/sys/net/ipv4/ip_forward", lease)
        self.assertIn(build.TUN_ADDRESS, lease)
        self.assertLess(lease.index("ip route replace default via"), lease.index("touch /run/wan-ready"))
        self.assertIn('[ -f /run/wan-ready ]', boot)
        self.assertIn("guard_ready || shutdown_path FIREWALL", boot)

    def shell(self, code, *, parse_only=False):
        if sys.platform == "win32":
            # Never use Windows bash.exe (WSL launcher). Git for Windows is optional.
            exe = Path(os.environ.get("ProgramFiles", "")) / "Git/bin/bash.exe"
            if not exe.is_absolute() or not exe.is_file():
                self.skipTest("Optional syntax and fixture runner requires Git for Windows.")
            cmd = [str(exe), "--noprofile", "--norc", "--posix"]
        else:
            cmd = ["/bin/sh"]
        if parse_only:
            cmd.append("-n")
        env = {k: os.environ[k] for k in ("SystemRoot", "WINDIR") if k in os.environ}
        env.update(TEMP=str(WORK), TMP=str(WORK), TMPDIR=str(WORK), LC_ALL="C")
        result = subprocess.run(cmd, cwd=WORK, env=env, input=code.encode("ascii"),
                                capture_output=True, timeout=30, check=False)
        self.assertEqual(result.returncode, 0, result.stderr.decode("ascii", errors="replace"))
        self.assertEqual(result.stderr, b"")
        return result.stdout.decode("ascii").splitlines()

    def test_shell_parse_only(self):
        for name in ("init", "boot-gateway", "lease"):
            with self.subTest(script=name):
                self.assertEqual(self.shell(self.files[name][1].decode(), parse_only=True), [])

    def test_serial_heartbeat_simulation(self):
        # Extract only the status tests. No boot code, real system path, kill,
        # daemon or network command is permitted in the simulated functions.
        boot = self.files["boot-gateway"][1].decode()
        names = ("status", "check_dhcp", "lan_ready", "guard_ready", "wan_ready",
                 "tun_ready", "paths_ready", "heartbeat")
        code = "\n".join(re.search(r"^" + name + r"\(\) \{\n.*?^}", boot, re.M | re.S)[0] for name in names)
        for old, new in [
                ("[ -c /dev/ttyS0 ] && ", ""), (" >/dev/ttyS0", ""),
                (" 2>/dev/null", ""), ("kill -0 ", "alive "),
                ("[ ! -f /run/subnet-conflict ]", '[ "$fault" != conflict ]'),
                ("[ -f /run/wan-ready ]", '[ "$fault" != lease ]'),
                ('"$(cat /sys/class/net/wan0/carrier)"', '"$carrier"'),
                ('"$(cat /proc/sys/net/ipv4/ip_forward)"', '"$forward"'),
                ("/proc/net/udp", "fixture.udp"), ("nft -nn ", "fixture_nft -nn "),
                ("ip -4 ", "fixture_ip -4 "), ("ip -o -4 ", "fixture_ip -o -4 ")]:
            self.assertIn(old, code)
            code = code.replace(old, new)
        code = re.sub(r"(?m)^ +#.*$", "", code)
        self.assertNotRegex(code, r"[<>]|/(?!24 )|\b(?:ip|nft|kill|cat|exec|eval|source)\b")
        (WORK / "fixture.udp").write_text("  123: 00000000:0043 00000000:0000 07\n", "ascii")
        # Use only a text filter and shell builtins in a private temporary folder.
        program = r"""
set -u
PATH=./no-commands
grep() { /usr/bin/grep "$@"; }
dhcpd=server
dhcpc=client
engine=engine
alive() { [ "$fault" != "$1" ]; }
fixture_nft() {
    [ "$fault" != firewall ] || return 1
    printf 'policy drop;\npolicy drop;\npolicy drop;\n'
}
fixture_ip() {
    case "$*" in
        '-o -4 addr show dev lan0') [ "$fault" != lan ] && echo '2: lan0 inet @GATEWAY@/24 brd' ;;
        '-4 addr show dev wan0') [ "$fault" != wan ] && echo 'inet 192.0.2.10/24' ;;
        '-4 route show default dev wan0') [ "$fault" != default ] && echo 'default via 192.0.2.1 dev wan0' ;;
        '-4 addr show dev tunnel0 up') [ "$fault" != tun ] && echo 'inet 198.18.0.1/30' ;;
        '-4 route show table 172')
            [ "$fault" != route ] && echo 'default dev tunnel0 scope link metric 10'
            [ "$fault" != fallback ] && echo 'unreachable default metric 900'
            ;;
        '-4 rule show')
            [ "$fault" != lookup ] && echo '110: from all iif lan0 lookup 172'
            [ "$fault" != reject ] && echo '120: from all iif lan0 unreachable'
            ;;
        *) exit 33 ;;
    esac
}
shutdown_path() { status "BLOCKED $1"; exit 0; }
""".replace("@GATEWAY@", self.params["GATEWAY"]) + code + r"""
status 'BLOCKED secret-value' && exit 35
status 'WAIT DHCP'
for fault in healthy healthy lease carrier wan default engine tun forward server client conflict lan firewall route fallback lookup reject; do
    carrier=1
    forward=1
    if [ "$fault" = carrier ]; then carrier=0; fi
    if [ "$fault" = forward ]; then forward=0; fi
    (heartbeat || status DOWN)
done
"""
        expected = ["WAIT DHCP", "READY", "READY"] + ["DOWN"] * 7 + [
            "BLOCKED DHCP_SERVER", "BLOCKED DHCP_CLIENT", "BLOCKED SUBNET_CONFLICT",
            "BLOCKED DHCP_SERVER", "BLOCKED FIREWALL", "BLOCKED TUNNEL_ROUTE",
            "BLOCKED POLICY", "BLOCKED POLICY", "BLOCKED POLICY"]
        self.assertEqual(self.shell(program), ["HVI1 " + item for item in expected])

    def test_firewall_allowlist(self):
        guard = self.files["etc/guard.nft"][1].decode()
        self.assertNotRegex(guard, r"@[A-Z_]+@|\r")
        self.assertEqual(guard.count("policy drop;"), 3)
        output = guard.split("chain local_out {")[1].split("chain transit {")[0]
        allowed = [s.strip() for s in output.splitlines() if "accept" in s]
        self.assertEqual(allowed, ['oifname "lo" accept', 'oifname "wan0" udp sport 68 udp dport 67 accept',
                                   'oifname "lan0" udp sport 67 udp dport 68 accept',
                                   'oifname "wan0" ip daddr ' + self.node["server"] + ' tcp dport 443 accept'])
        transit = guard.split("chain transit {")[1]
        self.assertNotIn("wan0", transit)
        self.assertIn("10.0.0.0/8", transit)
        self.assertIn("169.254.0.0/16", transit)
        grants = [s.strip() for s in transit.splitlines() if "accept" in s]
        self.assertEqual(len(grants), 2)
        self.assertIn('iifname "lan0" oifname "tunnel0"', grants[0])
        self.assertIn('ether saddr ' + self.params["CLIENT_MAC"] + ' ip saddr ' + self.params["CLIENT"], grants[0])
        self.assertIn('iifname "tunnel0" oifname "lan0" ip daddr ' + self.params["CLIENT"], grants[1])
        self.assertIn("ct state established,related", grants[1])

    def test_only_tunnel_outbound_and_dns(self):
        mode, raw = self.files["etc/node.json"]
        self.assertEqual(mode & 0o777, 0o600)
        cfg = json.loads(raw)
        self.assertEqual(cfg["log"], {"disabled": True})
        self.assertEqual(cfg["outbounds"], [self.node])
        self.assertEqual(cfg["outbounds"][0]["bind_interface"], "wan0")
        self.assertEqual(cfg["route"], {"rules": [{"port": 53, "action": "hijack-dns"}], "final": "node"})
        self.assertEqual([s["detour"] for s in cfg["dns"]["servers"]], ["node"])
        self.assertFalse(cfg["inbounds"][0]["auto_route"])
        self.assertEqual(cfg["inbounds"][0]["interface_name"], "tunnel0")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", required=True, type=Path)
    parser.add_argument("--work", required=True, type=Path)
    args = parser.parse_args()
    CACHE = args.cache.resolve()
    if args.work.resolve().is_relative_to(ROOT):
        parser.error("Choose a work directory outside the source tree.")
    args.work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="gateway-", dir=args.work) as workspace:
        WORK = Path(workspace)
        result = unittest.main(argv=[sys.argv[0]], verbosity=2, exit=False)
        sys.exit(0 if result.result.wasSuccessful() else 1)
