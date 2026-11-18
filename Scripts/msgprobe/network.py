#!/usr/bin/env python
"""A small reference network for LiveMessagingLadderTests. The test starts and stops it.

    <rns-latest python> -u network.py <port> <workdir>

Three reference processes, each its own Reticulum instance with its own config dir under <workdir>:

  hub   this process: a transport node (`enable_transport = yes`) with a TCPServerInterface on
        127.0.0.1:<port>. Nothing else connects to anything; the node under test dials this port too.
  pn    a propagation node: an LXMF 1.3 router with `enable_propagation()`, stamp cost 13 (the lowest
        LXMF accepts), no autopeering. TCPClientInterface to the hub.
  peer  an LXMF 1.3 client that echoes every message it receives back to its sender, same title and
        content, desired method OPPORTUNISTIC (the reference switches to DIRECT itself when the content
        does not fit one packet, LXMessage.py:404-408). Stamp cost none, so nothing is enforced. It
        asks `pn` for its messages as soon as it starts (`request_messages_from_propagation_node`,
        requesting the node's path first if it has none) and again every 10 s. TCPClientInterface to
        the hub.

Ready: once the hub holds a path to the peer's delivery destination and to the node's propagation
destination, that is, both have announced THROUGH the hub, this prints ONE line on stdout:

    {"peer": "<hex delivery hash>", "node": "<hex propagation hash>"}

Otherwise it prints `NETWORK-FAILED <reason>` on stderr and exits 1 (a port in use, the interface
not coming up, a child exiting, no path within 90 s). The same line and exit if a child dies later.

Control, one command per stdin line, each answered by one stdout line `ok <command>` or
`error <command> <reason>`:

  drop-links  the peer tears down every inbound link to its delivery destination
  peer-off    the peer process stops (SIGTERM, so it saves its state as a quitting client does)
  peer-on     the peer process starts again, same identity and storage; answered once the hub has
              heard its new announce
  node-stored answered `ok node-stored <count>`: how many messages the propagation node's router
              holds in `propagation_entries`, as the node process last published them
  hub-path <hex>  answered `ok hub-path <hex> hops=<n>` when the hub's path table holds that
              destination, `ok hub-path <hex> none` when it does not

End of stdin (the test process went away) stops everything. Each child also exits when its own stdin
closes, so nothing outlives this process.

Logs (all at RNS loglevel 5): the hub's on this process's stderr; `<workdir>/pn.log`,
`<workdir>/peer.log` (appended across restarts); and the peer's own records:
  <workdir>/peer/received.log  one line per message the peer's router delivered to it
  <workdir>/peer/echo.log      one line per echo queued, delivered or failed
  <workdir>/peer/links.log     one line per inbound link to its delivery destination, as it appears
and the node's: <workdir>/pn/stored, one line "<transient id> <destination>" per stored message.
"""
import json
import os
import socket
import subprocess
import sys
import threading
import time

HERE = os.path.abspath(__file__)


def write_config(directory, port, transport):
    os.makedirs(directory, exist_ok=True)
    if transport:
        interface = ("    type = TCPServerInterface\n    listen_ip = 127.0.0.1\n"
                     "    listen_port = %d\n" % port)
    else:
        interface = ("    type = TCPClientInterface\n    target_host = 127.0.0.1\n"
                     "    target_port = %d\n" % port)
    with open(os.path.join(directory, "config"), "w") as f:
        f.write("[reticulum]\n  enable_transport = %s\n  share_instance = no\n\n"
                "[logging]\n  loglevel = 5\n\n"
                "[interfaces]\n  [[Hub]]\n%s    enabled = yes\n" % ("yes" if transport else "no", interface))


def load_identity(RNS, directory):
    path = os.path.join(directory, "identity")
    if os.path.exists(path):
        identity = RNS.Identity.from_file(path)
        assert identity is not None, "the identity file did not load"
        return identity
    identity = RNS.Identity()
    identity.to_file(path)
    return identity


