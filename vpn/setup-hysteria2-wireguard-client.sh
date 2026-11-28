#!/usr/bin/env bash
set -euo pipefail
umask 077

# Run on the Arch client. The Debian VPS only needs a working Hysteria 2 server.
# https://v2.hysteria.network/docs/advanced/Full-Client-Config/#udp-forwarding
# https://sing-box.sagernet.org/configuration/endpoint/wireguard/

exec python3 - "$@" <<'PY'
import argparse
import base64
import ipaddress
import json
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import tempfile
import time


def port_number(value):
    if not re.fullmatch(r"[0-9]{1,5}", value) or not 1 <= int(value) <= 65535:
        raise argparse.ArgumentTypeError("expected a port from 1 to 65535")
    return int(value)


def parse_endpoint(value, label, *, allow_hostname=False):
    match = re.fullmatch(r"(?:\[([^\[\]]+)\]|([^:\[\]]+)):([0-9]{1,5})", value)
    if not match:
        expected = "host:port or [IPv6]:port" if allow_hostname else "IP:port or [IPv6]:port"
        raise ValueError(f"Invalid {label}. Use {expected}.")
    host = match[1] or match[2]
    try:
        port = port_number(match[3])
    except argparse.ArgumentTypeError:
        raise ValueError(f"Invalid port in {label}.") from None
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        if allow_hostname and match[2] and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]*", host):
            return f"{host}:{port}"
        raise ValueError(f"Invalid host in {label}.") from None
    if getattr(ip, "scope_id", None) or ip.is_unspecified:
        raise ValueError(f"Invalid host in {label}.")
    return f"[{ip}]:{port}" if ip.version == 6 else f"{ip}:{port}"


def read_wireguard(path):
    sections = {}
    section = None
    for number, line in enumerate(path.read_text(encoding="utf-8-sig").splitlines(), 1):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        if line.lower() in ("[interface]", "[peer]"):
            section = line[1:-1].lower()
            if section in sections:
                raise ValueError("Use a WireGuard config with one [Interface] and one [Peer].")
            sections[section] = {}
            continue
        key, separator, value = line.partition("=")
        if section is None or not separator or not key.strip():
            raise ValueError(f"Invalid WireGuard setting on line {number}.")
        key = key.strip().lower()
        fields = sections[section]
        if key in fields:
            if key not in ("address", "dns", "allowedips"):
                raise ValueError(f"Duplicate WireGuard setting on line {number}.")
            fields[key] += "," + value.strip()
        else:
            fields[key] = value.strip()

    interface = sections.get("interface", {})
    peer = sections.get("peer", {})
    if not all(interface.get(key) for key in ("privatekey", "address")) or not all(
        peer.get(key) for key in ("publickey", "endpoint", "allowedips")
    ):
        raise ValueError("Use a standard WireGuard client config with an address, keys, endpoint and AllowedIPs.")
    return interface, peer


def wireguard_key(value, name):
    try:
        if len(base64.b64decode(value, validate=True)) == 32:
            return value
    except ValueError:
        pass
    raise ValueError(f"Invalid WireGuard {name}. Expected a base64-encoded 32-byte key.")


