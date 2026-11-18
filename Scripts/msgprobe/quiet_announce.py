#!/usr/bin/env python
"""Does a QUIET announce (a normal signed announce sent with context PATH_RESPONSE) re-teach a
reference hub which socket a reconnecting client is on, without being flooded? Task 0 of the
announce rate limiting plan. Drives genuine RNS 1.6 (the `rns-latest` conda env) with the local,
UNMODIFIED rns-push loaded as the hub's server interface; only APNs is replaced, by a recorder.

    <rns-latest python> -u quiet_announce.py run <workdir>       the five claims, as JSON lines
    <rns-latest python> -u quiet_announce.py serve <port> <workdir>   a hub for QuietAnnounceLiveTests

rns-push is imported from RNS_PUSH_PATH (default /Users/ell/development/python/rns-push), with the
h2/hpack/hyperframe wheels from its dist/ directory on sys.path (pure-Python wheels import as zips),
so nothing is installed into the env.

Processes, each its own Reticulum instance with its own config dir under <workdir>:

  hub       this process: `enable_transport = yes` with three server interfaces on 127.0.0.1:
              Push Hub   rns-push's PushTCPServerInterface (the client under test dials it)
              Observers  a stock TCPServerInterface, where the observer O connects
              Stock Hub  a stock TCPServerInterface (the tunnel scenario's stock-hub half)
            plus two announce handlers for lxmf.delivery, one with `receive_path_responses = True`
            and one without, recording every call.
  observer  O: a client of Observers with a `receive_path_responses = True` announce handler, and a
            spy on Transport.inbound that records every announce frame O's interface delivers,
            before any filtering. It sends probe packets to C on command.
  client    C (`run` only): a client with an lxmf.delivery destination that records every packet
            it receives. It can register for push (as rns-push's tests/e2e/client.py does), announce
            fully, or announce quietly (`Destination.announce(path_response=True)`). A disconnect
            is the process exiting; a reconnect is a new process on the same config dir and
            identity, so the transport identity (and with it the tunnel id) is the same.
            Tunnel synthesis is off (Transport.synthesize_tunnel replaced by a no-op) except in
            the tunnel scenarios, so it cannot be what re-points a path.

Every interface the hub adds gets a serial number (`iface` in the output), so "the path points at
the new connection" is a comparison of serials.

`serve` mode prints `{"ready": true, ...}` once O is connected, then answers one stdin command per
line with one JSON stdout line:
  path <hex>                 the hub's path table entry for <hex>, with its interface described
  binding <hex>              the push interface rns-push has bound <hex> to, or null
  ifaces                     every client interface the Push Hub server has spawned
  handlers <hex>             the hub's two announce handlers' calls for <hex>
  observer-announces <hex>   what O heard for <hex> (raw frames and handler calls)
  observer-send <hex>        O sends one packet to <hex>; answered with its packet hash
  pushes                     every push the recording APNs was handed
End of stdin stops everything.
"""
import base64
import json
import os
import socket
import subprocess
import sys
import threading
import time

HERE = os.path.abspath(__file__)
RNS_PUSH = os.environ.get("RNS_PUSH_PATH", "/Users/ell/development/python/rns-push")
APP = ("lxmf", "delivery")
KEY_LEN = 64            # RNS.Identity.KEYSIZE // 8
NAME_HASH_LEN = 10      # RNS.Identity.NAME_HASH_LENGTH // 8


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def client_config(directory, port, static_identity=False):
    os.makedirs(directory, exist_ok=True)
    with open(os.path.join(directory, "config"), "w") as f:
        f.write("[reticulum]\n  enable_transport = no\n  share_instance = no\n%s\n"
                "[logging]\n  loglevel = 5\n\n"
                "[interfaces]\n  [[Hub]]\n    type = TCPClientInterface\n    enabled = yes\n"
                "    target_host = 127.0.0.1\n    target_port = %d\n"
                % ("  static_transport_identity = yes\n" if static_identity else "", port))


def load_identity(RNS, directory):
    path = os.path.join(directory, "identity")
    if os.path.exists(path):
        return RNS.Identity.from_file(path)
    identity = RNS.Identity()
    identity.to_file(path)
    return identity


