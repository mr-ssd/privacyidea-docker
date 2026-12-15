#!/usr/bin/env bash
# Exercise loaded audit destination selection in the running web role.
set -euo pipefail
image=${IMAGE:-privacyidea:test}
prefix="web-audit-${RANDOM}-$$"
volume="$prefix-data"
web="$prefix-web"
scratch=$(mktemp -d)
dk() { timeout 90 docker "$@"; }
cleanup() {
    dk rm -f "$web" "$prefix-peer" "$prefix-db" "$prefix-lock" >/dev/null 2>&1 || :
    dk volume rm "$volume" >/dev/null 2>&1 || :
    rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
fail() { echo "FAIL ($scenario): $*" >&2; exit 1; }
start_web() {
    dk run -d --name "$web" -v "$volume:/data/privacyidea" \
        -e PI_SECRET_KEY=web-audit-test -e PI_PEPPER=web-audit-test \
        -e GUNICORN_WEB_CONCURRENCY=1 "$@" "$image" >/dev/null
    for ((i=0;i<120;i++)); do
        if dk exec "$web" curl -kfsS "${probe_url:-http://localhost:8080/healthz/readyz}" >/dev/null 2>&1; then
            return
        fi
        sleep 1
    done
    fail "web readiness deadline expired"
}
stop_web() {
    dk stop -t 30 "$web" >/dev/null
    dk rm "$web" >/dev/null
}
scenario=preflight
dk image inspect "$image" >/dev/null 2>&1 || fail "build with make build IMAGE=privacyidea IMAGE_TAG=test"
scenario=bootstrap
dk volume create "$volume" >/dev/null
start_web -e PI_CRON_AUDIT_ROTATE=false
dk cp "$web:/opt/templates/pi-config.template" "$scratch/override"
printf '%s\n' 'PI_AUDIT_SQL_URI = "sqlite:////data/privacyidea/destination.db"' \
    'PI_AUDIT_SQL_OPTIONS = {"connect_args": {"timeout": 10}}' >> "$scratch/override"
chmod 755 "$scratch"
chmod 644 "$scratch/override"
stop_web
fixture() {
    dk run --rm -i --name "$prefix-db" -v "$volume:/data/privacyidea" --entrypoint /opt/privacyidea/bin/python "$image" - "$@" <<'PY'
from pathlib import Path
import sqlite3
import sys

root = Path("/data/privacyidea")
with sqlite3.connect(root / "privacyidea.db") as main, sqlite3.connect(root / "destination.db") as destination:
    if sys.argv[1] == "seed":
        main.backup(destination)
        for db, count in [(main, 12), (destination, int(sys.argv[2]) if len(sys.argv) > 2 else 8)]:
            db.execute("DELETE FROM pidea_audit")
            db.executemany("INSERT INTO pidea_audit(date, action, success) VALUES (CURRENT_TIMESTAMP, ?, 1)",
                           [("rotation-fixture",)] * count)
    else:
        print(*(db.execute("SELECT count(*) FROM pidea_audit").fetchone()[0] for db in (main, destination)))
PY
}
scenario=retention
fixture seed
dk run --rm -i -v "$volume:/data/privacyidea" --entrypoint /opt/privacyidea/bin/python "$image" - <<'PYTEST'
import contextlib
import datetime
import io
import os
from pathlib import Path
import sqlite3
from types import SimpleNamespace
from unittest.mock import patch

import audit_rotation as r
from flask import Flask
from privacyidea.lib.auditmodules import containeraudit, sqlaudit

root = Path("/data/privacyidea")
uri = "sqlite:////data/privacyidea/destination.db"
config = {"PI_AUDIT_MODULE": r.SQL, "SQLALCHEMY_DATABASE_URI": uri}
def attempt(settings, args, expectation):
    data = r.payload(settings, args)
    fd = r.lock()
    try:
        owner = r.Rotation(SimpleNamespace(alive=True), data, 1, 0, fd)
        log = io.StringIO()
        with contextlib.redirect_stdout(log):
            owner.run()
        assert expectation in log.getvalue(), log.getvalue()
        return log.getvalue()
    finally:
        os.close(fd)

db = sqlite3.connect(root / "destination.db")
def total():
    return db.execute("select count(*) from pidea_audit").fetchone()[0]
assert total() == 8
for high in ("50000","8"):
    assert "rows_deleted=0" in attempt(config, ["-hw",high,"-lw","2"], "outcome=nothing-to-rotate")
    assert total() == 8
db.execute("update pidea_audit set date='2000-01-01' where id in (select id from pidea_audit limit 3)")
db.commit()
assert "rows_deleted=3" in attempt(config, ["--age","1","--chunksize","1"], "outcome=ok")
assert total() == 5
empty = root / "empty.db"
sqlite3.connect(empty).close()
attempt(dict(config, PI_AUDIT_SQL_URI=f"sqlite:///{empty}"), ["--age","1"], "audit schema missing")
with sqlite3.connect(empty) as empty_db:
    assert not empty_db.execute("select name from sqlite_master").fetchall()
attempt(dict(config,PI_AUDIT_SQL_URI="mysql+pymysql://fixture:marker@127.0.0.1:1/unavailable"),
        ["--age","1"], "database unavailable")
with patch.dict(os.environ, PI_CRON_TASK_TIMEOUT="3"):
    db.execute("begin exclusive")
    try:
        result = attempt(dict(config,PI_AUDIT_SQL_OPTIONS={"connect_args":{"timeout":60}}),
                         ["--age","1"], "outcome=timeout rc=-9")
        assert "warning: task=audit exceeded timeout=3s" in result
    finally:
        db.rollback()
# Check real constructor behavior using the image template and the operator's
# raw input. Only envsubst's database URI placeholder needs expansion here.
template = Path("/opt/templates/pi-config.template").read_text().replace("$SQLALCHEMY_DATABASE_URI", uri)
logger = "privacyidea.lib.auditmodules.loggeraudit"
for module,reader,raw,flag,allowed,error in [
    (r.SQL,None,None,False,True,None), (r.CONTAINER,r.SQL,r.SQL,True,True,None),
    (r.CONTAINER,r.SQL,r.SQL+",",False,False,None), (r.CONTAINER,r.SQL,logger,True,False,None),
    (r.CONTAINER,None,r.SQL,True,True,AttributeError), (r.CONTAINER,r.SQL,None,False,False,TypeError),
    (r.CONTAINER,None,None,False,False,TypeError), (r.CONTAINER,r.SQL,"bad-name",False,False,ModuleNotFoundError),
]:
    env = {"PI_SECRET_KEY":"fixture","PI_PEPPER":"fixture","PI_AUDIT_MODULE":module,"PI_AUDIT_NO_SIGN":"true"}
    if reader is not None: env["PI_AUDIT_CONTAINER_READ"]=reader
    if raw is not None: env["PI_AUDIT_CONTAINER_WRITE"]=raw
    namespace = {}
    with patch.dict(os.environ,env,clear=True):
        exec(compile(template,"pi.cfg","exec"),namespace)
    app = Flask(__name__)
    app.config.update({k:v for k,v in namespace.items() if k.isupper()})
    assert app.config["PI_AUDIT_CONTAINER_WRITE_INPUT_VALID"] is flag
    assert r.accepts_writer(app.config) is allowed
    with app.app_context():
        try:
            (sqlaudit if module == r.SQL else containeraudit).Audit(app.config)
        except Exception as exc:
            assert type(exc) is error, type(exc)
        else:
            assert error is None
print("PASS (thresholds, age, non-creating inspection, unavailable and blocked databases, real writer construction)")
PYTEST

for scenario in loaded-override environment-only; do
    fixture seed
    args=(-e PI_CRON_AUDIT_INTERVAL=1m -e PI_CRON_AUDIT_HIGHWATERMARK=5 -e PI_CRON_AUDIT_LOWWATERMARK=2)
    if [[ $scenario == loaded-override ]]; then
        args+=(-v "$scratch/override:/opt/templates/pi-config.template:ro")
        expected="12 2"
        deleted=6
    else
        args+=(-e PI_AUDIT_SQL_URI=sqlite:////data/privacyidea/destination.db)
        expected="2 8"
        deleted=10
    fi
    start_web "${args[@]}"
    for ((i=0;i<100;i++)); do
        if dk logs "$web" > "$scratch/web.log" 2>&1 &&
            grep -Eq "^\[pi-cron\] task=audit outcome=ok rc=0 duration_ms=[0-9]+ rows_deleted=$deleted$" "$scratch/web.log"; then
            break
        fi
        sleep 1
    done
    (( i < 100 )) || fail "missing audit result with rows_deleted=$deleted"
    actual=$(fixture count)
    [[ $actual == "$expected" ]] || fail "expected main/destination counts $expected, got $actual"
    echo "PASS ($scenario): main/destination $actual, deleted $deleted"
    stop_web
done

scenario=trailing-comma
fixture seed
sql=privacyidea.lib.auditmodules.sqlaudit
start_web -e PI_AUDIT_MODULE=privacyidea.lib.auditmodules.containeraudit \
    -e PI_AUDIT_CONTAINER_READ="$sql" -e PI_AUDIT_CONTAINER_WRITE="$sql," \
    -e PI_CRON_AUDIT_INTERVAL=1m -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
cat > "$scratch/expected.log" <<'LOG'
[pi-cron] start timezone=UTC audit=disabled
[pi-cron] task=audit outcome=nothing-to-rotate rc=na duration_ms=0 rows_deleted=0
LOG
cmp -s "$scratch/rotation.log" "$scratch/expected.log" || fail "unexpected refusal or line order"
dk exec "$web" curl -sS -o /dev/null -X POST -d 'username=rotation-probe&password=fixture' \
    http://localhost:8080/auth || fail "ordinary authentication request failed"
sleep 62
dk exec -i "$web" /opt/privacyidea/bin/python - <<'PY'
import sqlite3
db = sqlite3.connect("file:/data/privacyidea/privacyidea.db?mode=ro", uri=True)
assert db.execute("SELECT count(*) FROM pidea_audit WHERE action='rotation-fixture'").fetchone() == (12,)
assert db.execute("SELECT count(*) FROM pidea_audit WHERE action LIKE '%/auth%'").fetchone()[0] >= 1
PY
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
cmp -s "$scratch/rotation.log" "$scratch/expected.log" || fail "a refused rotation ran at the next slot"
stop_web
echo "PASS ($scenario): ordinary web write succeeded and 12 historical rows survived the slot"

scenario=configuration-and-locks
dk run --rm -i --entrypoint /opt/privacyidea/bin/python "$image" - <<'PY'
import contextlib
import fcntl
import io
import os
from pathlib import Path
import sqlite3
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

import audit_rotation as r
import gunicorn_conf as hooks
from sqlalchemy import create_engine
from sqlalchemy.engine import make_url

sql = r.SQL
def startup(config, env):
    worker = SimpleNamespace(pid=os.getpid(), alive=True, wsgi=SimpleNamespace(config=config))
    stream = io.StringIO()
    with patch.dict(os.environ, env, clear=True), contextlib.redirect_stdout(stream):
        hooks.post_worker_init(worker)
    return worker, stream.getvalue().splitlines()

with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp)
    db = path / "a%20b.db"
    alternate = path / "a b.db"
    for index, name in enumerate((db, alternate)):
        with sqlite3.connect(name) as conn:
            conn.execute("create table identity(n integer)")
            conn.execute("insert into identity values (?)", (index,))
    for uri, expected in [(f"sqlite:///{db}", 0), (f"sqlite:///file:{db}?uri=true", 1)]:
        ro, rw = r.destinations(uri, {})
        for target, mode in [(ro, "ro"), (rw, "rw")]:
            assert make_url(target).query["mode"] == mode
            engine = create_engine(target)
            with engine.connect() as conn:
                assert conn.exec_driver_sql("select n from identity").scalar() == expected
            engine.dispose()
    ro, rw = r.destinations(f"sqlite:///{alternate}", {})
    alternate.unlink()
    try:
        create_engine(rw).connect()
    except Exception:
        assert not alternate.exists()
    else:
        raise AssertionError("read-write open recreated the removed database")
    config = {"PI_AUDIT_MODULE": sql, "SQLALCHEMY_DATABASE_URI": f"sqlite:///{db}"}
    env = {"PI_DATA_DIR": tmp}
    for key, val in [("ROTATE",""), ("ROTATE","  "), ("ROTATE","maybe"), ("AGE",""), ("HIGHWATERMARK","abc"),
                     ("HIGHWATERMARK","25000"), ("CHUNKSIZE","0"), ("CHUNKSIZE","")]:
        worker, lines = startup(config, dict(env, **{"PI_CRON_AUDIT_"+key:val}))
        assert lines == ["[pi-cron] audit refused: invalid rotation arguments", "[pi-cron] "+r.DISABLED]
        assert not hasattr(worker, "audit_rotation")
    worker, lines = startup(config, dict(env, PI_CRON_AUDIT_ROTATE="false", PI_CRON_AUDIT_AGE="bad"))
    assert lines == ["[pi-cron] "+r.DISABLED]
    for key,val in [("PI_AUDIT_SQL_URI",""), ("PI_AUDIT_SQL_URI","sqlite:///relative"),
                    ("PI_AUDIT_SQL_URI","sqlite:///:memory:"), ("PI_AUDIT_SQL_URI",f"sqlite:///{alternate}"),
                    ("PI_AUDIT_SQL_OPTIONS",None), ("PI_AUDIT_SQL_OPTIONS",["bad"]),
                    ("PI_AUDIT_SQL_OPTIONS",{"connect_args":{"timeout":(2,)}}),
                    ("PI_AUDIT_SQL_OPTIONS",{"connect_args":{"uri":False}})]:
        worker,lines = startup(dict(config, **{key:val}), env)
        assert lines == ["[pi-cron] audit refused: unsafe destination or engine options", "[pi-cron] "+r.DISABLED]
    for writers,flag,eligible in [([sql],True,True), ([sql],1,False), ([sql],"true",False),
                                  (sql,True,False), ((sql,),True,False), ([sql,0],True,False),
                                  ([sql," "],True,False), ([],True,False), ([sql,"bad-name"],True,False)]:
        for reader in (None,sql,"other"):
            assert r.accepts_writer(dict(config,PI_AUDIT_MODULE=r.CONTAINER, PI_AUDIT_CONTAINER_READ=reader,
                                        PI_AUDIT_CONTAINER_WRITE=writers, PI_AUDIT_CONTAINER_WRITE_INPUT_VALID=flag)) == eligible
    for module, writers in [("privacyidea.lib.auditmodules.loggeraudit",None),
                            (r.CONTAINER,["privacyidea.lib.auditmodules.loggeraudit"]),
                            (r.CONTAINER,[]), (r.CONTAINER,None)]:
        worker,lines = startup(dict(config,PI_AUDIT_MODULE=module,PI_AUDIT_CONTAINER_WRITE=writers,
                                    PI_AUDIT_CONTAINER_WRITE_INPUT_VALID=True),env)
        assert not hasattr(worker,"audit_rotation")
        assert lines == ["[pi-cron] "+r.DISABLED,
                         "[pi-cron] task=audit outcome=nothing-to-rotate rc=na duration_ms=0 rows_deleted=0"]
    for settings, text, warning in [
        ({"PI_CRON_AUDIT_HOUR":"0"},"daily@00:00Z",None),
        ({"PI_CRON_AUDIT_HOUR":"99"},"daily@02:00Z","invalid PI_CRON_AUDIT_HOUR; using 2"),
        ({"PI_CRON_AUDIT_INTERVAL":"","PI_CRON_AUDIT_HOUR":"7"},"daily@02:00Z","invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z"),
        ({"PI_CRON_AUDIT_INTERVAL":"6h","PI_CRON_AUDIT_HOUR":"7"},"every:360m","PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR"),
    ]:
        worker,lines = startup(config,dict(env,**settings))
        expected = ["[pi-cron] warning: "+warning] if warning else []
        assert lines == expected + ["[pi-cron] start timezone=UTC audit=enabled/"+text]
        hooks.worker_exit(None,worker)
    lock = path / ".pi_audit_rotation.lock"
    lock.unlink()
    for kind in ("fifo","symlink","mode","nonempty"):
        if kind == "fifo":
            os.mkfifo(lock,0o600)
        elif kind == "symlink":
            lock.symlink_to(db)
        else:
            lock.touch(mode=0o600)
            if kind == "mode":
                lock.chmod(0o644)
            else:
                lock.write_text("occupied")
        inode = lock.lstat().st_ino
        worker,lines = startup(config,env)
        assert lines == ["[pi-cron] audit refused: cannot lock rotation","[pi-cron] "+r.DISABLED]
        assert inode == lock.lstat().st_ino
        lock.unlink()
    with patch("threading.Thread.start",side_effect=RuntimeError("fixture")):
        worker,lines = startup(config,env)
        assert not hasattr(worker,"audit_rotation")
        assert lines == ["[pi-cron] audit refused: scheduler start failed","[pi-cron] "+r.DISABLED]
    owner,lines = startup(config,env)
    assert lines == ["[pi-cron] start timezone=UTC audit=enabled/daily@02:00Z"]
    foreign = SimpleNamespace(pid=0, audit_rotation=owner.audit_rotation)
    hooks.worker_exit(None,foreign)
    loser,lines = startup(config,env)
    assert lines == ["[pi-cron] audit refused: another worker holds rotation","[pi-cron] "+r.DISABLED]
    hooks.worker_exit(None,owner)
    with lock.open() as stream:
        fcntl.flock(stream,fcntl.LOCK_EX | fcntl.LOCK_NB)
    assert not hasattr(loser,"audit_rotation")
print("PASS (configuration, SQLite identity and lock validation)")
PY

# Each lifecycle case uses its own web start and the loaded destination.
# A count strictly between the seed and low watermark proves a committed batch.
wait_partial() {
    local limit=${1:-4000}
    for ((i=0;i<120;i++)); do
        count=$(dk exec "$web" /opt/privacyidea/bin/python -c \
          'import sqlite3; print(sqlite3.connect("file:/data/privacyidea/destination.db?mode=ro", uri=True).execute("select count(*) from pidea_audit").fetchone()[0])')
        if ((count > 10 && count < limit)); then return; fi
        sleep 0.2
    done
    fail "rotation did not commit a partial batch"
}

wait_line() {
    local needle=$1 seconds=$2
    for ((n=0;n<seconds;n++)); do
        dk logs "$web" > "$scratch/web.log" 2>&1
        if grep -Eq "$needle" "$scratch/web.log"; then return; fi
        sleep 1
    done
    fail "missing expected rotation event: $needle"
}

scenario=worker-ownership
fixture seed
start_web -e GUNICORN_WEB_CONCURRENCY=2 -e PI_CRON_AUDIT_INTERVAL=1m \
    -e PI_AUDIT_MODULE=privacyidea.lib.auditmodules.containeraudit \
    -e PI_AUDIT_CONTAINER_READ="$sql" -e PI_AUDIT_CONTAINER_WRITE="$sql" \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
wait_line 'audit refused: another worker holds rotation' 20
dk run -d --name "$prefix-peer" -v "$volume:/data/privacyidea" \
    -e PI_SECRET_KEY=web-audit-test -e PI_PEPPER=web-audit-test -e GUNICORN_WEB_CONCURRENCY=1 \
    -e PI_CRON_AUDIT_INTERVAL=1m "$image" >/dev/null
wait_line 'task=audit outcome=ok rc=0 .*rows_deleted=7$' 100
[[ $(fixture count) == '5 8' ]] || fail "expected seven main database deletions"
dk logs "$prefix-peer" > "$scratch/peer.log" 2>&1
grep -q 'audit refused: another worker holds rotation' "$scratch/peer.log" || fail "peer did not refuse"
! grep -q 'task=audit outcome=' "$scratch/peer.log" || fail "peer ran a rotation"
dk exec "$prefix-peer" curl -fsS http://localhost:8080/healthz/readyz >/dev/null || fail "peer unavailable"
dk exec -i "$web" /opt/privacyidea/bin/python - <<'PYOWNER'
import os
from pathlib import Path
import signal
holders = []
for proc in Path("/proc").glob("[0-9]*"):
    try:
        if any(os.readlink(fd) == "/data/privacyidea/.pi_audit_rotation.lock" for fd in (proc/"fd").iterdir()):
            holders.append(int(proc.name))
    except (PermissionError, FileNotFoundError):
        continue
assert len(holders) == 1
os.kill(holders[0],signal.SIGTERM)
PYOWNER
for ((i=0;i<30;i++)); do
    dk logs "$web" > "$scratch/web.log" 2>&1
    if [[ $(grep -c 'audit=enabled/every:1m' "$scratch/web.log") == 2 ]]; then break; fi
    sleep 1
done
((i < 30)) || fail "replacement did not acquire the lock after clean worker exit"
dk rm -f "$prefix-peer" >/dev/null
stop_web
echo "PASS ($scenario): one owner across workers and replicas, clean takeover"

for scenario in drain docker-grace gunicorn-grace kill-child timeout kill-owner; do
    seed=4000
    high=3990
    task_timeout=120
    graceful=90
    case "$scenario" in
        gunicorn-grace) graceful=2; seed=6000 ;;
        kill-child) high=3000 ;;
        timeout) seed=8000; high=7900; task_timeout=3 ;;
        kill-owner) seed=10000; task_timeout=5 ;;
    esac
    fixture seed "$seed"
    start_web -v "$scratch/override:/opt/templates/pi-config.template:ro" \
        -e GUNICORN_GRACEFUL_TIMEOUT="$graceful" -e PI_CRON_TASK_TIMEOUT="$task_timeout" \
        -e PI_CRON_AUDIT_INTERVAL=1m -e PI_CRON_AUDIT_HIGHWATERMARK="$high" \
        -e PI_CRON_AUDIT_LOWWATERMARK=10 -e PI_CRON_AUDIT_CHUNKSIZE=1
    wait_line 'audit=enabled/every:1m' 15
    # The first occurrence is due a full minute after the owner starts.
    sleep 45
    if [[ $scenario == kill-child || $scenario == kill-owner ]]; then
        # Detect the first committed batch and signal the target process in one
        # container exec, so a fast rotation cannot finish in between.
        dk exec -i "$web" /opt/privacyidea/bin/python - "$scenario" "$seed" <<'PYWAITKILL'
