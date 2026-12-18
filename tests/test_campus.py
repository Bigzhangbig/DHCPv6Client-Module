"""Run installed shell entry points against an isolated Android/network fixture.

Only this harness replaces the Android interpreter, sysfs root and /data paths.
The real lifecycle scripts, shell parsing, process identity checks, locks and
session-generation checks are exercised. No Wi-Fi, privileges or network used.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
AP = "02:00:00:00:00:10"
GW = "fe80::1"
ADDR = "2001:db8::20/128"


class CampusTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.data = self.root / "dhcpv6"
        self.scripts = self.data / "scripts"
        self.run = self.data / "run"
        self.run.mkdir(parents=True)
        self.android_ip = self.root / "android-system-ip"
        shutil.copytree(ROOT / "dhcpv6/scripts", self.scripts)
        for p in self.scripts.iterdir():
            p.write_text(p.read_text().replace("#!/system/bin/sh", "#!/bin/sh")
                         .replace("/data/adb/dhcpv6", str(self.data))
                         .replace("/system/bin/ip", str(self.android_ip))
                         .replace("/sys/class/net", str(self.root / "sys")))
        (self.root / "sys/wlan0").mkdir(parents=True)
        (self.root / "sys/wlan0/carrier").write_text("1\n")
        (self.root / "sys/wlan0/address").write_text(AP + "\n")
        self.mock = self.root / "mock"
        self.mock.mkdir()
        self.env = {**os.environ, "PATH": str(self.mock) + ":" + os.environ["PATH"],
                    "LAB": str(self.root)}
        self.executable("id", '#!/bin/sh\n[ "$1" = -u ] && echo 0\n')
        self.executable("cmd", '#!/bin/sh\ncat "$LAB/status"\n')
        self.executable("ip", """#!/usr/bin/env python3
import sys, os, json
from pathlib import Path
root=Path(os.environ["LAB"]); a=sys.argv[1:]
with (root/'journal').open('a') as f: print(' '.join(a),file=f)
def rd(n):
    p=root/n
    return p.read_text().strip() if p.exists() else ''
if 'route' in a:
    old=rd('fallback'); native=rd('native')
    if 'show' in a:
        if native: print('default via',native,'dev wlan0 proto ra metric 1024 expires 100sec')
        if old: print('default via',old,'dev wlan0 proto ra metric 4096 expires 90sec')
    else:
        g=a[a.index('via')+1]
        assert 'table' in a and a[a.index('table')+1]=='wlan0' and '4096' in a and 'ra' in a
        if 'add' in a and old: sys.exit(2)
        if 'change' in a and not old: sys.exit(2)
        (root/'fallback').write_text('' if 'del' in a else g)
elif 'neigh' in a: print('fe80::1 dev wlan0 lladdr 02:00:00:00:00:01',rd('nud') or 'REACHABLE')
elif 'addr' in a:
    if 'replace' in a: (root/'address').write_text(a[a.index('replace')+1])
    elif 'del' in a: (root/'address').write_text('')
    elif 'global' in a and rd('address'): print('3: wlan0 inet6',rd('address'),'scope global')
    elif 'link' in a: print('3: wlan0 inet6 fe80::20/64 scope link')