def random_blob(data):
    return data[KEY_LEN + NAME_HASH_LEN:KEY_LEN + NAME_HASH_LEN + 10].hex()


def protocol_streams():
    """stdout carries only protocol lines; RNS logs with print(), so they go to stderr."""
    protocol = sys.stdout
    sys.stdout = sys.stderr

    def say(value):
        protocol.write(json.dumps(value) + "\n")
        protocol.flush()
    return say


# --- Children --------------------------------------------------------------------------------------

def run_observer(directory, port):
    say = protocol_streams()
    client_config(directory, port)
    import RNS
    lock = threading.Lock()
    raw_announces = []
    handler_calls = []
    stock_inbound = RNS.Transport.inbound

    def spy(raw, interface=None, tc=None, ifac_handled=False):
        try:
            packet = RNS.Packet(None, raw)
            if packet.unpack() and packet.packet_type == RNS.Packet.ANNOUNCE:
                with lock:
                    raw_announces.append({"t": time.time(), "destination": packet.destination_hash.hex(),
                                          "context": packet.context, "hops": packet.hops,
                                          "blob": random_blob(packet.data)})
        except Exception:
            pass
        return stock_inbound(raw, interface, tc, ifac_handled)

    RNS.Transport.inbound = staticmethod(spy)

    class Handler:
        aspect_filter = "lxmf.delivery"
        receive_path_responses = True

        def received_announce(self, destination_hash, announced_identity, app_data, announce_packet_hash, is_path_response):
            with lock:
                handler_calls.append({"t": time.time(), "destination": destination_hash.hex(),
                                      "is_path_response": is_path_response})

    RNS.Reticulum(directory)
    RNS.Transport.register_announce_handler(Handler())
    deadline = time.time() + 20
    while not any(getattr(i, "online", False) for i in RNS.Transport.interfaces) and time.time() < deadline:
        time.sleep(0.1)
    say({"ready": True})
    sent = 0
    for line in sys.stdin:
        try:
            command = json.loads(line)
        except ValueError:
            continue
        name = command.get("cmd")
        if name == "announces":
            wanted = command["destination"]
            with lock:
                say({"raw": [a for a in raw_announces if a["destination"] == wanted],
                     "handler": [c for c in handler_calls if c["destination"] == wanted]})
        elif name == "send":
            destination_hash = bytes.fromhex(command["destination"])
            identity = RNS.Identity.recall(destination_hash)
            if identity is None or not RNS.Transport.has_path(destination_hash):
                RNS.Transport.request_path(destination_hash)
                end = time.time() + 10
                while (identity is None or not RNS.Transport.has_path(destination_hash)) and time.time() < end:
                    time.sleep(0.1)
                    identity = RNS.Identity.recall(destination_hash)
            if identity is None:
                say({"sent": False, "reason": "no identity for the destination"})
                continue
            sent += 1
            destination = RNS.Destination(identity, RNS.Destination.OUT, RNS.Destination.SINGLE, *APP)
            packet = RNS.Packet(destination, ("probe-%d" % sent).encode())
            packet.send()
            say({"sent": True, "packet_hash": packet.packet_hash.hex(), "data": "probe-%d" % sent,
                 "observer_hops": RNS.Transport.hops_to(destination_hash)})
        else:
            say({"error": "unknown command %r" % name})
    os._exit(0)