def make_proxy_config(interface, peer, args):
    try:
        addresses = [ipaddress.ip_interface(value.strip()) for value in interface["address"].split(",")]
        networks = [ipaddress.ip_network(value.strip(), strict=False) for value in peer["allowedips"].split(",")]
    except ValueError:
        raise ValueError("Invalid WireGuard Address or AllowedIPs.") from None
    families = {address.version for address in addresses} & {network.version for network in networks}
    if not families:
        raise ValueError("WireGuard Address and AllowedIPs must support a common IP version.")

    dns_values = args.dns if args.dns else interface.get("dns", "")
    candidates = [value.strip() for value in dns_values.split(",")]
    if not args.dns:
        candidates.extend(("1.1.1.1", "2606:4700:4700::1111"))
    dns = None
    for value in candidates:
        try:
            ip = ipaddress.ip_address(value)
        except ValueError:
            continue  # wg-quick DNS can include search domains alongside resolver IPs.
        if (ip.version in families and not (ip.is_loopback or ip.is_unspecified or ip.is_multicast
                or ip.is_link_local or getattr(ip, "scope_id", None))
                and any(ip in network for network in networks)):
            dns = str(ip)
            break
    if dns is None:
        raise ValueError("Use --dns with a resolver IP reachable through WireGuard's AllowedIPs.")

    keepalive = peer.get("persistentkeepalive", "25")
    if keepalive.lower() == "off":
        keepalive = "0"
    if not re.fullmatch(r"[0-9]{1,5}", keepalive) or int(keepalive) > 65535:
        raise ValueError("Invalid WireGuard PersistentKeepalive.")

    # Copy WireGuard settings explicitly. wg-quick hooks and host settings are ignored.
    exit_peer = {
        "address": "127.0.0.1",
        "port": args.relay_port,
        "public_key": wireguard_key(peer["publickey"], "PublicKey"),
        "allowed_ips": [str(network) for network in networks],
        "persistent_keepalive_interval": int(keepalive),
    }
    if "presharedkey" in peer:
        exit_peer["pre_shared_key"] = wireguard_key(peer["presharedkey"], "PresharedKey")
    endpoint = {
        "type": "wireguard",
        "tag": "wg-exit",
        "system": False,
        "address": [str(address) for address in addresses if address.version in families],
        "private_key": wireguard_key(interface["privatekey"], "PrivateKey"),
        "peers": [exit_peer],
    }
    if "mtu" in interface:
        mtu = interface["mtu"]
        if not re.fullmatch(r"[0-9]{1,5}", mtu) or int(mtu) == 0:
            raise ValueError("Invalid WireGuard MTU.")
        endpoint["mtu"] = int(mtu)

    dns_config = {
        "servers": [{"type": "udp", "tag": "vpn-dns", "server": dns, "detour": "wg-exit"}],
        "final": "vpn-dns",
    }
    if families == {4}:
        dns_config["strategy"] = "ipv4_only"
    elif families == {6}:
        dns_config["strategy"] = "ipv6_only"
    return {
        "log": {"level": "warn"},
        "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": args.socks_port}],
        "endpoints": [endpoint],
        "dns": dns_config,
        "route": {"final": "wg-exit"},
    }


def run_clients(hysteria, sing_box, hysteria_config, proxy_config, socks_port):
    stop_signal = None

    def request_stop(signum, _frame):
        nonlocal stop_signal
        stop_signal = signum

    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, request_stop)

    with tempfile.TemporaryDirectory(prefix="hy2-wg-client-") as temporary:
        client_yaml = Path(temporary) / "hysteria.yaml"
        proxy_json = Path(temporary) / "sing-box.json"
        client_yaml.write_text(hysteria_config, encoding="utf-8")
        proxy_json.write_text(json.dumps(proxy_config), encoding="utf-8")
        commands = (
            ("Hysteria", [hysteria, "client", "-c", str(client_yaml)]),
            ("sing-box", [sing_box, "run", "-c", str(proxy_json)]),
        )
        children = []
        try:
            for name, command in commands:
                if stop_signal is not None:
                    break
                process = subprocess.Popen(command, stdin=subprocess.DEVNULL, start_new_session=True)
                children.append((name, process))
            print(f"SOCKS5 address is 127.0.0.1:{socks_port}. Press Ctrl-C to stop.", flush=True)
            while stop_signal is None:
                for name, child in children:
                    if (result := child.poll()) is not None:
                        raise ValueError(f"{name} stopped (exit {result}).")
                time.sleep(0.25)
        finally:
            for _, child in reversed(children):
                child.terminate()
            for _, child in reversed(children):
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
    return 128 + stop_signal


