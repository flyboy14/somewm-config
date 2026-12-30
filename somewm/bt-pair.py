#!/usr/bin/env python3
"""Scan for and pair Bluetooth devices (BlueZ D-Bus) for btpair.lua.

Lines are tab-separated. stdin:
  scan          start scanning (stops by itself after SCAN_SECS)
  pair PATH     pair, trust and connect
  yes | no      answer to CONFIRM
  cancel        abort the pairing in progress
stdout:
  SCANNING 0|1
  FOUND PATH ICON NAME      GONE PATH
  CONFIRM CODE              same code on both sides?
  CODE CODE                 type this on the device
  DONE CONNECTED(0|1) NAME  FAIL MESSAGE
Exits when stdin closes; BlueZ then drops the scan and the agent.
"""
import os
import secrets
import sys

import gi
gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

SCAN_SECS = 120
BLUEZ, DEV, ADAPTER = "org.bluez", "org.bluez.Device1", "org.bluez.Adapter1"
PROPS, OM = "org.freedesktop.DBus.Properties", "org.freedesktop.DBus.ObjectManager"
AGENT_PATH = "/somewm/btpair"
AGENT_XML = """<node><interface name="org.bluez.Agent1">
<method name="Release"/><method name="Cancel"/>
<method name="RequestPinCode"><arg type="o" direction="in"/><arg type="s" direction="out"/></method>
<method name="DisplayPinCode"><arg type="o" direction="in"/><arg type="s" direction="in"/></method>
<method name="RequestPasskey"><arg type="o" direction="in"/><arg type="u" direction="out"/></method>
<method name="DisplayPasskey"><arg type="o" direction="in"/><arg type="u" direction="in"/><arg type="q" direction="in"/></method>
<method name="RequestConfirmation"><arg type="o" direction="in"/><arg type="u" direction="in"/></method>
<method name="RequestAuthorization"><arg type="o" direction="in"/></method>
<method name="AuthorizeService"><arg type="o" direction="in"/><arg type="s" direction="in"/></method>
</interface></node>"""

loop = GLib.MainLoop()
bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
adapter = None
devices = {}      # path -> Device1 properties
shown = {}        # path -> (icon, name) last sent
scanning = False
scan_timer = 0
current = None    # path being paired
canceled = False
pending = None    # CONFIRM invocation waiting for yes/no


def emit(*fields):
    print("\t".join(" ".join(str(f).split()) for f in fields), flush=True)


def call(path, iface, method, args=None, done=None, timeout=20000):
    """Async call; done(error message or None)."""
    def cb(conn, res):
        err = None
        try:
            conn.call_finish(res)
        except GLib.Error as e:
            err = e
        if done:
            done(err)
    bus.call(BLUEZ, path, iface, method, args, None, Gio.DBusCallFlags.NONE, timeout, None, cb)


def error_name(err):
    return (Gio.DBusError.get_remote_error(err) or "").rsplit(".", 1)[-1]


# ------------------------------------------------------------------ devices
def update(path):
    p = devices.get(path)
    # RSSI: seen by this scan, not just remembered. No Name: anonymous beacons.
    show = p and not p.get("Paired") and p.get("Name") and ("RSSI" in p or path == current)
    if show:
        entry = (p.get("Icon", ""), p.get("Alias") or p["Name"])
        if shown.get(path) != entry:
            shown[path] = entry
            emit("FOUND", path, *entry)
    elif path in shown:
        del shown[path]
        emit("GONE", path)


def on_signal(_conn, _sender, path, _iface, signal, params):
    if signal == "PropertiesChanged":
        iface, changed, gone = params.unpack()
        if iface == DEV and path in devices:
            devices[path].update(changed)
            for k in gone:
                # RSSI vanishes when a scan stops: keep the list on screen
                if k != "RSSI" or scanning:
                    devices[path].pop(k, None)
            update(path)
    elif signal == "InterfacesAdded":
        path, ifaces = params.unpack()
        if DEV in ifaces:
            devices[path] = ifaces[DEV]
            update(path)
    elif signal == "InterfacesRemoved":
        path, ifaces = params.unpack()
        if DEV in ifaces:
            devices.pop(path, None)
            update(path)


# ----------------------------------------------------------------- scanning
def set_scanning(on):
    global scanning, scan_timer
    if scan_timer:
        GLib.source_remove(scan_timer)
        scan_timer = 0
    scanning = on
    if on:
        scan_timer = GLib.timeout_add_seconds(SCAN_SECS, scan_timeout)
    emit("SCANNING", int(on))


def scan_timeout():
    global scan_timer
    scan_timer = 0
    stop_scan()
    return False


def start_scan():
    if scanning or current:
        return

    def done(err):
        if err and error_name(err) != "InProgress":
            emit("SCANNING", 0)
            emit("FAIL", "Scan failed: " + explain(err))
        else:
            set_scanning(True)
    call(adapter, ADAPTER, "StartDiscovery", None, done)


def stop_scan(then=None):
    if not scanning:
        if then:
            then()
        return
    set_scanning(False)
    call(adapter, ADAPTER, "StopDiscovery", None, lambda _err: then and then())