""")
        # An Android KernelSU shell may resolve plain ip to a BusyBox applet.
        # Only the fixture's mapped /system/bin/ip implements table/proto/lifetime.
        (self.mock / "ip").rename(self.android_ip)
        self.executable("ip", '#!/bin/sh\ntouch "$LAB/wrong-ip"\nexit 91\n')
        self.bin = self.data / "bin"
        self.bin.mkdir()
        # Real inert executable at the expected path, with the module's argv.
        subprocess.run(["cc", "-x", "c", "-", "-o", self.bin / "odhcp6c"], check=True,
                       input=b"#include <unistd.h>\nint main(){for(;;)pause();}\n")
        (self.data / "dhcp6c-duid").write_bytes(b"\x00\x04\x11\x22\x33\x44")
        (self.data / "allowed-ssids").write_text("Example Campus\n")
        self.status()
        (self.root / "native").write_text(GW)
        self.addCleanup(self.invoke, "stop.sh")

    def executable(self, name, text):
        p = self.mock / name
        p.write_text(text)
        p.chmod(0o755)

    def status(self, ssid="Example Campus", ap=AP):
        (self.root / "status").write_text(
            f'Wifi is connected to "{ssid}"\nWifiInfo: SSID: "{ssid}", BSSID: {ap}, RSSI: -40\n')

    def invoke(self, file, *args, **env):
        return subprocess.run(["sh", str(self.scripts / file), *args],
                              env={**self.env, **env}, text=True, capture_output=True,
                              timeout=12, check=True)

    def tick(self):
        self.invoke("wifi.inotify", "w", "/data/misc/net", "rt_tables")

    def start(self):
        self.invoke("start.sh")
        return (self.run / ".session-id").read_text().strip()

    def event(self, sid, state="bound", iface="wlan0", **extra):
        env={"DHCP6_OWNER_SESSION":sid,"ADDRESSES":ADDR+",1800,3600",**extra}
        self.invoke("odhcp6c.script", iface, state, **env)

    def test_path_cannot_shadow_android_ip(self):
        sid = self.start()
        self.event(sid)
        self.assertFalse((self.root / "wrong-ip").exists())
        self.assertEqual((self.root / "fallback").read_text(), GW)

    def test_lifecycle(self):
        sid=self.start()
        self.event(sid)
        self.assertEqual((self.root/"fallback").read_text(), GW)
        (self.root/"native").write_text("")
        self.tick()
        self.assertIn("route change default", (self.root/"journal").read_text())
        self.status("Other")
        self.tick()
        self.assertFalse((self.run/".session-id").exists())
        self.assertEqual((self.root/"address").read_text(),"")
        self.assertEqual((self.root/"fallback").read_text(), "")
        self.event(sid)
        self.assertFalse((self.run/".owned-gw").exists())

    def test_fail_closed_empty_allowlist_and_unknown_ssid(self):
        (self.data/"allowed-ssids").unlink()
        self.tick()
        self.assertFalse((self.run/"odhcp6c.pid").exists())
        (self.data/"allowed-ssids").write_text("Other\n")
        for value in ("Example Campus", "<unknown ssid>"):
            self.status(value); self.invoke('start.sh')
            self.assertFalse((self.run/"odhcp6c.pid").exists())

    def test_manager_action(self):
        action=self.root/"action.sh"
        action.write_text((ROOT/"action.sh").read_text().replace("/data/adb/dhcpv6",str(self.data)).replace("/system/bin/ip", str(self.android_ip)))
        env={**self.env}
        invoke=lambda: subprocess.run(["sh",str(action)],text=True,capture_output=True,
                                      env=env,check=True,timeout=12).stdout
        self.status("Other")
        self.assertIn("Idle:",invoke())
        self.assertFalse((self.run/"odhcp6c.pid").exists())
        self.status()
        self.assertIn("RUNNING",invoke())
        self.assertTrue((self.run/"odhcp6c.pid").exists())

    def test_ap_change_forgets_gateway_and_stale_callback(self):
        sid=self.start(); self.event(sid)
        (self.root/"native").write_text("")
        self.status(ap="02:00:00:00:00:11"); self.tick()
        new_id=(self.run/".session-id").read_text().strip()
        self.assertNotEqual(sid,new_id)
        self.event(sid,RA_ROUTES="::/0,fe80::9,1800,0")
        self.event(new_id)
        self.assertEqual((self.root/"fallback").read_text(),"")
        self.event(new_id, "ra-updated", RA_ROUTES="::/0,fe80::2,100,0")
        self.assertEqual((self.root/"fallback").read_text(),"fe80::2")
        self.event(new_id, "ra-updated", RA_ROUTES="::/0,fe80::2,0,0")
        self.assertEqual((self.root/"fallback").read_text(),"")

    def test_never_overwrites_an_unowned_route(self):
        (self.root/"fallback").write_text(GW)
        sid=self.start(); self.event(sid); self.invoke("stop.sh")
        self.assertEqual((self.root/"fallback").read_text(),GW)
        self.assertNotIn('route del', (self.root/"journal").read_text())

    def test_no_lease_unknown_router_or_foreign_interface(self):
        (self.root/"native").write_text("")
        sid=self.start()
        self.event(sid,"ra-updated",RA_ROUTES="2001:db8::/48,fe80::9,20,0")
        self.event(sid,iface="tun0",RA_ROUTES="::/0,fe80::9,10,0")
        self.event(sid,RA_ROUTES="::/0,2001:db8::8,10,0",SERVER="fe80::66")
        self.assertFalse((self.root/"fallback").exists())
        (self.root/"nud").write_text("FAILED")
        self.event(sid,RA_ROUTES="::/0,fe80::2,100,0")
        self.assertFalse((self.root/"fallback").exists())
        self.assertNotIn("dev tun0",(self.root/"journal").read_text())

if __name__ == "__main__":
    unittest.main()