def main():
    parser = argparse.ArgumentParser(
        prog="setup-hysteria2-wireguard-client.sh",
        description="Run a local SOCKS5 proxy using WireGuard inside Hysteria 2.",
        epilog="""\
Run as your normal user on Arch with hysteria, sing-box (WireGuard support) and
python-yaml installed. Supply client-proxy.yaml or client-tun.yaml from the
Debian Hysteria setup and a single-peer client config for an independent
WireGuard exit. Keep the WireGuard config on this device. The Hysteria VPS
must be able to reach the WireGuard exit over UDP.

In your app, use SOCKS5 at 127.0.0.1:1080 and enable DNS through the proxy.
Only apps configured to use this proxy go through the tunnel. The script
operates in the foreground and uses temporary, private configuration files.
""",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--hy-config", type=Path, required=True, metavar="FILE", help="exported Hysteria client YAML")
    parser.add_argument("--wg-config", type=Path, required=True, metavar="FILE", help="WireGuard client configuration")
    parser.add_argument("--socks-port", type=port_number, default=1080, metavar="PORT", help="loopback SOCKS5 port (1080)")
    parser.add_argument("--relay-port", type=port_number, default=51821, metavar="PORT", help="loopback UDP relay port (51821)")
    parser.add_argument("--dns", metavar="IP", help="DNS server inside WireGuard (defaults to the profile or Cloudflare)")
    args = parser.parse_args()

    try:
        import yaml
    except ImportError:
        parser.exit(1, "ERROR: Install python-yaml on the Arch client.\n")
    hysteria = shutil.which("hysteria")
    sing_box = shutil.which("sing-box")
    if not hysteria or not sing_box:
        parser.exit(1, "ERROR: Install hysteria and sing-box on the Arch client and put both in PATH.\n")

    try:
        try:
            profile = yaml.safe_load(args.hy_config.read_text(encoding="utf-8-sig"))
        except yaml.YAMLError:
            raise ValueError("Invalid Hysteria client YAML.") from None
        if not isinstance(profile, dict) or not all(isinstance(profile.get(key), str) and profile[key]
                                                   for key in ("server", "auth")):
            raise ValueError("Supply a Hysteria client YAML with server and auth fields.")
        server = parse_endpoint(profile["server"], "Hysteria server address")
        tls = profile.get("tls", {})
        if not isinstance(tls, dict):
            raise ValueError("Invalid Hysteria TLS settings.")
        pin = tls.get("pinSHA256", "")
        if tls.get("insecure") and not re.fullmatch(r"[0-9a-fA-F]{64}", str(pin).replace(":", "")):
            raise ValueError("Hysteria profiles with insecure TLS must include a SHA-256 certificate pin.")

        interface, peer = read_wireguard(args.wg_config)
        remote = parse_endpoint(peer["endpoint"], "WireGuard endpoint", allow_hostname=True)
        # Preserve the original connection settings and replace all client listener modes.
        relay = {key: profile[key] for key in ("auth", "tls", "obfs", "transport", "quic", "bandwidth") if key in profile}
        relay["server"] = server
        relay["udpForwarding"] = [{"listen": f"127.0.0.1:{args.relay_port}", "remote": remote}]
        proxy_config = make_proxy_config(interface, peer, args)

        for kind, name, port in ((socket.SOCK_STREAM, "SOCKS5", args.socks_port),
                                 (socket.SOCK_DGRAM, "UDP relay", args.relay_port)):
            with socket.socket(socket.AF_INET, kind) as listener:
                try:
                    listener.bind(("127.0.0.1", port))
                except OSError as exc:
                    raise ValueError(f"Cannot bind the local {name} port {port}: {exc.strerror}.") from None

        return run_clients(hysteria, sing_box, yaml.safe_dump(relay), proxy_config, args.socks_port)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"ERROR: {exc}\n")


raise SystemExit(main())
PY
