"""Create a local, read-only RAM gateway. No network, shell calls or host mounts."""
import argparse
import base64
import gzip
import hashlib
import io
import ipaddress
import json
from pathlib import Path, PurePosixPath
import re
import stat
import sys
import tarfile
import urllib.parse
import uuid

HERE = Path(__file__).resolve().parent
LOCK = HERE.parent / "dependencies.lock.json"
TUN_ADDRESS = "198.18.0.1"  # Reserved benchmark range, outside typical Hyper-V private subnets.


class Invalid(Exception):
    """All messages are fixed strings. Never include the input URI in diagnostics."""


def check(predicate, reason):
    if not predicate:
        raise Invalid(reason)


def locked_files(cache):
    roles = {}
    for entry in json.loads(LOCK.read_text("utf-8-sig")):
        name = entry["name"]
        check(re.fullmatch(r"[A-Za-z0-9_.+-]+", name) and name not in (".", ".."), "Invalid lock entry")
        path = cache / name
        check(path.is_file() and not path.is_symlink() and path.stat().st_size == entry["size"], "Missing or incomplete dependency")
        with path.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        check(digest == entry["sha256"], "Dependency digest mismatch")
        roles.setdefault(entry["role"], []).append(path)
    check(len(roles["engine"]) == 1 and len(roles["iso"]) == 1 and len(roles["python"]) == 1, "Incomplete manifest")
    return roles


def parse_uri(text, demo=False):
    check(isinstance(text, str) and len(text) < 4096 and not any(ord(c) < 32 for c in text),
          "Invalid link length or control characters")
    try:
        uri = urllib.parse.urlsplit(text)
        check(uri.scheme == "vless" and uri.password is None and uri.path in ("", "/"), "Expected VLESS URI")
        endpoint = ipaddress.IPv4Address(uri.hostname)
        ident = uuid.UUID(uri.username)
        port = uri.port
        params = urllib.parse.parse_qs(uri.query, strict_parsing=True, keep_blank_values=True, max_num_fields=20)
    except (TypeError, ValueError, AttributeError):
        raise Invalid("Expected a UUID, numeric IPv4 address, explicit port and valid query") from None
    public = endpoint.is_global and not endpoint.is_multicast and not endpoint.is_reserved
    if demo:
        check(str(endpoint) == "192.0.2.11" and ident.int == 1, "Unexpected demo input")
    else:
        check(public and ident.int > 1, "Node must use a public unicast IPv4 address and a real UUID")
    check(port and 0 < port < 65536, "Missing port")
    allowed = {"type", "security", "encryption", "pbk", "sid", "fp", "sni", "flow", "spx", "headerType"}
    check(set(params) <= allowed and all(len(v) == 1 for v in params.values()), "Unknown or duplicated URI option")
    p = {k: v[0] for k, v in params.items()}
    check(p.get("type", "tcp") == "tcp" and p.get("headerType", "none") == "none", "Only TCP is supported")
    check(p.get("encryption", "none") == "none" and p.get("security") == "reality", "Only REALITY nodes are supported")
    check(p.get("flow") == "xtls-rprx-vision", "Expected Vision flow")
    check(p.get("spx", "/") in ("/", ""), "Custom spider paths are not supported")
    key = p.get("pbk", "")
    sid = p.get("sid", "")
    server_name = p.get("sni", "")
    fingerprint = p.get("fp", "chrome")
    check(re.fullmatch(r"[A-Za-z0-9_-]{43}", key) and len(base64.urlsafe_b64decode(key + "=")) == 32, "Invalid REALITY public key")
    check(re.fullmatch(r"(?:[0-9a-fA-F]{2}){0,8}", sid), "Invalid short ID")
    labels = server_name.split(".")
    check(2 <= len(labels) and len(server_name) <= 253 and all(
        re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", label)
        for label in labels), "Invalid SNI")
    check(fingerprint in {"chrome", "firefox", "edge", "safari"}, "Unsupported client fingerprint")
    return {
        "type": "vless", "tag": "node", "server": str(endpoint), "server_port": port,
        "uuid": str(ident), "flow": "xtls-rprx-vision", "packet_encoding": "xudp", "bind_interface": "wan0",
        "tls": {"enabled": True, "server_name": server_name,
                "utls": {"enabled": True, "fingerprint": fingerprint},
                "reality": {"enabled": True, "public_key": key, "short_id": sid}},
    }


def engine_config(node):
    return {
        "log": {"disabled": True},
        "inbounds": [{"type": "tun", "tag": "clients", "interface_name": "tunnel0",
                      "address": [TUN_ADDRESS + "/30"], "mtu": 1500, "auto_route": False, "stack": "gvisor"}],
        "outbounds": [node],
        "dns": {"servers": [{"type": "https", "tag": "upstream", "server": "1.1.1.1",
                              "server_port": 443, "path": "/dns-query", "detour": "node",
                              "tls": {"enabled": True, "server_name": "cloudflare-dns.com"}}],
                "final": "upstream", "strategy": "ipv4_only", "disable_cache": True},
        "route": {"rules": [{"port": 53, "action": "hijack-dns"}], "final": "node"},
    }