import os
from pathlib import Path
import signal
import sqlite3
import sys
import time

lock = "/data/privacyidea/.pi_audit_rotation.lock"
scenario, seed = sys.argv[1], int(sys.argv[2])
db = sqlite3.connect("file:/data/privacyidea/destination.db?mode=ro", uri=True)
deadline = time.monotonic() + 30
while True:
    try:
        count = db.execute("select count(*) from pidea_audit").fetchone()[0]
    except sqlite3.OperationalError:
        count = seed
    if 10 < count < seed:
        break
    if time.monotonic() >= deadline:
        raise AssertionError("rotation did not commit a partial batch")
    time.sleep(0.05)
holders = []
for proc in Path("/proc").glob("[0-9]*"):
    try:
        if not any(os.readlink(fd) == lock for fd in (proc / "fd").iterdir()):
            continue
        argv = (proc / "cmdline").read_bytes().split(b"\0")
        env = (proc / "environ").read_bytes()
        child = b"/opt/privacyidea/audit_rotation.py" in argv
        if child:
            assert b"web-audit-test" not in env and all(b"web-audit-test" not in arg for arg in argv)
        holders.append((int(proc.name), child))
    except (PermissionError, FileNotFoundError, ProcessLookupError):
        continue
assert sorted(role for _, role in holders) == [False, True], holders
target_child = scenario == "kill-child"
os.kill(next(pid for pid, role in holders if role == target_child), signal.SIGKILL)
PYWAITKILL
    else
        wait_partial "$seed"
    fi
    if [[ $scenario == drain || $scenario == *-grace ]]; then
        grace=120
        [[ $scenario != docker-grace ]] || grace=1
        timeout 135 docker stop -t "$grace" "$web" >/dev/null
        code=$(dk inspect -f '{{.State.ExitCode}}' "$web")
        expected=0
        [[ $scenario != docker-grace ]] || expected=137
        [[ $code == "$expected" ]] || fail "expected container exit $expected, observed $code"
        wait_line 'stopping: task=audit unfinished' 3
        if [[ $scenario == drain ]]; then
            wait_line 'task=audit outcome=ok rc=0 .*rows_deleted=3990$' 3
            [[ $(fixture count) == '12 10' ]] || fail "drained rotation left unexpected counts"
        else
            ! grep -q 'task=audit outcome=' "$scratch/web.log" || fail "forced stop reported completion"
        fi
    else
        case "$scenario" in
            kill-child)
                wait_line 'task=audit outcome=failed rc=-9 .*rows_deleted=unknown$' 10
                ;;
            timeout)
                wait_line 'warning: task=audit exceeded timeout=3s' 15
                wait_line 'task=audit outcome=timeout rc=-9 .*rows_deleted=unknown$' 10
                ;;
            kill-owner)
                wait_line 'audit refused: another worker holds rotation' 15
                sleep 12
                before=$(fixture count)
                sleep 2
                [[ $(fixture count) == "$before" ]] || fail "orphan kept deleting beyond the deadline"
                dk exec "$web" /opt/privacyidea/bin/python -c 'import fcntl; f=open("/data/privacyidea/.pi_audit_rotation.lock"); fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)'
                ;;
        esac
        if [[ $scenario == kill-child || $scenario == timeout ]]; then
            read -r _ remaining <<< "$(fixture count)"
            expected_count=0
            next_outcome=nothing-to-rotate
            if (( remaining > high )); then
                expected_count=$((remaining - 10))
                next_outcome=ok
            fi
            sleep 3
            dk logs "$web" > "$scratch/web.log" 2>&1
            [[ $(grep -c 'task=audit outcome=' "$scratch/web.log") == 1 ]] || fail "early retry"
            wait_line "task=audit outcome=$next_outcome rc=0 .*rows_deleted=$expected_count$" 180
        fi
        dk exec "$web" curl -fsS http://localhost:8080/healthz/readyz >/dev/null || fail "web lost readiness"
        dk logs "$web" > "$scratch/web.log" 2>&1
        ! grep -Fq web-audit-test "$scratch/web.log" || fail "credential marker appeared in logs"
        stop_web
    fi
    dk rm -f "$web" >/dev/null 2>&1 || :
    echo "PASS ($scenario)"