def run_client(directory, port, tunnel, static_identity):
    say = protocol_streams()
    client_config(directory, port, static_identity)
    import RNS
    if not tunnel:
        RNS.Transport.synthesize_tunnel = staticmethod(lambda interface: None)
    RNS.Reticulum(directory)
    identity = load_identity(RNS, directory)
    delivery = RNS.Destination(identity, RNS.Destination.IN, RNS.Destination.SINGLE, *APP)
    lock = threading.Lock()
    received = []

    def on_packet(data, packet):
        with lock:
            received.append({"t": time.time(), "data": data.decode("utf-8", "replace"),
                             "packet_hash": packet.packet_hash.hex()})

    delivery.set_packet_callback(on_packet)
    deadline = time.time() + 20
    while not any(getattr(i, "online", False) for i in RNS.Transport.interfaces) and time.time() < deadline:
        time.sleep(0.1)
    say({"ready": True, "destination": delivery.hash.hex()})
    for line in sys.stdin:
        try:
            command = json.loads(line)
        except ValueError:
            continue
        name = command.get("cmd")
        if name == "announce":
            delivery.announce()
            say({"ok": "announce"})
        elif name == "announce-quiet":
            delivery.announce(path_response=True)
            say({"ok": "announce-quiet"})
        elif name == "received":
            with lock:
                say({"received": list(received)})
        elif name == "register":
            say(register(RNS, identity, bytes.fromhex(command["registration"])))
        elif name == "drop-socket":
            # The same process loses its socket: stock TCPClientInterface.read_loop reads EOF and
            # reconnects (TCPInterface.py:415-419, 271-299), synthesizing its tunnel again with the
            # same transport identity.
            for interface in list(RNS.Transport.interfaces):
                if getattr(interface, "socket", None) is not None:
                    try:
                        interface.socket.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
            say({"ok": "drop-socket", "transport_identity": RNS.Transport.identity.hash.hex()})
        elif name == "transport-identity":
            say({"transport_identity": RNS.Transport.identity.hash.hex()})
        elif name == "quit":
            say({"ok": "quit"})
            break
        else:
            say({"error": "unknown command %r" % name})
    os._exit(0)


def register(RNS, identity, registration_hash):
    """As rns-push tests/e2e/client.py: an identified link to rnspush.registration, /register."""
    RNS.Transport.request_path(registration_hash)
    end = time.time() + 15
    while not RNS.Transport.has_path(registration_hash) and time.time() < end:
        time.sleep(0.1)
    if not RNS.Transport.has_path(registration_hash):
        return {"ok": False, "error": "no path to the registration destination"}
    hub = RNS.Destination(RNS.Identity.recall(registration_hash), RNS.Destination.OUT, RNS.Destination.SINGLE,
                          "rnspush", "registration")
    link = RNS.Link(hub)
    end = time.time() + 15
    while link.status != RNS.Link.ACTIVE and time.time() < end:
        time.sleep(0.1)
    if link.status != RNS.Link.ACTIVE:
        return {"ok": False, "error": "the registration link did not come up"}
    link.identify(identity)
    result = {}
    request = {"v": 1, "token": bytes.fromhex("ab" * 32), "environment": "sandbox", "bundle_id": "co.example.push"}
    link.request("/register", request, response_callback=lambda r: result.update(response=r.response),
                 failed_callback=lambda r: result.update(failed=True))
    end = time.time() + 15
    while not result and time.time() < end:
        time.sleep(0.1)
    response = result.get("response") or {}
    link.teardown()
    return {"ok": response.get("ok"), "error": response.get("error"),
            "destination_hash": (response.get("destination_hash") or b"").hex()}


# --- The hub ---------------------------------------------------------------------------------------