def parameters(data, node):
    subnet = ipaddress.IPv4Network(data["subnet"], strict=True)
    check(subnet.prefixlen == 24 and subnet.subnet_of(ipaddress.IPv4Network("10.0.0.0/8")), "Choose a 10.x.y.0/24 LAN")
    macs = [str(data[k]).lower() for k in ("wan", "lan", "client")]
    check(all(re.fullmatch(r"02[0-9a-f]{10}", m) for m in macs) and len(set(macs)) == 3, "Invalid or duplicated local MAC")
    fmt = lambda x: ":".join(x[i:i+2] for i in range(0, 12, 2))
    return dict(WAN_MAC=fmt(macs[0]), LAN_MAC=fmt(macs[1]), CLIENT_MAC=fmt(macs[2]),
                ENDPOINT=node["server"], PORT=str(node["server_port"]),
                NETWORK=str(subnet[0]), GATEWAY=str(subnet[1]), CLIENT=str(subnet[10]), TUN=TUN_ADDRESS)


def render(filename, params):
    src = (HERE / filename).read_text("utf-8-sig")
    return re.sub(r"@([A-Z_]+)@", lambda m: params[m[1]], src).encode("ascii")


class Tree:
    def __init__(self):
        self.entries = {}

    def add(self, name, content=b"", mode=stat.S_IFREG | 0o644, dev=(0, 0)):
        path = PurePosixPath(name)
        check(not path.is_absolute() and ".." not in path.parts and name not in ("", "."), "Invalid archive path")
        for parent in reversed(path.parents):
            if str(parent) != ".":
                self.entries.setdefault(str(parent), (stat.S_IFDIR | 0o755, b"", (0, 0)))
        self.entries[str(path)] = mode, content, dev

    def link(self, name, target):
        self.add(name, target.encode(), stat.S_IFLNK | 0o777)

    def archive(self):
        buf = io.BytesIO()
        def align():
            buf.write(bytes((-buf.tell()) % 4))
        for ino, (path, (mode, content, device)) in enumerate(
                list(sorted(self.entries.items())) + [("TRAILER!!!", (0, b"", (0, 0)))], 1):
            name = path.encode() + b"\0"
            fields = [ino, mode, 0, 0, 2 if stat.S_ISDIR(mode) else 1, 0, len(content),
                      0, 0, *device, len(name), 0]
            buf.write(b"070701" + b"".join(("%08x" % n).encode() for n in fields))
            buf.write(name)
            align()
            buf.write(content)
            align()
        return buf.getvalue()


def read_packages(roles):
    tree, boot, links = Tree(), {}, []
    wanted = {"boot/vmlinuz-virt": "KERNEL", "usr/share/syslinux/isolinux.bin": "ISOLINUX.BIN",
              "usr/share/syslinux/ldlinux.c32": "LDLINUX.C32"}
    for pkg in roles["alpine"]:
        with tarfile.open(pkg, "r:gz") as archive:
            for ent in archive:
                name = ent.name
                if name in wanted:
                    boot[wanted[name]] = archive.extractfile(ent).read()
                    continue
                if name == "etc/busybox-paths.d/busybox":
                    links = archive.extractfile(ent).read().decode().splitlines()
                    continue
                if not name.startswith(("lib/", "usr/lib/", "bin/", "sbin/", "usr/sbin/", "usr/bin/", "etc/ssl/")):
                    continue
                if pkg.name.startswith("syslinux-") or name.endswith("/vmlinuz"):
                    continue
                if ent.issym():
                    tree.link(name, ent.linkname)
                elif ent.isfile() or ent.islnk():
                    tree.add(name, archive.extractfile(ent).read(), stat.S_IFREG | (ent.mode & 0o755))
    for path in links:
        path = path.lstrip("/")
        if path and path not in tree.entries:
            tree.link(path, "/bin/busybox")
    with tarfile.open(roles["engine"][0], "r:gz") as archive:
        binaries = [e for e in archive if e.isfile() and e.name.endswith("/sing-box")]
        check(len(binaries) == 1, "Unexpected proxy archive")
        tree.add("usr/bin/sing-box", archive.extractfile(binaries[0]).read(), stat.S_IFREG | 0o755)
    # The pinned Go executable requests the Linux x86-64 interpreter and
    # separate libc, pthread and dl names. Alpine's musl provides all three in
    # one file. Keep the aliases local to this RAM disk. Tests verify symbols,
    # while a live boot is still required to confirm ABI compatibility.
    loader = "lib/ld-musl-x86_64.so.1"
    check(loader in tree.entries, "Missing musl loader")
    for alias in ("lib64/ld-linux-x86-64.so.2", "lib/libc.so.6", "lib/libpthread.so.0", "lib/libdl.so.2"):
        check(alias not in tree.entries, "Unexpected loader alias")
        tree.link(alias, "/" + loader)
    for key in ("sbin/ip", "sbin/modprobe", "bin/busybox", "sbin/udhcpc", "usr/sbin/nft",
                "usr/sbin/dnsmasq", "bin/sh", "sbin/init", "bin/stty", "bin/ipcalc", "bin/grep",
                "bin/cat", "bin/touch", "bin/rm", "bin/sleep", "usr/bin/cut", "usr/bin/basename",
                "etc/ssl/certs/ca-certificates.crt"):
        check(key in tree.entries, "A gateway command is missing")
    check(len(boot) == 3, "Incomplete boot media")
    return tree, boot