done


scenario=tls
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 1 -subj /CN=localhost \
    -keyout "$scratch/server.key" -out "$scratch/server.crt" >/dev/null 2>&1
chmod 644 "$scratch/server.key"
probe_url=https://localhost:8443/healthz/readyz
start_web -v "$scratch/server.key:/etc/privacyidea/server.key:ro" \
    -v "$scratch/server.crt:/etc/privacyidea/server.crt:ro" -e PI_CRON_AUDIT_HOUR=0
wait_line 'audit=enabled/daily@00:00Z' 15
stop_web
unset probe_url

scenario=failed-web-gate
status=0
dk run --name "$web" -v "$volume:/data/privacyidea" -e PI_SECRET_KEY= -e PI_PEPPER=fixture "$image" >"$scratch/gate.log" 2>&1 || status=$?
[[ $status != 0 && $status != 124 ]] || fail "expected the web configuration gate to refuse startup"
! grep -q '^\[pi-cron\]' "$scratch/gate.log" || fail "rotation started before web gate completion"
dk rm "$web" >/dev/null

scenario=readonly-lock
# Create a wrong-owner lock, then explicitly provision it as an operator.
# Each probe sees the same inode through a read-only mount.
for owner in 0 65534; do
    dk run --rm --user 0 --name "$prefix-lock" -v "$volume:/data/privacyidea" \
        --entrypoint /bin/sh "$image" -c 'touch /data/privacyidea/.pi_audit_rotation.lock &&
            chmod 600 /data/privacyidea/.pi_audit_rotation.lock &&
            chown "$1" /data/privacyidea/.pi_audit_rotation.lock' sh "$owner"
    dk run --rm -i --name "$prefix-lock" -v "$volume:/data/privacyidea:ro" \
        --entrypoint /opt/privacyidea/bin/python "$image" - "$owner" <<'PYLOCK'
import os
import sys
import audit_rotation as r
if sys.argv[1] == "0":
    try:
        r.lock()
    except (OSError, ValueError):
        pass
    else:
        raise AssertionError("wrong-owner lock accepted")
else:
    os.close(r.lock())
PYLOCK
done
echo "PASS (TLS, failed web gate and read-only provisioned lock)"

scenario=cleanup
cleanup
[[ -z $(dk ps -aq --filter "name=^$prefix") ]] || fail "a test container survived cleanup"
[[ -z $(dk volume ls -q --filter "name=^$prefix") ]] || fail "a test volume survived cleanup"
trap - EXIT