class Hub:
    def __init__(self, workdir, push_port):
        self.workdir = workdir
        self.push_port = push_port
        self.observer_port = free_port()
        self.stock_port = free_port()
        self.lock = threading.Lock()
        self.serials = []           # interface objects in the order the hub added them
        self.pushes = []
        self.handler_calls = []
        self.children = {}

    # --- startup ---
    def start(self):
        for wheel in ("h2-4.4.1-py3-none-any.whl", "hpack-4.2.0-py3-none-any.whl", "hyperframe-6.1.0-py3-none-any.whl"):
            sys.path.insert(0, os.path.join(RNS_PUSH, "dist", "rns-push-0.1.0", "wheels", wheel))
        sys.path.insert(0, RNS_PUSH)
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import ec
        import RNS
        import rns_push.interface as push_interface
        from rns_push import cli
        self.RNS = RNS
        self.push_interface = push_interface
        hub_dir = os.path.join(self.workdir, "hub")
        os.makedirs(hub_dir, exist_ok=True)
        key_path = os.path.join(hub_dir, "AuthKey.p8")
        with open(key_path, "wb") as f:
            f.write(ec.generate_private_key(ec.SECP256R1()).private_bytes(
                serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        with open(os.path.join(hub_dir, "config"), "w") as f:
            f.write("[reticulum]\n  enable_transport = yes\n  share_instance = no\n  panic_on_interface_error = no\n\n"
                    "[logging]\n  loglevel = 7\n\n[interfaces]\n"
                    "  [[Push Hub]]\n    type = PushTCPServerInterface\n    enabled = yes\n"
                    "    listen_ip = 127.0.0.1\n    listen_port = %d\n    apns_key_file = %s\n"
                    "    apns_key_id = KEY1234567\n    apns_team_id = TEAM123456\n"
                    "    allowed_bundle_ids = co.example.push\n"
                    "  [[Observers]]\n    type = TCPServerInterface\n    enabled = yes\n"
                    "    listen_ip = 127.0.0.1\n    listen_port = %d\n"
                    "  [[Stock Hub]]\n    type = TCPServerInterface\n    enabled = yes\n"
                    "    listen_ip = 127.0.0.1\n    listen_port = %d\n"
                    % (self.push_port, key_path, self.observer_port, self.stock_port))
        import contextlib
        import io
        with contextlib.redirect_stdout(io.StringIO()):
            cli.main(["install-shim", "--config", hub_dir])

        hub = self

        class RecordingAPNs:
            def send(self, environment, token_hex, topic, collapse_id, payload, push_type="alert", priority=10):
                packets = []
                try:
                    for raw in json.loads(payload)["rns"]["packets"]:
                        packet = RNS.Packet(None, base64.b64decode(raw))
                        packet.unpack()
                        packets.append({"destination": packet.destination_hash.hex(),
                                        "packet_hash": packet.packet_hash.hex(), "type": packet.packet_type})
                except Exception as e:
                    packets.append({"error": str(e)})
                with hub.lock:
                    hub.pushes.append({"t": time.time(), "collapse_id": collapse_id, "push_type": push_type,
                                       "packets": packets})
                return 200, None

            def invalidate_token(self):
                pass

            def close(self):
                pass

        push_interface.make_apns_client = lambda key_pem, key_id, team_id: RecordingAPNs()

        stock_add = RNS.Transport.add_interface

        def add_interface(interface):
            with hub.lock:
                if not any(i is interface for i in hub.serials):
                    hub.serials.append(interface)
            return stock_add(interface)
        RNS.Transport.add_interface = staticmethod(add_interface)

        RNS.Reticulum(hub_dir)
        self.push_server = next(i for i in RNS.Transport.interfaces
                                if isinstance(i, push_interface.PushTCPServerInterface))
        end = time.time() + 30
        while self.push_server.service.destination is None and time.time() < end:
            time.sleep(0.1)
        if self.push_server.service.destination is None:
            raise SystemExit("the rns-push registration service did not start")
        self.registration = self.push_server.service.destination.hash.hex()

        # Observation only: record each call of rns-push's restore_paths_through and what it moved,
        # so its work is told apart from the 10 s repin tick's (which moves paths silently).
        self.restores = []
        stock_restore = self.push_server.restore_paths_through

        def restore_paths_through(interface):
            restored = stock_restore(interface)
            closing = hub.serial(interface)
            with hub.lock:
                hub.restores.append({"t": time.time(), "closing_iface": closing,
                                     "restored": [h.hex() for h in restored]})
            return restored
        self.push_server.restore_paths_through = restore_paths_through

        def make_handler(name, path_responses):
            class Handler:
                aspect_filter = "lxmf.delivery"

                def received_announce(self, destination_hash, announced_identity, app_data, announce_packet_hash,
                                      is_path_response):
                    with hub.lock:
                        hub.handler_calls.append({"t": time.time(), "handler": name,
                                                  "destination": destination_hash.hex(),
                                                  "is_path_response": is_path_response})
            handler = Handler()
            if path_responses:
                handler.receive_path_responses = True
            return handler
        RNS.Transport.register_announce_handler(make_handler("with_receive_path_responses", True))
        RNS.Transport.register_announce_handler(make_handler("without", False))

    # --- children ---
    def spawn(self, name, role, directory, port, tunnel=False, static_identity=False):
        log = open(os.path.join(self.workdir, name + ".log"), "a")
        arguments = [sys.executable, "-u", HERE, "--role", role, "--dir", directory, "--port", str(port)]
        if tunnel:
            arguments.append("--tunnel")
        if static_identity:
            arguments.append("--static-transport-identity")
        child = subprocess.Popen(arguments, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, text=True)
        log.close()
        self.children[name] = child
        ready = self.read(name, 30)
        if not ready or not ready.get("ready"):
            raise SystemExit("%s did not come up: %r (see %s.log)" % (name, ready, name))
        return ready

    def read(self, name, seconds):
        child = self.children[name]
        result = {}

        def reader():
            line = child.stdout.readline()
            if line:
                result["line"] = line
        thread = threading.Thread(target=reader, daemon=True)
        thread.start()
        thread.join(seconds)
        return json.loads(result["line"]) if "line" in result else None

    def ask(self, name, seconds=30, **command):
        child = self.children[name]
        child.stdin.write(json.dumps(command) + "\n")
        child.stdin.flush()
        return self.read(name, seconds)

    def quit(self, name):
        child = self.children.pop(name)
        try:
            child.stdin.write(json.dumps({"cmd": "quit"}) + "\n")
            child.stdin.flush()
        except OSError:
            pass
        try:
            child.wait(timeout=10)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()

    def stop(self):
        for name in list(self.children):
            child = self.children.pop(name)
            child.kill()
            child.wait()

    # --- what the hub knows ---
    def serial(self, interface):
        with self.lock:
            for n, i in enumerate(self.serials):
                if i is interface:
                    return n
        return None

    def describe(self, interface):
        if interface is None:
            return None
        parent = getattr(interface, "parent_interface", None)
        bound = getattr(interface, "bound_hash", None)
        return {"iface": self.serial(interface), "kind": type(interface).__name__,
                "server": getattr(parent, "name", None), "online": bool(getattr(interface, "online", False)),
                "dormant": bool(getattr(interface, "dormant", False)),
                "detached": bool(getattr(interface, "detached", False)),
                "in_transport": interface in self.RNS.Transport.interfaces,
                "bound_hash": bound.hex() if bound else None}

    def path(self, destination_hex):
        entry = self.RNS.Transport.path_table.get(bytes.fromhex(destination_hex))
        if entry is None:
            return {"present": False}
        return {"present": True, "hops": entry[2], "interface": self.describe(entry[5]),
                "timebase": self.RNS.Transport.timebase_from_random_blobs(entry[4])}

    def binding(self, destination_hex):
        with self.push_server.bindings_lock:
            return self.describe(self.push_server.bindings.get(bytes.fromhex(destination_hex)))

    def spawned(self, server):
        return [self.describe(i) for i in list(server.spawned_interfaces)]

    def newest_client_serial(self, server_name):
        with self.lock:
            for n in range(len(self.serials) - 1, -1, -1):
                parent = getattr(self.serials[n], "parent_interface", None)
                if getattr(parent, "name", None) == server_name:
                    return n
        return None

    def handlers(self, destination_hex):
        with self.lock:
            return [c for c in self.handler_calls if c["destination"] == destination_hex]

    def pushes_of(self, packet_hash_hex):
        with self.lock:
            return [p for p in self.pushes if any(q.get("packet_hash") == packet_hash_hex for q in p["packets"])]

    def tunnels(self):
        out = []
        with self.RNS.Transport.tunnels_lock:
            for tunnel_id, entry in list(self.RNS.Transport.tunnels.items()):
                out.append({"tunnel_id": tunnel_id.hex(), "interface": self.describe(entry[1]),
                            "paths": [h.hex() for h in entry[2].keys()]})
        return out


# --- `run`: the scenarios --------------------------------------------------------------------------

class Scenario:
    def __init__(self, hub, name, out):
        self.hub = hub
        self.name = name
        self.out = out
        self.t0 = time.time()

    def emit(self, step, **fields):
        line = {"scenario": self.name, "step": step, "t": round(time.time() - self.t0, 2)}
        line.update(fields)
        self.out(line)
        return line

    def wait_new_client(self, server_name, before, seconds=15):
        end = time.time() + seconds
        while time.time() < end:
            newest = self.hub.newest_client_serial(server_name)
            if newest is not None and newest != before:
                return newest
            time.sleep(0.1)
        return None

    def snapshot(self, step, destination, **extra):
        return self.emit(step, hub_path=self.hub.path(destination), binding=self.hub.binding(destination),
                         **extra)

    def observer(self, destination):
        heard = self.hub.ask("observer", cmd="announces", destination=destination)
        blobs = sorted({a["blob"] for a in heard["raw"]})
        return {"raw_frames": len(heard["raw"]),
                "distinct_announces": len(blobs),
                "contexts": sorted({a["context"] for a in heard["raw"]}),
                "path_response_frames": sum(1 for a in heard["raw"] if a["context"] == 0x0B),
                "handler_calls": heard["handler"],
                "frames": heard["raw"]}


def connect_client(scenario, name, directory, server_name, port, tunnel=False, static_identity=False):
    before = scenario.hub.newest_client_serial(server_name)
    ready = scenario.hub.spawn(name, "client", directory, port, tunnel=tunnel, static_identity=static_identity)
    serial = scenario.wait_new_client(server_name, before)
    return ready["destination"], serial


def probe(scenario, step, client_name, destination, wait=4.0):
    """O sends one packet to C; report whether C received it and whether the hub pushed it."""
    sent = scenario.hub.ask("observer", cmd="send", destination=destination)
    time.sleep(wait)
    arrived = None
    if client_name in scenario.hub.children:
        got = scenario.hub.ask(client_name, cmd="received")["received"]
        arrived = any(r["packet_hash"] == sent.get("packet_hash") for r in got)
    pushed = scenario.hub.pushes_of(sent.get("packet_hash"))
    return scenario.emit(step, sent=sent, arrived_on_live_socket=arrived, pushed=len(pushed) > 0, pushes=pushed,
                         hub_path=scenario.hub.path(destination), binding=scenario.hub.binding(destination))


def scenario_quiet(hub, out, name, registered):
    """C (optionally registered for push) connects, announces fully, disconnects, reconnects,
    announces quietly, and disconnects again. O probes after the quiet announce and at the end."""
    s = Scenario(hub, name, out)
    directory = os.path.join(hub.workdir, name + "-client")
    destination, first = connect_client(s, name + "-c1", directory, "Push Hub", hub.push_port)
    s.emit("connected", destination=destination, new_iface=first)
    if registered:
        result = hub.ask(name + "-c1", cmd="register", registration=hub.registration)
        time.sleep(0.5)
        s.snapshot("registered", destination, register=result)
        # An announce emitted in the same second as the binding's standing path entry would not
        # be newer than it (Transport.py:2517-2529), so wait out the second.
        time.sleep(1.5)
    hub.ask(name + "-c1", cmd="announce")
    time.sleep(4)
    s.snapshot("after_full_announce", destination, observer=s.observer(destination),
               hub_handlers=hub.handlers(destination), new_iface=first)
    hub.quit(name + "-c1")
    time.sleep(3)
    s.snapshot("after_first_disconnect", destination, push_spawned=hub.spawned(hub.push_server))
    destination2, second = connect_client(s, name + "-c2", directory, "Push Hub", hub.push_port)
    time.sleep(1)
    s.snapshot("after_reconnect_before_quiet", destination, new_iface=second, same_destination=destination2 == destination)
    quiet_at = time.time()
    hub.ask(name + "-c2", cmd="announce-quiet")
    time.sleep(1)
    s.snapshot("after_quiet_announce", destination, new_iface=second, hub_handlers=hub.handlers(destination))
    probe(s, "probe_right_after_quiet", name + "-c2", destination, wait=3)
    time.sleep(max(0, quiet_at + 13 - time.time()))
    s.snapshot("quiet_plus_13s", destination, new_iface=second)
    probe(s, "probe_quiet_plus_13s", name + "-c2", destination, wait=4)
    time.sleep(max(0, quiet_at + 25 - time.time()))
    s.snapshot("quiet_plus_25s", destination, new_iface=second, observer=s.observer(destination),
               hub_handlers=hub.handlers(destination))
    hub.quit(name + "-c2")
    time.sleep(3)
    s.snapshot("after_final_disconnect", destination, push_spawned=hub.spawned(hub.push_server))
    probe(s, "probe_after_final_disconnect", name + "-c2", destination, wait=6)


def scenario_restore(hub, out, name):
    """Claim 5 isolated from the repin tick: a registered C reconnects and announces quietly just
    after a repin tick, so the unbound connection closes ~3 s later, well before the next tick.
    Whatever then points the path back at the bound interface is restore_paths_through."""
    s = Scenario(hub, name, out)
    directory = os.path.join(hub.workdir, name + "-client")
    destination, first = connect_client(s, name + "-c1", directory, "Push Hub", hub.push_port)
    result = hub.ask(name + "-c1", cmd="register", registration=hub.registration)
    time.sleep(2)
    hub.ask(name + "-c1", cmd="announce")
    time.sleep(3)
    s.snapshot("after_full_announce", destination, register=result, new_iface=first)
    hub.quit(name + "-c1")
    time.sleep(2)
    destination2, second = connect_client(s, name + "-c2", directory, "Push Hub", hub.push_port)
    time.sleep(1)
    hub.ask(name + "-c2", cmd="announce-quiet")
    time.sleep(0.5)
    s.snapshot("after_quiet_announce_1", destination, new_iface=second)
    # Wait for the repin tick to move the path back to the bound interface: that is the tick's phase.
    end = time.time() + 15
    while time.time() < end and (hub.path(destination).get("interface") or {}).get("iface") != first:
        time.sleep(0.05)
    tick = time.time()
    s.snapshot("repin_tick_seen", destination, new_iface=second)
    # A quiet announce must be emitted in a later second than the standing entry the tick wrote.
    time.sleep(1.2)
    hub.ask(name + "-c2", cmd="announce-quiet")
    time.sleep(0.5)
    s.snapshot("after_quiet_announce_2", destination, new_iface=second, seconds_since_tick=round(time.time() - tick, 2))
    probe(s, "probe_after_quiet_2", name + "-c2", destination, wait=1.5)
    with hub.lock:
        restores_before = len(hub.restores)
    hub.quit(name + "-c2")
    time.sleep(0.5)
    with hub.lock:
        restores = hub.restores[restores_before:]
    s.snapshot("after_final_disconnect", destination, seconds_since_tick=round(time.time() - tick, 2),
               restore_paths_through_calls=restores)
    probe(s, "probe_after_final_disconnect", name + "-c2", destination, wait=5)
    s.emit("observer_total", observer=s.observer(destination))


def scenario_tunnel(hub, out, name, server_name, port, registered, reconnect, static_identity=False):
    """Step 3: a client WITH tunnel synthesis announces fully, loses its connection, reconnects, and
    does NOT announce. Is its path re-pointed by handle_tunnel alone? `reconnect` is "restart" (a
    new process on the same config dir, as an app relaunch) or "socket-drop" (the same process's
    TCPClientInterface reconnects after its socket closes)."""
    s = Scenario(hub, name, out)
    directory = os.path.join(hub.workdir, name + "-client")
    destination, first = connect_client(s, name + "-c1", directory, server_name, port, tunnel=True,
                                        static_identity=static_identity)
    end = time.time() + 10
    while time.time() < end and not any(t["interface"] and t["interface"]["iface"] == first for t in hub.tunnels()):
        time.sleep(0.2)
    identity = hub.ask(name + "-c1", cmd="transport-identity")
    s.emit("connected", destination=destination, new_iface=first, tunnels=hub.tunnels(), client=identity)
    if registered:
        result = hub.ask(name + "-c1", cmd="register", registration=hub.registration)
        time.sleep(2)
        s.emit("registered", register=result)
    hub.ask(name + "-c1", cmd="announce")
    time.sleep(4)
    s.snapshot("after_full_announce", destination, new_iface=first, tunnels=hub.tunnels())
    if reconnect == "restart":
        hub.quit(name + "-c1")
        time.sleep(3)
        s.snapshot("after_disconnect", destination, tunnels=hub.tunnels())
        client = name + "-c2"
        destination2, second = connect_client(s, client, directory, server_name, port, tunnel=True,
                                              static_identity=static_identity)
    else:
        client = name + "-c1"
        before = hub.newest_client_serial(server_name)
        hub.ask(client, cmd="drop-socket")
        time.sleep(1)
        s.snapshot("after_disconnect", destination, tunnels=hub.tunnels())
        second = s.wait_new_client(server_name, before, seconds=20)
    end = time.time() + 10
    while time.time() < end and not any(t["interface"] and t["interface"]["iface"] == second for t in hub.tunnels()):
        time.sleep(0.2)
    identity = hub.ask(client, cmd="transport-identity")
    s.snapshot("reconnected_no_announce", destination, new_iface=second, tunnels=hub.tunnels(), client=identity)
    probe(s, "probe_reconnected_no_announce", client, destination, wait=3)
    time.sleep(10)
    s.snapshot("reconnected_no_announce_plus_14s", destination, new_iface=second)
    probe(s, "probe_reconnected_no_announce_plus_14s", client, destination, wait=3)
    hub.quit(client)


def run(workdir):
    say = protocol_streams()
    os.makedirs(workdir, exist_ok=True)
    record = open(os.path.join(workdir, "quiet_announce.jsonl"), "w")

    def out(line):
        say(line)
        record.write(json.dumps(line) + "\n")
        record.flush()

    hub = Hub(workdir, free_port())
    try:
        hub.start()
        import RNS
        out({"step": "versions", "rns": RNS.__version__ if hasattr(RNS, "__version__") else None,
             "rns_file": RNS.__file__, "rns_push": hub.push_interface.__file__,
             "registration": hub.registration})
        hub.spawn("observer", "observer", os.path.join(workdir, "observer"), hub.observer_port)
        scenario_quiet(hub, out, "registered", registered=True)
        scenario_quiet(hub, out, "unregistered", registered=False)
        scenario_restore(hub, out, "registered-restore")
        scenario_tunnel(hub, out, "tunnel-stock-restart", "Stock Hub", hub.stock_port, registered=False,
                        reconnect="restart")
        scenario_tunnel(hub, out, "tunnel-stock-restart-static-identity", "Stock Hub", hub.stock_port,
                        registered=False, reconnect="restart", static_identity=True)
        scenario_tunnel(hub, out, "tunnel-stock-socket-drop", "Stock Hub", hub.stock_port, registered=False,
                        reconnect="socket-drop")
        scenario_tunnel(hub, out, "tunnel-push-registered-socket-drop", "Push Hub", hub.push_port,
                        registered=True, reconnect="socket-drop")
        out({"step": "pushes", "pushes": hub.pushes, "restore_paths_through_calls": hub.restores})
    finally:
        hub.stop()
        record.close()
    os._exit(0)


# --- `serve`: a hub for QuietAnnounceLiveTests -------------------------------------------------------

def serve(port, workdir):
    say = protocol_streams()
    os.makedirs(workdir, exist_ok=True)
    hub = Hub(workdir, port)
    hub.start()
    hub.spawn("observer", "observer", os.path.join(workdir, "observer"), hub.observer_port)
    say({"ready": True, "port": port, "registration": hub.registration})
    for line in sys.stdin:
        words = line.split()
        if not words:
            continue
        try:
            name, argument = words[0], (words[1] if len(words) > 1 else None)
            if name == "path":
                say(hub.path(argument))
            elif name == "binding":
                say({"binding": hub.binding(argument)})
            elif name == "ifaces":
                say({"ifaces": hub.spawned(hub.push_server)})
            elif name == "handlers":
                say({"handlers": hub.handlers(argument)})
            elif name == "observer-announces":
                say(Scenario(hub, "serve", say).observer(argument))
            elif name == "observer-send":
                say(hub.ask("observer", cmd="send", destination=argument))
            elif name == "pushes":
                say({"pushes": hub.pushes})
            else:
                say({"error": "unknown command %r" % name})
        except Exception as e:
            say({"error": "%s: %s" % (type(e).__name__, e)})
    hub.stop()
    os._exit(0)


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--role":
        import argparse
        parser = argparse.ArgumentParser()
        parser.add_argument("--role", choices=["observer", "client"], required=True)
        parser.add_argument("--dir", required=True)
        parser.add_argument("--port", type=int, required=True)
        parser.add_argument("--tunnel", action="store_true")
        parser.add_argument("--static-transport-identity", action="store_true")
        args = parser.parse_args()
        if args.role == "observer":
            run_observer(args.dir, args.port)
        else:
            run_client(args.dir, args.port, args.tunnel, args.static_transport_identity)
        return
    if len(sys.argv) == 3 and sys.argv[1] == "run":
        run(sys.argv[2])
    elif len(sys.argv) == 4 and sys.argv[1] == "serve":
        serve(int(sys.argv[2]), sys.argv[3])
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