def publish(directory, name, value):
    tmp = os.path.join(directory, name + ".tmp")
    with open(tmp, "w") as f:
        f.write(value)
    os.replace(tmp, os.path.join(directory, name))


def record(directory, name, line):
    with open(os.path.join(directory, name), "a") as f:
        f.write("%.3f %s\n" % (time.time(), line))


def exit_when_stdin_closes(on_line=None):
    """Read stdin until it closes, then end the process: the supervisor is gone."""
    def run():
        for line in sys.stdin:
            if on_line:
                on_line(line.strip())
        os._exit(0)
    threading.Thread(target=run, daemon=True).start()


# --- Children -------------------------------------------------------------------------------------

def run_pn(directory, port):
    write_config(directory, port, transport=False)
    import RNS
    import LXMF
    RNS.Reticulum(directory)
    identity = load_identity(RNS, directory)
    router = LXMF.LXMRouter(identity=identity, storagepath=os.path.join(directory, "lxmf"), autopeer=False,
                            propagation_cost=LXMF.LXMRouter.PROPAGATION_COST_MIN, propagation_cost_flexibility=0)
    router.enable_propagation()     # announces after NODE_ANNOUNCE_DELAY (20 s, LXMRouter.py:403-405)
    publish(directory, "address", RNS.hexrep(router.propagation_destination.hash, delimit=False))
    exit_when_stdin_closes()
    # What the node's own router holds: one line per stored message, "<transient id> <destination>",
    # straight from `propagation_entries`, which only `lxmf_propagation` fills (LXMRouter.py:2881).
    while True:
        entries = list(router.propagation_entries.items())
        publish(directory, "stored", "".join("%s %s\n" % (RNS.hexrep(tid, delimit=False),
                                                         RNS.hexrep(entry[0], delimit=False))
                                             for tid, entry in entries))
        time.sleep(0.2)


def run_peer(directory, port, pn_hex):
    write_config(directory, port, transport=False)
    import RNS
    import LXMF
    RNS.Reticulum(directory)
    identity = load_identity(RNS, directory)
    router = LXMF.LXMRouter(identity=identity, storagepath=os.path.join(directory, "lxmf"), autopeer=False)
    source = router.register_delivery_identity(identity, display_name="Echo peer", stamp_cost=None)
    pn = bytes.fromhex(pn_hex)
    router.set_outbound_propagation_node(pn)
    lock = threading.Lock()
    pending = []            # (message hash, source hash, title, content) waiting for the sender's identity
    asked_path = set()

    def head(content):
        return content[:24].decode("utf-8", "replace")

    def on_message(m):
        record(directory, "received.log",
               "hash=%s source=%s length=%d head=%s method=%s signature=%s unverified=%s" % (
                   RNS.hexrep(m.hash, delimit=False), RNS.hexrep(m.source_hash, delimit=False), len(m.content),
                   head(m.content), m.method, m.signature_validated, getattr(m, "unverified_reason", None)))
        with lock:
            pending.append((m.hash, m.source_hash, m.title, m.content))

    router.register_delivery_callback(on_message)

    def echo(original_hash, source_hash, title, content):
        sender = RNS.Identity.recall(source_hash)
        if sender is None:
            if source_hash not in asked_path:
                asked_path.add(source_hash)
                RNS.Transport.request_path(source_hash)
            return False
        destination = RNS.Destination(sender, RNS.Destination.OUT, RNS.Destination.SINGLE, "lxmf", "delivery")
        message = LXMF.LXMessage(destination, source, content, title, desired_method=LXMF.LXMessage.OPPORTUNISTIC)
        tag = "echo-of=%s length=%d head=%s" % (RNS.hexrep(original_hash, delimit=False), len(content), head(content))

        def concluded(state):
            def callback(m):
                record(directory, "echo.log", "%s state=%s method=%s representation=%s" % (
                    tag, state, m.method, m.representation))
            return callback

        message.register_delivery_callback(concluded("delivered"))
        message.register_failed_callback(concluded("failed"))
        router.handle_outbound(message)
        record(directory, "echo.log", "%s state=queued method=%s representation=%s" % (
            tag, message.method, message.representation))
        return True

    def control(command):
        if command == "drop-links":
            dropped = 0
            for link in list(source.links):
                if link.status != RNS.Link.CLOSED:
                    link.teardown()
                    dropped += 1
            record(directory, "control.log", "drop-links dropped=%d" % dropped)

    publish(directory, "address", RNS.hexrep(source.hash, delimit=False))
    exit_when_stdin_closes(control)
    last_announce = 0
    last_sync = 0
    resync = (LXMF.LXMRouter.PR_IDLE, LXMF.LXMRouter.PR_COMPLETE)
    seen_links = set()
    while True:
        time.sleep(0.2)
        now = time.time()
        # Every inbound link to our delivery destination, once, as it appears (Destination.py:533).
        for link in list(source.links):
            if link.link_id not in seen_links:
                seen_links.add(link.link_id)
                record(directory, "links.log", "link=%s" % RNS.hexrep(link.link_id, delimit=False))
        with lock:
            waiting = list(pending)
        for entry in waiting:
            if echo(*entry):
                with lock:
                    pending.remove(entry)
        if now - last_announce >= 30:
            router.announce(source.hash)
            last_announce = now
        if now - last_sync >= 10:
            last_sync = now
            state = router.propagation_transfer_state
            if state in resync or state >= LXMF.LXMRouter.PR_NO_PATH:
                router.request_messages_from_propagation_node(identity)


