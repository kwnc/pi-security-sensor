#!/usr/bin/env python3
"""Harmless test attacks against your own Pi, one per detection rule.

Usage: python3 test-attacks.py scan|ssh|dns [pi-address]
Only run this against devices you own.
"""
import os, selectors, socket, struct, subprocess, sys, time

what = sys.argv[1] if len(sys.argv) > 1 else ""
pi = sys.argv[2] if len(sys.argv) > 2 else "192.168.1.50"


def scan():
    """Open 200 TCP ports at once, like a fast nmap scan."""
    sel, found = selectors.DefaultSelector(), []
    for port in range(1, 201):
        s = socket.socket()
        s.setblocking(False)
        s.connect_ex((pi, port))
        sel.register(s, selectors.EVENT_WRITE, port)
    end = time.time() + 5
    while sel.get_map() and time.time() < end:
        for key, _ in sel.select(0.5):
            if key.fileobj.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0:
                found.append(key.data)
            sel.unregister(key.fileobj)
            key.fileobj.close()
    print(f"Scanned 200 ports. Open: {sorted(found)}")


def ssh():
    """Try 12 logins with made-up user names and no key or password."""
    results = {}
    for i in range(12):
        r = subprocess.run(
            ["ssh", "-4", "-o", "BatchMode=yes", "-o", "PubkeyAuthentication=no",
             "-o", "ConnectTimeout=5", f"test{i}@{pi}", "true"],
            capture_output=True, text=True)
        last = (r.stderr.strip().splitlines() or ["no message"])[-1]
        key = "rejected" if "Permission denied" in last else "dropped before login"
        results[key] = results.get(key, 0) + 1
        time.sleep(1)
    print(f"Tried 12 logins: {results}")


def dns():
    """Look up 80 long, random names, the way DNS tunnels carry data.

    The names end in .invalid, which is reserved and never exists, so Pi-hole
    answers them itself and nothing leaves the house.
    """
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2)
    answered = 0
    for i in range(80):
        labels = [os.urandom(28).hex(), "tunnel-test", "invalid"]
        name = b"".join(bytes([len(x)]) + x.encode() for x in labels) + b"\0"
        s.sendto(struct.pack(">HHHHHH", i, 256, 1, 0, 0, 0) + name + struct.pack(">HH", 16, 1), (pi, 53))
        try:
            s.recv(2048)
            answered += 1
        except socket.timeout:
            pass
        time.sleep(0.05)
    print(f"Sent 80 lookups, {answered} answered")


tests = {"scan": scan, "ssh": ssh, "dns": dns}
if what not in tests:
    sys.exit(__doc__)
tests[what]()
