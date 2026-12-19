# shellcheck shell=bash
# Supply a Valkey 9.0.0 src/ directory containing valkey-server and valkey-cli.
# The shell under test uses the production scripts, including their auth path.
Describe "Valkey Cluster interrupted migrations on Valkey 9"
  Skip if "VALKEY_BIN_DIR not set" [ -z "${VALKEY_BIN_DIR:-}" ]

  engine_case() {
    python3 - "$BASH" "$1" <<'PY'
import os
import random
import re
import signal
import subprocess as sp
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

shell, case = sys.argv[1:]
bin_dir = Path(os.environ["VALKEY_BIN_DIR"]).resolve()
cli = bin_dir / "valkey-cli"
server = bin_dir / "valkey-server"
assert "v=9.0.0 " in sp.check_output([server, "--version"], text=True)
base = random.randrange(16000, 32000)
pods = [f"{s}-{r}.headless.test" for r in range(2) for s in "abcd"]
env = dict(os.environ, VALKEYCLI_AUTH="local-engine-test", VALKEY_DEFAULT_PASSWORD="local-engine-test",
           SERVICE_PORT="6379", CURRENT_SHARD_COMPONENT_SHORT_NAME="d", CURRENT_POD_NAME="d-0",
           CURRENT_SHARD_POD_FQDN_LIST=pods[3]+","+pods[7],
           ALL_SHARDS_COMPONENT_SHORT_NAMES="a:a,b:b,c:c,d:d",
           ALL_SHARDS_POD_FQDN_MAP=";".join(f"{s}={pods[i]},{pods[i+4]}" for i,s in enumerate("abcd")))
servers = []
ids = []
x, t, k = 3, 0, 11001

def call(i, *args, data=None):
    return sp.check_output([cli, "--raw", "-p", str(base+i), *map(str, args)],
                           env=env, input=data, text=True, timeout=8).strip()

def cluster(i, *args):
    return call(i, "CLUSTER", *args)

def nodes(i):
    return [line.split() for line in cluster(i, "NODES").splitlines()]

def myself(i):
    return next(row for row in nodes(i) if "myself" in row[2])

def slots(i):
    return sum(int(r.split("-")[-1])-int(r.split("-")[0])+1
               for r in myself(i)[8:] if not r.startswith("["))

def wait(test):
    for _ in range(200):
        if test():
            return
        time.sleep(.05)
    raise AssertionError(test)

def start(root, size):
    for i, pod in enumerate(pods):
        directory = root / pod
        directory.mkdir()
        conf = directory / "server.conf"
        conf.write_text(f"""port {base+i}
bind 127.0.0.1
cluster-enabled yes
cluster-announce-ip 127.0.0.1
cluster-announce-hostname {pod}
cluster-allow-replica-migration no
cluster-node-timeout 5000
requirepass local-engine-test
masterauth local-engine-test
repl-diskless-sync-delay 0
loglevel {"notice" if case.startswith("R3") else "warning"}
save ""
""")
        with (directory / "server.log").open("wb") as log:
            servers.append(sp.Popen([server, conf], cwd=directory, stdout=log))
    time.sleep(.2)
    assert all(p.poll() is None for p in servers)
    ids.extend(cluster(i, "MYID") for i in range(8))
    members = [i for i in range(8) if i % 4 < size]
    ranges = [(0, 5461), (5462, 10922), (10923, 16383)] if size == 3 else [
        (0, 4095), (4096, 8191), (12288, 16383), (8192, 12287)]
    if case.startswith("R3-") or case.startswith("R4-"):
        # Keep just three slots on X to make repeated fault injection cheap.
        # Only T has a deficit, so the normal reshard after STABLE goes to T.
        ranges = [(0, 5457), (5458, 10918), (10919, 11000, 11004, 16383), (11001, 11003)]
    for i, bounds in enumerate(ranges):
        assert cluster(i, "ADDSLOTSRANGE", *bounds) == "OK"
    for i in members[1:]:
        assert cluster(0, "MEET", "127.0.0.1", base+i) == "OK"
    wait(lambda: all(len(nodes(i)) == len(members) and "cluster_state:ok" in cluster(i, "INFO")
                     for i in members))
    for i in range(size):
        assert cluster(i+4, "REPLICATE", ids[i]) == "OK"
    wait(lambda: all("state=online" in call(i, "INFO", "replication") for i in range(size)))
    wait(lambda: all(sum("slave" in row[2] for row in nodes(i)) == size for i in members))
    # Translate addresses only. Keep all CLI commands, options and responses intact.
    wrapper = root / "valkey-cli"
    mapping = "\n".join(f"{pod}) port={base+i} ;;" for i, pod in enumerate(pods))
    wrapper.write_text(f"""#!/bin/bash
translate() {{
  case "$1" in
{mapping}
    *) exit 2 ;;
  esac
}}
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h) translate "$2"; args+=(-h 127.0.0.1); shift ;;
    -p) args+=(-p "$port"); shift ;;
    *.headless.test:6379) translate "${{1%:*}}"; args+=("127.0.0.1:$port") ;;
    *) args+=("$1") ;;
  esac
  shift
done
exec "{cli}" "${{args[@]}}"
""")
    wrapper.chmod(0o700)
    env["PATH"] = str(root) + os.pathsep + env["PATH"]

def action(name="shard_remove", timeout=30, budget=20, cut=None, inject=None):
    # Valkey omits administrative commands from MONITOR. Follow its
    # real, local notice log from the end of fixture setup instead.
    if cut:
        node, event = cut
        stream = (Path(tmp) / pods[node] / "server.log").open("rb")
        stream.seek(0, 2)
    script = "source ../cluster-scripts/roster.sh; source ../cluster-scripts/manage.sh; host_resolves() { [[ $1 == [a-d]-[01].headless.test ]]; }; " + name
    proc = sp.Popen([shell, "-c", script], start_new_session=True, text=True,
                    stdout=sp.PIPE, stderr=sp.STDOUT, env=dict(env, VALKEY_CLUSTER_SOFT_DEADLINE=str(budget)))
    if inject:
        try:
            inject(proc)
        except BaseException:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()
            raise
    if cut:
        try:
            until = time.monotonic() + timeout
            while event not in stream.readline():
                assert proc.poll() is None and time.monotonic() < until, event
                time.sleep(.0001)
        finally:
            stream.close()
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
    try:
        out = proc.communicate(timeout=timeout)[0]
    except sp.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        out = proc.communicate()[0]
    return proc.returncode, out

def retry(name="shard_remove", timeout=30, budget=20):
    attempts = []
    for attempt in range(21):
        rc, out = action(name, timeout, budget)
        if rc == 0:
            return attempts
        attempts.append((rc, out))
        assert "retry_safe=no" not in out, attempts
        if attempt < 20:
            time.sleep(5 * timeout / 30)
    raise AssertionError(attempts)

def absence():
    for i in (0, 1, 2, 4, 5, 6):
        view = cluster(i, "NODES")
        assert all(ids[j] not in view and pods[j] not in view for j in (x, x+4)), view
        assert "[" not in view and "cluster_slots_assigned:16384" in cluster(i, "INFO")
    assert sorted(slots(i) for i in range(3)) == [5461, 5461, 5462]
    assert all(len(nodes(i)) == 1 and slots(i) == 0 for i in (x, x+4))

def ack_timeout(i, *args):
    replica = servers[i+4]
    replica.send_signal(signal.SIGSTOP)
    try:
        reply = cluster(i, "SETSLOT", k, *args)
        assert "NOREPLICAS" in reply, reply
    finally:
        replica.send_signal(signal.SIGCONT)


def writes():
    return [sorted(re.findall(r"cmdstat_(cluster\|(?:setslot|reset|forget|addslots|delslots)|migrate):calls=(\d+)",
                              call(i, "INFO", "commandstats"))) for i in range(8)]

def setslot(i, *args, slot=k):
    assert cluster(i, "SETSLOT", slot, *args) == "OK"

def pair():
    setslot(t, "IMPORTING", ids[x])
    setslot(x, "MIGRATING", ids[t])

def reject(phase):
    before = writes()
    assert any(name == "cluster|setslot" for row in before for name, _ in row)
    rc, out = action()
    assert rc and "phase="+phase+" " in out, out
    assert writes() == before, out
    if phase == "open-split":
        assert "retry_safe=no" in out and key not in out, out
        assert f"k={k} O={ids[x]} X={ids[x]} T={ids[t]}" in out, out

# The hash tag 8477 selects the CT slot, 11001.
key = "{8477}data"

def asking(i, cmd):
    reply = call(i, data="ASKING\n"+cmd+"\n").splitlines()
    assert reply[0] == "OK", reply
    return reply[1]

def concurrent_drain():
    # Use a surviving node and follow real ASK/MOVED redirects. Each write
    # gets a new name so a later successful write cannot mask a lost one.
    neighbor = "{3685}next"
    assert int(cluster(x, "KEYSLOT", neighbor)) == k+1
    expected = {}
    def write_pair():
        for prefix in (key, neighbor):
            name = prefix + str(len(expected))
            value = "v" + str(len(expected))
            assert call(1, "-c", "SET", name, value) == "OK"
            expected[name] = value

    write_pair()
    with ThreadPoolExecutor(max_workers=1) as pool:
        task = pool.submit(retry)
        while not task.done():
            write_pair()
            time.sleep(.02)
        task.result()
    assert len(expected) > 2
    assert pipeline(t, "".join(f"GET {n}\n" for n in expected)) == list(expected.values())
    assert sum(int(call(i, "DBSIZE")) for i in range(3)) == len(expected)

def closing_race():
    assert call(x, "SET", key, "original") == "OK"
    if case == "R3-expire":
        assert call(x, "SET", key+"2", "short") == "OK"
    pair()
    # Obtain a real ASK before X stops redirecting. Hold the client's
    # follow-up until the action has read both counts and issued STABLE.
    delayed = f"SET {key}3 redirected"
    assert call(x, *delayed.split()).startswith(f"ASK {k} ")
    before = writes()
    assert call(x, "CLIENT", "PAUSE", 4000, "WRITE") == "OK"

    def inject(proc):
        wait(lambda: "blocked_clients:1" in call(x, "INFO", "clients"))
        os.killpg(proc.pid, signal.SIGSTOP)
        try:
            if case == "R3-ask-before":
                assert asking(t, delayed) == "OK"
            assert call(x, "CLIENT", "UNPAUSE") == "OK"
            wait(lambda: f"[{k}->-{ids[t]}]" not in myself(x))
            if case == "R3-ask-after":
                assert asking(t, delayed) == "OK"
            if case == "R3-expire":
                assert cluster(x, "COUNTKEYSINSLOT", k) == "2"
                assert call(x, "PEXPIRE", key+"2", 1) == "1"
                wait(lambda: cluster(x, "COUNTKEYSINSLOT", k) == "1")
        finally:
            os.killpg(proc.pid, signal.SIGCONT)

    rc, out = action(budget=0, inject=inject)
    assert call(x, "GET", key) == "original"
    if case == "R3-expire":
        assert rc and "phase=progress " in out and "nx=2" not in out, out
        retry()
        absence()
        assert call(t, "-c", "GET", key) == "original"
        assert sum(int(call(i, "DBSIZE")) for i in range(3)) == 1
    else:
        assert rc and "phase=open-split retry_safe=no" in out and "nx=1 nt=1" in out, out
        assert writes()[t] == before[t]
        assert asking(t, "GET "+key+"3") == "redirected"
        reject("open-split")

def interrupted():
    if case in ("R3-ask-before", "R3-ask-after", "R3-expire"):
        closing_race()
        return
    if case == "R3-empty":
        pair()
        concurrent_drain()
        absence()
        return
    if case == "R3-stable":
        # Advance the replica's view to T first. Both subsequent commands
        # remain unacknowledged, so the primary has no marker to clear.
        setslot(t, "IMPORTING", ids[x])
        cluster(t, "BUMPEPOCH")
        servers[x+4].send_signal(signal.SIGSTOP)
        try:
            for cmd in ("NODE", "MIGRATING"):
                assert "NOREPLICAS" in cluster(x, "SETSLOT", k, cmd, ids[t], "TIMEOUT", 1)
        finally:
            servers[x+4].send_signal(signal.SIGCONT)
        marker = f"[{k}->-{ids[t]}]"
        wait(lambda: marker in myself(x+4))
        setslot(t, "NODE", ids[t])
        wait(lambda: slots(x) == 2)
        assert marker in myself(x+4) and marker not in myself(x)
        before = writes()
        rc, out = action(budget=0)
        assert rc and "phase=progress " in out, out
        assert marker not in myself(x+4) and writes()[x] != before[x]
    elif case == "R3-ack":
        ack_timeout(t, "IMPORTING", ids[x])
        wait(lambda: f"[{k}-<-{ids[x]}]" in myself(t+4))
        ack_timeout(x, "MIGRATING", ids[t])
        assert not myself(t)[-1].startswith("[") and not myself(x)[-1].startswith("[")
    elif case == "R3-target":
        pair()
        ack_timeout(t, "NODE", ids[t])
    elif case == "R3-source":
        pair()
        setslot(t, "NODE", ids[t])
        ack_timeout(x, "NODE", ids[t])
    elif case == "R3-purge":
        rc, _ = action(cut=(x+4, b"CLUSTER RESET HARD"))
        assert rc == -signal.SIGKILL
    else:
        assert call(x, "SET", key, "value") == "OK"
        pair()
        if case == "R3-split":
            assert asking(t, f"SET {key}2 next") == "OK"
            reject("open-split")
            assert call(x, "GET", key) == "value"
            assert asking(t, "GET "+key+"2") == "next"
            return
        else:
            event = {"R3-before": (t, b"Importing slot 11001"),
                     "R3-after": (t+4, b"Assigning slot 11001"),
                     "R3-node": (t, b"Assigning slot 11001")}[case]
            rc, _ = action(cut=event)
            assert rc == -signal.SIGKILL
            assert cluster(x, "COUNTKEYSINSLOT", k) == ("1" if case == "R3-before" else "0")
    retry()
    absence()
    if case in ("R3-before", "R3-after", "R3-node"):
        assert call(t, "-c", "GET", key) == "value"

def refusal():
    if case == "R4-busy":
        assert call(x, "SET", key, "original") == "OK"
        pair()
        assert asking(t, f"SET {key} other") == "OK"
        reject("open-split")
        assert call(x, "GET", key) == "original"
        assert asking(t, "GET "+key) == "other"
        # An unequal split must also stop before any topology write.
        assert asking(t, f"DEL {key}") == "1"
        assert asking(t, f"SET {key}2 other") == "OK"
        assert asking(t, f"SET {key}3 third") == "OK"
        reject("open-split")
        assert call(x, "GET", key) == "original"
        assert asking(t, "GET "+key+"2") == "other"
        assert asking(t, "GET "+key+"3") == "third"
    elif case == "R4-third":
        pair()
        setslot(1, "IMPORTING", ids[x])
        assert asking(1, f"SET {key} third") == "OK"
        setslot(1, "STABLE")
        reject("open-unknown")
    elif case == "R4-multiple":
        pair()
        setslot(t, "IMPORTING", ids[x], slot=k+1)
        reject("open-unknown")
    elif case == "R4-unknown":
        setslot(x, "MIGRATING", ids[t])
        env["ALL_SHARDS_POD_FQDN_MAP"] = env["ALL_SHARDS_POD_FQDN_MAP"].replace(pods[t], "missing.test")
        reject("open-unknown")
    elif case == "R4-view":
        pair()
        cluster(1, "BUMPEPOCH")
        setslot(2, "NODE", ids[1])
        reject("open-view")
    elif case == "R4-unhealthy":
        pair()
        before = writes()
        servers[x].send_signal(signal.SIGSTOP)
        try:
            wait(lambda: any(r[0] == ids[x] and "fail" in r[2] for r in nodes(t)))
            rc, out = action()
            assert rc and ("phase=open-view " in out or "phase=discovery " in out), out
        finally:
            servers[x].send_signal(signal.SIGCONT)
        assert before == writes()

def expand():
    env["ALL_SHARDS_COMPONENT_SHORT_NAMES"] += ",e:e"
    env["ALL_SHARDS_POD_FQDN_MAP"] += ";e=e-0.headless.test,e-1.headless.test"
    # d-1 and both members of the next queued shard are not joined.
    rc, out = action("post_provision", budget=0)
    assert rc and "retry_safe=yes" in out, out
    wait(lambda: all(len(nodes(i)) == 7 and "cluster_state:ok" in cluster(i,"INFO") for i in range(7)))
    rc, _ = action("post_provision", cut=(x, b"Importing slot"))
    assert rc == -signal.SIGKILL and "[" in cluster(x, "NODES")
    attempts = retry("post_provision", timeout=15, budget=10)
    assert all("phase=open-view" not in msg and "phase=open-confirm" not in msg for _, msg in attempts), attempts
    assert [slots(i) for i in range(4)] == [4096]*4
    assert myself(x+4)[3] == ids[x]
    assert all("[" not in cluster(i, "NODES") for i in range(8))

def pipeline(i, commands):
    replies = call(i, "-c", data=commands).splitlines()
    return [line for line in replies if not line.startswith("-> Redirected to slot [")]

def run(root):
    start(root, 3 if case == "R3prime-R7" else 4)
    if case == "R3prime-R7":
        expand()
        return
    if case.startswith("R3-"):
        interrupted()
        return
    if case.startswith("R4-"):
        refusal()
        return
    if case == "R1":
        setslot(t, "IMPORTING", ids[x])
        ack_timeout(x, "MIGRATING", ids[t])
        wait(lambda: f"[{k}->-{ids[t]}]" in myself(x+4))
        assert not myself(x)[-1].startswith("[")
        # Recreate the one-sided warning with no importing on T.
        setslot(t, "STABLE")
        assert all("[" not in cluster(i, "NODES") for i in range(7))
        concurrent_drain()
    elif case == "R2":
        attempts = retry(timeout=9, budget=6)
        assert any("phase=progress " in msg for _, msg in attempts), attempts
    elif case == "R5-R6":
        keys = [key]+[f"item-{i}" for i in range(1000)]
        assert int(cluster(x, "KEYSLOT", key)) == k
        values = [str(i+42) for i in range(len(keys))]
        commands = "".join(f"SET {name} {v}\n" for name,v in zip(keys,values))
        assert pipeline(x, commands) == ["OK"]*len(keys)
        assert sum(int(call(i,"DBSIZE")) for i in range(4)) == len(keys)
        pair()
        retry()
        assert pipeline(t, "".join(f"GET {n}\n" for n in keys)) == values
        assert sum(int(call(i,"DBSIZE")) for i in range(3)) == len(keys)
        before = writes()
        assert action() == (0, "")
        assert writes() == before
    absence()

with tempfile.TemporaryDirectory() as tmp:
    try:
        run(Path(tmp))
    finally:
        for p in servers:
            p.kill()
        for p in servers:
            p.wait()
PY
  }

  It "R1 clears an isolated replica marker and drains the departing shard"
    When call engine_case R1
    The status should be success
    The output should eq ""
  End

  It "R2 drains 4096 slots within the shortened agent retry budget"
    When call engine_case R2
    The status should be success
    The output should eq ""
  End

  Context "interrupted migrations and unsafe evidence"
    Parameters
      R3-ack
      R3-before
      R3-after
      R3-node
      R3-source
      R3-target
      R3-stable
      R3-purge
      R3-split
      R3-empty
      R3-ask-before
      R3-ask-after
      R3-expire
      R3prime-R7
      R4-busy
      R4-third
      R4-multiple
      R4-unknown
      R4-view
      R4-unhealthy
      R5-R6
    End
    It "verifies $1"
      When call engine_case "$1"
      The status should be success
      The output should eq ""
    End
  End
End