# ------------------------------------------------------------------ pairing
MESSAGES = {
    "AuthenticationFailed": "The device refused the pairing (wrong code?)",
    "AuthenticationRejected": "Pairing was rejected",
    "AuthenticationCanceled": "Pairing was cancelled",
    "AuthenticationTimeout": "The device did not answer in time",
    "ConnectionAttemptFailed": "Could not reach the device. Is it still in pairing mode?",
    "UnknownObject": "The device is gone. Scan again",
    "NotReady": "Bluetooth is off",
}


def explain(err):
    msg = MESSAGES.get(error_name(err))
    if msg:
        return msg
    Gio.DBusError.strip_remote_error(err)
    return err.message


def pair(path):
    global current, canceled
    if current or path not in devices:
        if not current:
            emit("FAIL", MESSAGES["UnknownObject"])
        return
    current, canceled = path, False
    name = devices[path].get("Alias") or "device"

    def finish(*msg):
        global current, pending
        current = pending = None
        emit(*msg)

    def connected(err):
        finish("DONE", int(err is None), name)

    def trusted(_err):
        call(path, DEV, "Connect", None, connected, 30000)

    def paired(err):
        if err and error_name(err) != "AlreadyExists":
            finish("FAIL", "Pairing was cancelled" if canceled else explain(err))
            return
        call(path, PROPS, "Set", GLib.Variant("(ssv)", (DEV, "Trusted", GLib.Variant("b", True))), trusted)

    def go():
        if canceled:
            finish("FAIL", "Pairing was cancelled")
        else:
            call(path, DEV, "Pair", None, paired, 90000)
    stop_scan(go)   # pairing during discovery is slow and often fails


def answer(ok):
    global pending
    inv, pending = pending, None
    if inv and ok:
        inv.return_value(None)
    elif inv:
        inv.return_dbus_error("org.bluez.Error.Rejected", "Rejected")


def cancel():
    global canceled
    if not current:
        return
    canceled = True
    answer(False)
    call(current, DEV, "CancelPairing")


def on_agent(_conn, _sender, _path, _iface, method, params, inv):
    global pending
    args = params.unpack()
    if method in ("Release", "Cancel"):
        pending = None
        inv.return_value(None)
    elif not args or args[0] != current or canceled:
        inv.return_dbus_error("org.bluez.Error.Rejected", "Not requested here")
    elif method == "RequestConfirmation":
        pending = inv
        emit("CONFIRM", "%06d" % args[1])
    elif method == "DisplayPasskey":
        if args[2] == 0:   # called again for every key typed
            emit("CODE", "%06d" % args[1])
        inv.return_value(None)
    elif method == "DisplayPinCode":
        emit("CODE", args[1])
        inv.return_value(None)
    elif method == "RequestPinCode":
        # pre-2.1 devices: keyboards type a code we choose, the rest use 0000
        if devices.get(current, {}).get("Icon", "").startswith("input-keyboard"):
            pin = "%06d" % secrets.randbelow(10**6)
            emit("CODE", pin)
        else:
            pin = "0000"
        inv.return_value(GLib.Variant("(s)", (pin,)))
    elif method in ("RequestAuthorization", "AuthorizeService"):
        inv.return_value(None)   # the user picked this device
    else:
        inv.return_dbus_error("org.bluez.Error.Rejected", "Unsupported")


# -------------------------------------------------------------------- main
buf = b""


def on_stdin(fd, _cond):
    global buf
    data = os.read(fd, 4096)
    if not data:
        if current:   # popup closed or somewm gone: don't leave it half paired
            try:
                bus.call_sync(BLUEZ, current, DEV, "CancelPairing", None, None,
                              Gio.DBusCallFlags.NONE, 1000, None)
            except GLib.Error:
                pass
        loop.quit()
        return False
    buf += data
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        cmd, _, arg = line.decode(errors="replace").partition("\t")
        if cmd == "scan":
            start_scan()
        elif cmd == "pair":
            pair(arg)
        elif cmd in ("yes", "no"):
            answer(cmd == "yes")
        elif cmd == "cancel":
            cancel()
    return True


def main():
    global adapter
    for iface, signal in ((PROPS, "PropertiesChanged"), (OM, "InterfacesAdded"), (OM, "InterfacesRemoved")):
        bus.signal_subscribe(BLUEZ, iface, signal, None, None, Gio.DBusSignalFlags.NONE, on_signal)
    try:
        objects = bus.call_sync(BLUEZ, "/", OM, "GetManagedObjects", None, None,
                                Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]
        adapter = next((p for p, i in sorted(objects.items()) if ADAPTER in i), None)
        if not adapter:
            emit("FAIL", "No Bluetooth adapter")
            return 1
        devices.update({p: i[DEV] for p, i in objects.items() if DEV in i})
        info = Gio.DBusNodeInfo.new_for_xml(AGENT_XML).interfaces[0]
        bus.register_object(AGENT_PATH, info, on_agent, None, None)
        # Not made the default agent: it only answers for pairings started here.
        bus.call_sync(BLUEZ, "/org/bluez", "org.bluez.AgentManager1", "RegisterAgent",
                      GLib.Variant("(os)", (AGENT_PATH, "DisplayYesNo")), None,
                      Gio.DBusCallFlags.NONE, 5000, None)
    except GLib.Error as e:
        emit("FAIL", explain(e))
        return 1
    for path in list(devices):
        update(path)
    GLib.io_add_watch(sys.stdin.fileno(), GLib.PRIORITY_DEFAULT,
                      GLib.IOCondition.IN | GLib.IOCondition.HUP, on_stdin)
    loop.run()
    return 0


sys.exit(main())