# --- Supervisor (and hub) -------------------------------------------------------------------------

def supervise(port, workdir):
    protocol = sys.stdout
    # RNS logs with print(): send it to stderr so stdout carries only the protocol lines.
    sys.stdout = sys.stderr
    children = {}
    expected_exit = set()

    def say(line):
        protocol.write(line + "\n")
        protocol.flush()

    def stop_children():
        for name, child in list(children.items()):
            expected_exit.add(name)
            if child.poll() is None:
                child.terminate()
        for child in list(children.values()):
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()

    def fail(reason):
        print("NETWORK-FAILED " + reason, file=sys.stderr, flush=True)
        stop_children()
        os._exit(1)

    # As tunnelprobe/hub.py: RNS only logs a failed bind and carries on, so check the port first.
    probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        probe.bind(("127.0.0.1", port))
    except OSError as e:
        fail("port %d is in use: %s" % (port, e))
    finally:
        probe.close()

    hub_dir = os.path.join(workdir, "hub")
    pn_dir = os.path.join(workdir, "pn")
    peer_dir = os.path.join(workdir, "peer")
    write_config(hub_dir, port, transport=True)
    import RNS
    RNS.Reticulum(hub_dir)
    if not any(getattr(i, "name", None) == "Hub" and getattr(i, "online", False) for i in RNS.Transport.interfaces):
        fail("the hub's TCPServerInterface on port %d did not come up" % port)

    def spawn(name, arguments):
        log = open(os.path.join(workdir, name + ".log"), "a")
        child = subprocess.Popen([sys.executable, "-u", HERE, "--role", name] + arguments,
                                 stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT, text=True)
        log.close()
        expected_exit.discard(name)
        children[name] = child
        return child

    def wait_for(seconds, condition, what):
        end = time.time() + seconds
        while time.time() < end:
            value = condition()
            if value:
                return value
            for name, child in children.items():
                if child.poll() is not None and name not in expected_exit:
                    fail("%s exited with status %s while waiting for %s; see %s" % (
                        name, child.returncode, what, os.path.join(workdir, name + ".log")))
            time.sleep(0.2)
        fail("no %s within %d s" % (what, seconds))

    def read_address(directory):
        try:
            with open(os.path.join(directory, "address")) as f:
                return f.read().strip()
        except OSError:
            return None

    spawn("pn", ["--dir", pn_dir, "--port", str(port)])
    pn_hex = wait_for(30, lambda: read_address(pn_dir), "propagation node address")
    peer_arguments = ["--dir", peer_dir, "--port", str(port), "--pn", pn_hex]
    spawn("peer", peer_arguments)
    peer_hex = wait_for(30, lambda: read_address(peer_dir), "peer address")
    peer_hash, pn_hash = bytes.fromhex(peer_hex), bytes.fromhex(pn_hex)
    wait_for(90, lambda: RNS.Transport.has_path(peer_hash) and RNS.Transport.has_path(pn_hash),
             "path at the hub to both the peer and the propagation node")

    def watchdog():
        while True:
            time.sleep(0.5)
            for name, child in list(children.items()):
                if child.poll() is not None and name not in expected_exit:
                    fail("%s exited with status %s; see %s" % (
                        name, child.returncode, os.path.join(workdir, name + ".log")))
    threading.Thread(target=watchdog, daemon=True).start()

    say(json.dumps({"peer": peer_hex, "node": pn_hex}))

    def control_count():
        try:
            with open(os.path.join(peer_dir, "control.log")) as f:
                return len(f.read().splitlines())
        except OSError:
            return 0

    def heard_since(moment):
        entry = RNS.Transport.path_table.get(peer_hash)
        return entry is not None and entry[0] >= moment

    for line in sys.stdin:
        command = line.strip()
        if not command:
            continue
        peer = children.get("peer")
        if command == "drop-links":
            if peer is None or peer.poll() is not None:
                say("error drop-links the peer is off")
                continue
            before = control_count()
            peer.stdin.write("drop-links\n")
            peer.stdin.flush()
            end = time.time() + 10
            while control_count() == before and time.time() < end:
                time.sleep(0.1)
            say("ok drop-links" if control_count() > before else "error drop-links the peer did not answer")
        elif command == "peer-off":
            expected_exit.add("peer")
            if peer is not None and peer.poll() is None:
                peer.terminate()
                try:
                    peer.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    peer.kill()
                    peer.wait()
            say("ok peer-off")
        elif command == "peer-on":
            if peer is not None and peer.poll() is None:
                say("error peer-on the peer is already running")
                continue
            started = time.time()
            spawn("peer", peer_arguments)
            end = time.time() + 60
            while not heard_since(started) and time.time() < end:
                if children["peer"].poll() is not None:
                    break
                time.sleep(0.2)
            say("ok peer-on" if heard_since(started) else "error peer-on the hub did not hear the peer's announce")
        elif command.startswith("hub-path "):
            try:
                wanted = bytes.fromhex(command[len("hub-path "):])
            except ValueError:
                say("error %s not a hex hash" % command)
                continue
            entry = RNS.Transport.path_table.get(wanted)
            say("ok %s %s" % (command, "none" if entry is None else "hops=%d" % entry[2]))
        elif command == "node-stored":
            try:
                with open(os.path.join(pn_dir, "stored")) as f:
                    say("ok node-stored %d" % len(f.read().splitlines()))
            except OSError as e:
                say("error node-stored %s" % e)
        else:
            say("error %s unknown command" % command)

    stop_children()
    os._exit(0)


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--role":
        import argparse
        ap = argparse.ArgumentParser()
        ap.add_argument("--role", choices=["pn", "peer"], required=True)
        ap.add_argument("--dir", required=True)
        ap.add_argument("--port", type=int, required=True)
        ap.add_argument("--pn")
        args = ap.parse_args()
        if args.role == "pn":
            run_pn(args.dir, args.port)
        else:
            run_peer(args.dir, args.port, args.pn)
        return
    if len(sys.argv) != 3:
        print("usage: network.py <port> <workdir>", file=sys.stderr)
        sys.exit(2)
    port, workdir = int(sys.argv[1]), sys.argv[2]
    os.makedirs(workdir, exist_ok=True)
    supervise(port, workdir)


if __name__ == "__main__":
    main()