def appliance(roles, node, params, *, demo=False):
    tree, boot = read_packages(roles)
    for d in ("sys", "proc", "dev", "root", "tmp", "run", "mnt", "var/lib/misc", "var/log", "var/run", "etc"):
        tree.add(d, mode=stat.S_IFDIR | 0o755)
    tree.add("dev/console", mode=stat.S_IFCHR | 0o600, dev=(5, 1))
    tree.add("dev/null", mode=stat.S_IFCHR | 0o666, dev=(1, 3))
    tree.add("etc/passwd", b"root:x:0:0:root:/root:/bin/false\nnobody:x:65534:65534:nobody:/:/bin/false\n")
    tree.add("etc/group", b"root:x:0:\nnobody:x:65534:\n")
    tree.add("etc/hosts", b"127.0.0.1 localhost\n")
    tree.add("etc/resolv.conf")
    if demo:
        # Accidentally booting a fixture must never start WAN DHCP or a tunnel.
        tree.add("etc/offline-demo")
    tree.add("etc/inittab", b"::sysinit:/boot-gateway\n::shutdown:/bin/sync\n")
    for source, destination in [("init.sh", "init"), ("boot.sh", "boot-gateway"), ("lease.sh", "lease")]:
        tree.add(destination, render(source, params), stat.S_IFREG | 0o700)
    tree.add("etc/guard.nft", render("firewall.nft", params), stat.S_IFREG | 0o600)
    tree.add("etc/node.json", json.dumps(engine_config(node), separators=(",", ":")).encode(), stat.S_IFREG | 0o600)
    boot["INIT.GZ"] = gzip.compress(tree.archive(), compresslevel=3, mtime=0)
    boot["ISOLINUX.CFG"] = (
        b"DEFAULT ram\nPROMPT 0\nTIMEOUT 1\nLABEL ram\n  KERNEL kernel\n"
        b"  APPEND initrd=init.gz rdinit=/init console=tty0 "
        b"loglevel=4 panic=10 ipv6.disable=1\n")
    return boot


def write_iso(roles, boot, out):
    sys.path.insert(0, str(roles["iso"][0]))
    import pycdlib
    iso = pycdlib.PyCdlib()
    iso.new(interchange_level=3, vol_ident="HV_GATEWAY")
    for name, content in boot.items():
        iso.add_fp(io.BytesIO(content), len(content), iso_path="/" + name + ";1")
    iso.add_eltorito("/ISOLINUX.BIN;1", bootcatfile="/BOOT.CAT;1", boot_load_size=4, boot_info_table=True)
    try:
        with out.open("xb") as dest:
            iso.write_fp(dest)
    finally:
        iso.close()


def demo_request():
    key = base64.urlsafe_b64encode(bytes(range(32))).decode().rstrip("=")
    return {"uri": "vless://" + str(uuid.UUID(int=1)) + "@192.0.2.11:443?security=reality&type=tcp&flow=xtls-rprx-vision&fp=chrome&sni=demo.example.org&pbk=" + key + "&sid=abcd",
            **{name: f"02{i:010x}" for i, name in enumerate(("wan", "lan", "client"), 1)},
            "subnet": "10.231.77.0/24"}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--demo", action="store_true")
    args = parser.parse_args()
    check(not args.out.exists(), "Output exists")
    check(not args.out.resolve().is_relative_to(HERE.parent), "Private image must be outside the source tree")
    data = demo_request() if args.demo else json.loads(sys.stdin.buffer.readline(16384).decode("utf-8-sig"))
    node = parse_uri(data["uri"], demo=args.demo)
    params = parameters(data, node)
    roles = locked_files(args.cache)
    media = appliance(roles, node, params, demo=args.demo)
    write_iso(roles, media, args.out)
    with args.out.open("rb") as file:
        digest = hashlib.file_digest(file, "sha256").hexdigest()
    print(json.dumps({"demo": args.demo, "sha256": digest}))


if __name__ == "__main__":
    try:
        main()
    except Invalid as error:
        sys.exit(str(error))
    except Exception as error:
        sys.exit("Gateway build failed (" + type(error).__name__ + "). No secret values are printed.")
