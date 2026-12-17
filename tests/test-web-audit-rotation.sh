#!/usr/bin/env bash
# Exercise loaded audit destination selection in the running web role.
set -euo pipefail
image=${IMAGE:-privacyidea:test}
mariadb_image=${MARIADB_IMAGE:-mariadb:10.11}
prefix="web-audit-${RANDOM}-$$"
network="$prefix-net"
volume="$prefix-data"
volume_mariadb="$prefix-mariadb-data"
volume_mariadb_override="$prefix-mariadb-override-data"
web_volume="$volume"
web="$prefix-web"
db_name="$prefix-mariadb"
db_password="web-audit-db-pass"
db_root_password="web-audit-root-pass"
admin_password="web-audit-admin-pass"
scratch=$(mktemp -d)
chmod 755 "$scratch"
dk() { timeout 90 docker "$@"; }
cleanup() {
    dk rm -f "$web" "$prefix-peer" "$prefix-db" "$prefix-lock" "$prefix-lock-clear" "$db_name" >/dev/null 2>&1 || :
    dk volume rm "$volume" "$volume_mariadb" "$volume_mariadb_override" >/dev/null 2>&1 || :
    dk network rm "$network" >/dev/null 2>&1 || :
    rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
fail() { echo "FAIL ($scenario): $*" >&2; exit 1; }
start_web() {
    dk run -d --name "$web" --network "$network" -v "$web_volume:/data/privacyidea" \
        -e PYTHONPATH=/data/privacyidea -e ROTATION_LAUNCH_LOG="/data/privacyidea/.rotation-launch-${scenario}" \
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
if ! dk image inspect "$mariadb_image" >/dev/null 2>&1; then
    timeout 300 docker pull "$mariadb_image" >/dev/null 2>&1 || fail "cannot pull mariadb test image $mariadb_image"
fi
dk run --rm --entrypoint /bin/cat "$image" /opt/templates/pi-config.template > "$scratch/template.base"
chmod 644 "$scratch/template.base"
dk network create "$network" >/dev/null
write_sitecustomize() {
    local target_volume="$1"
    dk run --rm -i -v "$target_volume:/data/privacyidea" --entrypoint /bin/sh "$image" -c \
        'cat > /data/privacyidea/sitecustomize.py && chmod 644 /data/privacyidea/sitecustomize.py' <<'PY'
import os
import subprocess

_original = subprocess.Popen
_log = os.environ.get("ROTATION_LAUNCH_LOG")
if _log:
    class RecorderPopen(_original):
        def __init__(self, args, *positional, **keyword):
            try:
                parts = list(args) if isinstance(args, (list, tuple)) else [args]
                if any(str(part).endswith("/audit_rotation.py") for part in parts):
                    with open(_log, "a", encoding="utf-8") as handle:
                        handle.write("launch\n")
                    if _log.endswith("-loaded-override"):
                        print("[audit-test] rotation launch", flush=True)
            except Exception:
                pass
            super().__init__(args, *positional, **keyword)
    subprocess.Popen = RecorderPopen
PY
}
no_rotation_child() {
    dk exec "$web" /opt/privacyidea/bin/python -c \
        'import os, pathlib; target = b"/opt/privacyidea/audit_" + b"rotation.py"; assert not any(int(p.parent.name) != os.getpid() and target in p.read_bytes() for p in pathlib.Path("/proc").glob("[0-9]*/cmdline"))'
}
launch_count() {
    local path="/data/privacyidea/.rotation-launch-$1"
    dk exec "$web" sh -c "test -f '$path' && wc -l < '$path' || echo 0" | tr -d '[:space:]'
}
scenario=bootstrap
dk volume create "$volume" >/dev/null
write_sitecustomize "$volume"
start_web -e PI_CRON_AUDIT_ROTATE=false
dk cp "$web:/opt/templates/pi-config.template" "$scratch/override"
printf '%s\n' 'PI_AUDIT_SQL_URI = "sqlite:////data/privacyidea/destination-SYNTHETIC-URI-MARKER.db"' \
    'PI_AUDIT_SQL_OPTIONS = {"connect_args": {"timeout": 10, "check_same_thread": "SYNTHETIC-ENGINE-OPTION-MARKER"}}' >> "$scratch/override"
chmod 755 "$scratch"
chmod 644 "$scratch/override"
stop_web
fixture() {
    dk run --rm -i --name "$prefix-db" -v "$volume:/data/privacyidea" --entrypoint /opt/privacyidea/bin/python "$image" - "$@" <<'PY'
from pathlib import Path
import sqlite3
import sys

root = Path("/data/privacyidea")
with sqlite3.connect(root / "privacyidea.db") as main, sqlite3.connect(root / "destination-SYNTHETIC-URI-MARKER.db") as destination:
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
clear_rotation_lock() {
    dk run --rm --name "$prefix-lock-clear" -v "$volume:/data/privacyidea" \
        --entrypoint /bin/rm "$image" -f /data/privacyidea/.pi_audit_rotation.lock >/dev/null 2>&1 || :
}
mariadb_exec() {
    dk exec -e MYSQL_PWD="$db_root_password" "$db_name" mariadb -uroot -e "$1" >/dev/null 2>&1
}
mariadb_scalar() {
    dk exec -e MYSQL_PWD="$db_root_password" "$db_name" mariadb -N -uroot -e "$1" 2>/dev/null | tr -d '[:space:]'
}
seed_mariadb_audit() {
    local database="$1" count="${2:-12}" values="" i
    for ((i=1;i<=count;i++)); do values+="($i, NOW(), 'rotation-fixture', 1),"; done
    values=${values%,}
    mariadb_exec "DELETE FROM ${database}.pidea_audit; INSERT INTO ${database}.pidea_audit (id, date, action, success) VALUES ${values};"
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
uri = "sqlite:////data/privacyidea/destination-SYNTHETIC-URI-MARKER.db"
config = {"PI_AUDIT_MODULE": r.SQL, "SQLALCHEMY_DATABASE_URI": uri}
def attempt(settings, args, expectation):
    data = r.payload(settings, args)
    fd = r.lock()
    try:
        owner = r.Rotation(SimpleNamespace(alive=True), data, 60, 0, fd)
        log = io.StringIO()
        with contextlib.redirect_stdout(log):
            owner.run()
        assert expectation in log.getvalue(), log.getvalue()
        return log.getvalue()
    finally:
        os.close(fd)

db = sqlite3.connect(root / "destination-SYNTHETIC-URI-MARKER.db")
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
unreadable = root / "unreadable.db"
sqlite3.connect(unreadable).close()
os.chmod(unreadable, 0o000)
result = attempt(dict(config, PI_AUDIT_SQL_URI=f"sqlite:///{unreadable}"),
                 ["--age","1"], "audit refused: database unavailable")
assert "task=audit outcome=failed rc=na" in result, result
os.chmod(unreadable, 0o600)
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

first_audit_outcome_ok() {
    # The recorder and outcome share the worker's output stream. Stop at the
    # first outcome so a later slot cannot rescue or invalidate the first.
    awk -v deleted="$1" '
        /^\[audit-test\] rotation launch$/ { launches++ }
        /^\[pi-cron\] task=audit outcome=/ {
            passed = (launches == 1 &&
                      /^\[pi-cron\] task=audit outcome=ok rc=0 duration_ms=[0-9]+ rows_deleted=[0-9]+$/ &&
                      $NF == "rows_deleted=" deleted)
            exit
        }
        END { exit !passed }
    ' "$2"
}

for scenario in loaded-override environment-only; do
    fixture seed
    args=(-e PI_CRON_AUDIT_INTERVAL=5s -e PI_CRON_AUDIT_HIGHWATERMARK=5 -e PI_CRON_AUDIT_LOWWATERMARK=2)
    if [[ $scenario == loaded-override ]]; then
        args+=(-v "$scratch/override:/opt/templates/pi-config.template:ro")
        expected="12 2"
        deleted=6
    else
        args+=(-e PI_AUDIT_SQL_URI=sqlite:////data/privacyidea/destination-SYNTHETIC-URI-MARKER.db)
        expected="2 8"
        deleted=10
    fi
    outcome_pattern="^\[pi-cron\] task=audit outcome=ok rc=0 duration_ms=[0-9]+ rows_deleted=$deleted$"
    if [[ $scenario == loaded-override ]]; then
        outcome_pattern='^\[pi-cron\] task=audit outcome='
    fi
    start_web "${args[@]}"
    for ((i=0;i<100;i++)); do
        if dk logs "$web" > "$scratch/web.log" 2>&1 &&
            grep -Eq "$outcome_pattern" "$scratch/web.log"; then
            break
        fi
        sleep 1
    done
    (( i < 100 )) || fail "missing expected audit outcome"
    if [[ $scenario == loaded-override ]]; then
        first_audit_outcome_ok "$deleted" "$scratch/web.log" ||
            fail "expected one launch and a successful first outcome with rows_deleted=$deleted"
    fi
    actual=$(fixture count)
    [[ $actual == "$expected" ]] || fail "expected main/destination counts $expected, got $actual"
    echo "PASS ($scenario): main/destination $actual, deleted $deleted"
    stop_web
done

scenario=trailing-comma
fixture seed
sql=privacyidea.lib.auditmodules.sqlaudit
unique_user="rotation-probe-${prefix}"
start_web -e PI_AUDIT_MODULE=privacyidea.lib.auditmodules.containeraudit \
    -e PI_AUDIT_CONTAINER_READ="$sql" -e PI_AUDIT_CONTAINER_WRITE="$sql," \
    -e PI_CRON_AUDIT_INTERVAL=5s -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
no_rotation_child
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
cat > "$scratch/expected.log" <<'LOG'
[pi-cron] start timezone=UTC audit=disabled
[pi-cron] task=audit outcome=nothing-to-rotate rc=na duration_ms=0 rows_deleted=0
LOG
cmp -s "$scratch/rotation.log" "$scratch/expected.log" || fail "unexpected refusal or line order"
before=$(dk exec "$web" /opt/privacyidea/bin/python -c \
    'import sqlite3; print(",".join(str(r[0]) for r in sqlite3.connect("file:/data/privacyidea/privacyidea.db?mode=ro", uri=True).execute("SELECT id FROM pidea_audit WHERE action LIKE ? ORDER BY id", ("%/auth%",))))')
dk exec -e PRIVACYIDEA_CONFIGFILE=/etc/privacyidea/pi.cfg "$web" \
    /opt/privacyidea/bin/pi-manage admin add "$unique_user" --password fixture >/dev/null \
    || fail "creating the unique probe administrator failed"
dk exec "$web" curl -sS -o /dev/null -X POST \
    -d "username=${unique_user}&password=fixture" http://localhost:8080/auth \
    || fail "ordinary authentication request failed"
dk exec -i "$web" /opt/privacyidea/bin/python - "$before" "$unique_user" <<'PY'
import sqlite3
import sys
before = {int(value) for value in sys.argv[1].split(",") if value}
unique_user = sys.argv[2]
db = sqlite3.connect("file:/data/privacyidea/privacyidea.db?mode=ro", uri=True)
rows = db.execute(
    "SELECT id, action, administrator, success FROM pidea_audit WHERE action LIKE ? ORDER BY id",
    ("%/auth%",),
).fetchall()
new = [row for row in rows if row[0] not in before]
assert len(new) == 1, new
assert new[0][1] == "POST /auth" and new[0][2] == unique_user and new[0][3] == 1, new
assert db.execute("SELECT count(*) FROM pidea_audit WHERE action='rotation-fixture'").fetchone() == (12,)
PY
sleep 8
no_rotation_child
dk exec -i "$web" /opt/privacyidea/bin/python - <<'PY'
import sqlite3
db = sqlite3.connect("file:/data/privacyidea/privacyidea.db?mode=ro", uri=True)
assert db.execute("SELECT count(*) FROM pidea_audit WHERE action='rotation-fixture'").fetchone() == (12,)
PY
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
cmp -s "$scratch/rotation.log" "$scratch/expected.log" || fail "a refused rotation ran at the next slot"
launches=$(launch_count "$scenario")
[[ $launches -eq 0 ]] || fail "rotation launch recorder recorded ${launches} attempt(s) during the refused slot"
stop_web
echo "PASS ($scenario): ordinary web write succeeded and 12 historical rows survived the slot"

scenario=mariadb-service
dk run -d --name "$db_name" --network "$network" --network-alias pi-db \
    -e MARIADB_DATABASE=privacyidea -e MARIADB_USER=privacyidea -e MARIADB_PASSWORD="$db_password" \
    -e MARIADB_ROOT_PASSWORD="$db_root_password" "$mariadb_image" >/dev/null
DB_READY=0
for ((i=0;i<90;i++)); do
    if dk exec -e MYSQL_PWD="$db_root_password" "$db_name" mariadb -uroot -N -e 'SELECT 1' >/dev/null 2>&1; then
        DB_READY=1
        break
    fi
    sleep 1
done
[ "$DB_READY" = 1 ] || fail "mariadb test service did not become ready"
mariadb_exec "CREATE DATABASE IF NOT EXISTS auditdb; GRANT ALL ON auditdb.* TO 'privacyidea'@'%'; FLUSH PRIVILEGES; CREATE TABLE IF NOT EXISTS auditdb.pidea_audit (id BIGINT PRIMARY KEY, date DATETIME NULL, action VARCHAR(200) NULL, success INT NULL);"
mariadb_exec "CREATE DATABASE IF NOT EXISTS probe_pri3; GRANT ALL ON probe_pri3.* TO 'privacyidea'@'%'; FLUSH PRIVILEGES;"
mariadb_args=(-e PI_DB_VENDOR=mariadb -e PI_DB_NAME=privacyidea -e PI_DB_HOST="$db_name" -e PI_DB_USER=privacyidea -e PI_DB_PASSWORD="$db_password" -e PI_ADMIN_USER=admin -e PI_ADMIN_PASSWORD="$admin_password")

scenario=mariadb-shipped-refusal
dk volume create "$volume_mariadb" >/dev/null
write_sitecustomize "$volume_mariadb"
web_volume="$volume_mariadb"
start_web "${mariadb_args[@]}" -e GUNICORN_WEB_CONCURRENCY=8
seed_mariadb_audit privacyidea 12
[[ $(mariadb_scalar "SELECT COUNT(*) FROM privacyidea.pidea_audit") == 12 ]] || fail "seeding MariaDB audit rows failed"
sleep 3
[[ $(mariadb_scalar "SELECT COUNT(*) FROM privacyidea.pidea_audit") == 12 ]] || fail "shipped MariaDB stack audit rows changed"
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
[[ $(grep -Fxc '[pi-cron] audit refused: unsafe destination or engine options' "$scratch/rotation.log") == 8 ]] || fail "shipped MariaDB stack did not emit 8 refusal lines"
[[ $(grep -Fxc '[pi-cron] start timezone=UTC audit=disabled' "$scratch/rotation.log") == 8 ]] || fail "shipped MariaDB stack did not emit 8 disabled lines"
[[ $(wc -l < "$scratch/rotation.log") -eq 16 ]] || fail "shipped MariaDB stack emitted extra audit lines"
awk -v a='[pi-cron] audit refused: unsafe destination or engine options' -v b='[pi-cron] start timezone=UTC audit=disabled' '($0 != a && $0 != b) {exit 1}' "$scratch/rotation.log" || fail "unexpected shipped MariaDB refusal line"
! grep -Fq 'audit=enabled' "$scratch/rotation.log" || fail "shipped MariaDB stack enabled rotation"
! grep -Fq 'task=audit outcome=' "$scratch/rotation.log" || fail "shipped MariaDB stack emitted a task line"
[[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/.pi_audit_rotation.lock && echo yes || echo no') == no ]] || fail "shipped MariaDB stack created a rotation lock"
[[ $(launch_count "$scenario") == 0 ]] || fail "shipped MariaDB stack launched a rotation child"
no_rotation_child
[[ $(dk exec "$web" curl -sS -o /dev/null -w '%{http_code}' http://localhost:8080/healthz/readyz) == 200 ]] || fail "shipped MariaDB stack lost HTTP readiness"
! grep -Fq "$db_password" "$scratch/web.log" || fail "shipped MariaDB stack logged a credential"
! grep -Fq "$admin_password" "$scratch/web.log" || fail "shipped MariaDB stack logged an admin credential"
stop_web
web_volume="$volume"
echo "PASS ($scenario): 8 workers emitted 8 refusal pairs, no lock/timer/child, rows unchanged"

scenario=mariadb-raw-env-refusal
web_volume="$volume_mariadb"
start_web "${mariadb_args[@]}" -e GUNICORN_WEB_CONCURRENCY=1 -e PI_AUDIT_SQL_URI="sqlite:////data/privacyidea/raw-env.db" -e PI_CRON_AUDIT_INTERVAL=5s -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
cat > "$scratch/expected.log" <<'LOG'
[pi-cron] audit refused: unsafe destination or engine options
[pi-cron] start timezone=UTC audit=disabled
LOG
cmp -s "$scratch/rotation.log" "$scratch/expected.log" || fail "raw-env SQLite URI changed the external MariaDB refusal pair"
[[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/raw-env.db && echo yes || echo no') == no ]] || fail "raw-env SQLite destination file was created"
[[ $(mariadb_scalar "SELECT COUNT(*) FROM privacyidea.pidea_audit") == 12 ]] || fail "raw-env refusal changed MariaDB audit rows"
[[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/.pi_audit_rotation.lock && echo yes || echo no') == no ]] || fail "raw-env refusal created a rotation lock"
[[ $(launch_count "$scenario") == 0 ]] || fail "raw-env refusal launched a rotation child"
[[ $(dk exec "$web" curl -sS -o /dev/null -w '%{http_code}' http://localhost:8080/healthz/readyz) == 200 ]] || fail "raw-env external refusal lost HTTP readiness"
stop_web
web_volume="$volume"
echo "PASS ($scenario): raw env alone on an external main DB refused, no file created, rows intact"

scenario=external-override-refusal
fixture seed
clear_rotation_lock
seed_mariadb_audit auditdb 12
cp "$scratch/template.base" "$scratch/override-mariadb-external"
printf 'PI_AUDIT_SQL_URI = "mariadb+pymysql://privacyidea:%s@%s:3306/auditdb"\n' "$db_password" "$db_name" >> "$scratch/override-mariadb-external"
chmod 644 "$scratch/override-mariadb-external"
start_web -e GUNICORN_WEB_CONCURRENCY=1 -v "$scratch/override-mariadb-external:/opt/templates/pi-config.template:ro" \
    -e PI_CRON_AUDIT_INTERVAL=5s -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
sleep 8
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
cat > "$scratch/expected-external-mariadb.log" <<'LOG'
[pi-cron] audit refused: unsafe destination or engine options
[pi-cron] start timezone=UTC audit=disabled
LOG
cmp -s "$scratch/rotation.log" "$scratch/expected-external-mariadb.log" || fail "distinct external override did not emit refusal pair only"
[[ $(fixture count) == '12 8' ]] || fail "distinct external override changed SQLite main/destination rows"
[[ $(mariadb_scalar "SELECT COUNT(*) FROM auditdb.pidea_audit") == 12 ]] || fail "distinct external override changed external audit rows"
[[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/.pi_audit_rotation.lock && echo yes || echo no') == no ]] || fail "distinct external override created a rotation lock"
[[ $(launch_count "$scenario") == 0 ]] || fail "distinct external override launched a rotation child"
no_rotation_child
[[ $(dk exec "$web" curl -sS -o /dev/null -w '%{http_code}' http://localhost:8080/healthz/readyz) == 200 ]] || fail "distinct external override lost HTTP readiness"
! grep -Fq "$db_password" "$scratch/web.log" || fail "distinct external override logged a credential"
stop_web
echo "PASS ($scenario): distinct external override refused, main and external rows unchanged"

scenario=mariadb-sqlite-override
dk volume create "$volume_mariadb_override" >/dev/null
write_sitecustomize "$volume_mariadb_override"
dk run --rm -i -v "$volume:/src:ro" -v "$volume_mariadb_override:/data/privacyidea" \
    --entrypoint /opt/privacyidea/bin/python "$image" - <<'PYSEED'
import shutil
import sqlite3
shutil.copy("/src/privacyidea.db", "/data/privacyidea/destination.db")
db = sqlite3.connect("/data/privacyidea/destination.db")
db.execute("delete from pidea_audit")
db.executemany("insert into pidea_audit(id, date, action, success) values (?, CURRENT_TIMESTAMP, ?, 1)",
               [(i, "rotation-fixture") for i in range(1, 13)])
db.commit()
PYSEED
cp "$scratch/template.base" "$scratch/override-sqlite"
printf 'PI_AUDIT_SQL_URI = "sqlite:////data/privacyidea/destination.db"\n' >> "$scratch/override-sqlite"
chmod 644 "$scratch/override-sqlite"
web_volume="$volume_mariadb_override"
start_web -e GUNICORN_WEB_CONCURRENCY=1 -e PI_DB_VENDOR=mariadb -e PI_DB_NAME=probe_pri3 \
    -e PI_DB_HOST="$db_name" -e PI_DB_USER=privacyidea -e PI_DB_PASSWORD="$db_password" \
    -e PI_ADMIN_USER=admin -e PI_ADMIN_PASSWORD="$admin_password" \
    -v "$scratch/override-sqlite:/opt/templates/pi-config.template:ro" \
    -e PI_CRON_AUDIT_INTERVAL=5s -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
for ((i=0;i<100;i++)); do
    dk logs "$web" > "$scratch/web.log" 2>&1
    if grep -Eq '^\[pi-cron\] task=audit outcome=ok rc=0 duration_ms=[0-9]+ rows_deleted=7$' "$scratch/web.log"; then break; fi
    sleep 1
done
(( i < 100 )) || fail "file-backed SQLite override with MariaDB main did not report rows_deleted=7"
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
[[ $(grep -Fxc '[pi-cron] start timezone=UTC audit=enabled/every:5s' "$scratch/rotation.log") == 1 ]] || fail "MariaDB main SQLite override did not emit one enabled start line"
[[ $(dk exec -i "$web" /opt/privacyidea/bin/python -c "import sqlite3;print(sqlite3.connect('/data/privacyidea/destination.db').execute('select count(*) from pidea_audit').fetchone()[0])") == 5 ]] || fail "SQLite destination did not fall 12 -> 5"
[[ $(mariadb_scalar "SELECT COUNT(*) FROM probe_pri3.pidea_audit") == 0 ]] || fail "MariaDB main audit table changed"
[[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/.pi_audit_rotation.lock && echo yes || echo no') == yes ]] || fail "accepted SQLite override did not take the rotation lock"
[[ $(dk exec "$web" curl -sS -o /dev/null -w '%{http_code}' http://localhost:8080/healthz/readyz) == 200 ]] || fail "accepted SQLite override lost HTTP readiness"
! grep -Fq "$db_password" "$scratch/web.log" || fail "SQLite override logged a credential"
stop_web
web_volume="$volume"
echo "PASS ($scenario): MariaDB main + SQLite override rotated 12 -> 5, main untouched"

scenario=sqlite-default-control
fixture seed
start_web -e GUNICORN_WEB_CONCURRENCY=1 -e PI_CRON_AUDIT_INTERVAL=5s \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
for ((i=0;i<100;i++)); do
    dk logs "$web" > "$scratch/web.log" 2>&1
    if grep -Eq '^\[pi-cron\] task=audit outcome=ok rc=0 duration_ms=[0-9]+ rows_deleted=7$' "$scratch/web.log"; then break; fi
    sleep 1
done
(( i < 100 )) || fail "SQLite default control did not report rows_deleted=7"
[[ $(fixture count) == '5 8' ]] || fail "SQLite default control did not take main 12 -> 5"
dk logs "$web" > "$scratch/web.log" 2>&1
grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
[[ $(grep -Fxc '[pi-cron] start timezone=UTC audit=enabled/every:5s' "$scratch/rotation.log") == 1 ]] || fail "SQLite default control did not emit one enabled start line"
[[ $(dk exec "$web" curl -sS -o /dev/null -w '%{http_code}' http://localhost:8080/healthz/readyz) == 200 ]] || fail "SQLite default control lost HTTP readiness"
stop_web
echo "PASS ($scenario): SQLite default control rotated 12 -> 5"

for case in missing relative memory closed-port invalid-rotate invalid-watermarks; do
    scenario="absence-$case"
    fixture seed
    clear_rotation_lock
    cp "$scratch/template.base" "$scratch/override-$case"
    expected_refusal='[pi-cron] audit refused: unsafe destination or engine options'
    args=(-e GUNICORN_WEB_CONCURRENCY=1 -e PI_CRON_AUDIT_INTERVAL=5s)
    case "$case" in
        missing)
            printf 'PI_AUDIT_SQL_URI = "sqlite:////data/privacyidea/missing.db"\n' >> "$scratch/override-$case"
            args+=(-v "$scratch/override-$case:/opt/templates/pi-config.template:ro")
            ;;
        relative)
            printf 'PI_AUDIT_SQL_URI = "sqlite:///relative.db"\n' >> "$scratch/override-$case"
            args+=(-v "$scratch/override-$case:/opt/templates/pi-config.template:ro")
            ;;
        memory)
            printf 'PI_AUDIT_SQL_URI = "sqlite:///:memory:"\n' >> "$scratch/override-$case"
            args+=(-v "$scratch/override-$case:/opt/templates/pi-config.template:ro")
            ;;
        closed-port)
            printf 'PI_AUDIT_SQL_URI = "mysql+pymysql://fixture:marker@127.0.0.1:1/closed"\n' >> "$scratch/override-$case"
            args+=(-v "$scratch/override-$case:/opt/templates/pi-config.template:ro")
            ;;
        invalid-rotate)
            args+=(-e PI_CRON_AUDIT_ROTATE=maybe)
            expected_refusal='[pi-cron] audit refused: invalid rotation arguments'
            ;;
        invalid-watermarks)
            args+=(-e PI_CRON_AUDIT_HIGHWATERMARK=5 -e PI_CRON_AUDIT_LOWWATERMARK=5)
            expected_refusal='[pi-cron] audit refused: invalid rotation arguments'
            ;;
    esac
    chmod 644 "$scratch/override-$case"
    start_web "${args[@]}"
    sleep 2
    dk logs "$web" > "$scratch/web.log" 2>&1
    grep '^\[pi-cron\]' "$scratch/web.log" > "$scratch/rotation.log"
    printf '%s\n' "$expected_refusal" '[pi-cron] start timezone=UTC audit=disabled' > "$scratch/expected.log"
    cmp -s "$scratch/rotation.log" "$scratch/expected.log" || fail "absence case $case did not emit the exact refusal pair"
    [[ $(fixture count) == '12 8' ]] || fail "absence case $case changed main/destination rows"
    [[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/.pi_audit_rotation.lock && echo yes || echo no') == no ]] || fail "absence case $case created a rotation lock"
    [[ $(launch_count "$scenario") == 0 ]] || fail "absence case $case launched a rotation child"
    no_rotation_child
    [[ $(dk exec "$web" curl -sS -o /dev/null -w '%{http_code}' http://localhost:8080/healthz/readyz) == 200 ]] || fail "absence case $case lost HTTP readiness"
    case "$case" in
        missing)
            [[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/missing.db && echo yes || echo no') == no ]] || fail "missing SQLite file was created"
            ;;
        relative)
            [[ $(dk exec "$web" sh -c 'test -e /data/privacyidea/relative.db && echo yes || echo no') == no ]] || fail "relative SQLite file was created in data"
            [[ $(dk exec "$web" sh -c 'test -e /opt/privacyidea/var/privacyidea.app-instance/relative.db && echo yes || echo no') == no ]] || fail "relative SQLite file was created in instance path"
            ;;
        closed-port)
            [[ $(fixture count) == '12 8' ]] || fail "closed-port external refusal changed rows"
            ;;
    esac
    stop_web
    echo "PASS ($scenario)"
done

scenario=configuration-and-locks
dk run --rm -i --entrypoint /opt/privacyidea/bin/python "$image" - <<'PY'
import contextlib
import datetime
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
    missing = path / "missing.db"
    for key,val in [("PI_AUDIT_SQL_URI",""), ("PI_AUDIT_SQL_URI","sqlite:///relative"),
                    ("PI_AUDIT_SQL_URI","sqlite:///:memory:"), ("PI_AUDIT_SQL_URI",f"sqlite:///{alternate}"),
                    ("PI_AUDIT_SQL_URI",f"sqlite:///{missing}"),
                    ("PI_AUDIT_SQL_OPTIONS",None), ("PI_AUDIT_SQL_OPTIONS",["bad"]),
                    ("PI_AUDIT_SQL_OPTIONS",{"connect_args":{"timeout":(2,)}}),
                    ("PI_AUDIT_SQL_OPTIONS",{"connect_args":{"uri":False}})]:
        worker,lines = startup(dict(config, **{key:val}), env)
        assert lines == ["[pi-cron] audit refused: unsafe destination or engine options", "[pi-cron] "+r.DISABLED]
    assert not missing.exists()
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
    for settings, text, warnings in [
        ({"PI_CRON_AUDIT_HOUR":"0"},"daily@00:00Z",[]),
        ({"PI_CRON_AUDIT_HOUR":"99"},"daily@02:00Z",["invalid PI_CRON_AUDIT_HOUR; using 2"]),
        ({"PI_CRON_AUDIT_INTERVAL":"","PI_CRON_AUDIT_HOUR":"7"},"daily@02:00Z",["invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z"]),
        ({"PI_CRON_AUDIT_INTERVAL":"5s"},"every:5s",["PI_CRON_AUDIT_INTERVAL under 60s; production deployments should use at least 1m"]),
        ({"PI_CRON_AUDIT_INTERVAL":"5"},"every:5m",[]),
        ({"PI_CRON_AUDIT_INTERVAL":"5m"},"every:5m",[]),
        ({"PI_CRON_AUDIT_INTERVAL":"90s"},"every:90s",[]),
        ({"PI_CRON_AUDIT_INTERVAL":"60s"},"every:1m",[]),
        ({"PI_CRON_AUDIT_INTERVAL":"6h"},"every:360m",[]),
        ({"PI_CRON_AUDIT_INTERVAL":"5s","PI_CRON_AUDIT_HOUR":"7"},"every:5s",["PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR","PI_CRON_AUDIT_INTERVAL under 60s; production deployments should use at least 1m"]),
        ({"PI_CRON_AUDIT_INTERVAL":"5","PI_CRON_AUDIT_HOUR":"7"},"every:5m",["PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR"]),
        ({"PI_CRON_AUDIT_INTERVAL":"5m","PI_CRON_AUDIT_HOUR":"7"},"every:5m",["PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR"]),
        ({"PI_CRON_AUDIT_INTERVAL":"90s","PI_CRON_AUDIT_HOUR":"7"},"every:90s",["PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR"]),
        ({"PI_CRON_AUDIT_INTERVAL":"60s","PI_CRON_AUDIT_HOUR":"7"},"every:1m",["PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR"]),
        ({"PI_CRON_AUDIT_INTERVAL":"6h","PI_CRON_AUDIT_HOUR":"7"},"every:360m",["PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR"]),
        ({"PI_CRON_AUDIT_INTERVAL":"0s","PI_CRON_AUDIT_HOUR":"7"},"daily@02:00Z",["invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z"]),
        ({"PI_CRON_AUDIT_INTERVAL":"1.5s","PI_CRON_AUDIT_HOUR":"7"},"daily@02:00Z",["invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z"]),
        ({"PI_CRON_AUDIT_INTERVAL":"not-a-duration","PI_CRON_AUDIT_HOUR":"7"},"daily@02:00Z",["invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z"]),
        ({"PI_CRON_AUDIT_INTERVAL":"316224001s","PI_CRON_AUDIT_HOUR":"7"},"daily@02:00Z",["invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z"]),
    ]:
        worker,lines = startup(config,dict(env,**settings))
        expected = ["[pi-cron] warning: "+warning for warning in warnings]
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
    loser,lines = startup(config,dict(env,PI_CRON_AUDIT_INTERVAL="5s"))
    assert lines == ["[pi-cron] audit refused: another worker holds rotation","[pi-cron] "+r.DISABLED]
    hooks.worker_exit(None,owner)
    with lock.open() as stream:
        fcntl.flock(stream,fcntl.LOCK_EX | fcntl.LOCK_NB)
    assert not hasattr(loser,"audit_rotation")

    # Uppercase URL schemes are not SQLite native URIs; refuse before connecting.
    worker,lines = startup(dict(config, PI_AUDIT_SQL_URI=f"sqlite:///FILE:{db}?uri=true"), env)
    assert lines == ["[pi-cron] audit refused: unsafe destination or engine options","[pi-cron] "+r.DISABLED], lines
    assert not hasattr(worker,"audit_rotation")
    # Raw TAB/CR/LF are stripped by URL parsers, so refuse them before splitting.
    tabbed = path / "tab\tname.db"
    plain = path / "tabname.db"
    for target, value in ((tabbed, 1), (plain, 0)):
        with sqlite3.connect(target) as conn:
            conn.execute("create table identity(n integer)")
            conn.execute("insert into identity values (?)", (value,))
    for raw_uri in (f"sqlite:///file:{tabbed}?uri=true",
                    "sqlite:///file:/tmp/line\rname.db?uri=true",
                    "sqlite:///file:/tmp/line\nname.db?uri=true"):
        try:
            r.destinations(raw_uri, {})
        except ValueError:
            pass
        else:
            raise AssertionError("control-character URI accepted: " + repr(raw_uri))
        worker,lines = startup(dict(config, PI_AUDIT_SQL_URI=raw_uri), env)
        assert lines == ["[pi-cron] audit refused: unsafe destination or engine options","[pi-cron] "+r.DISABLED], (raw_uri, lines)
        assert not hasattr(worker,"audit_rotation")

    # Explicit empty options are accepted; null and non-mappings stay refused.
    worker,lines = startup(dict(config, PI_AUDIT_SQL_OPTIONS={}), env)
    assert lines == ["[pi-cron] start timezone=UTC audit=enabled/daily@02:00Z"], lines
    hooks.worker_exit(None,worker)

    # Every external (non-SQLite) destination is refused before any lock or
    # timer, including explicit overrides and closed-port/unreachable URLs,
    # without substituting the SQLite main database.
    pg = "postgresql+psycopg2://fixture:marker@/audit?host=127.0.0.1&port=5432"
    external_cases = [
        ({"PI_AUDIT_SQL_URI": pg}, {}),
        ({"PI_AUDIT_SQL_URI": pg}, {"PGOPTIONS": "-c search_path=other"}),
        ({"PI_AUDIT_SQL_URI": pg}, {"PGDATABASE": "other"}),
        ({"PI_AUDIT_SQL_URI": "postgresql+psycopg2://fixture:marker@127.0.0.1:5432/audit"}, {}),
        ({"PI_AUDIT_SQL_URI": "postgresql+psycopg2://fixture:marker@127.0.0.1:5432"}, {}),
        ({"PI_AUDIT_SQL_URI": "mysql+pymysql://fixture:marker@127.0.0.1:3306/audit"}, {"MYSQL_HOST": "elsewhere"}),
        ({"PI_AUDIT_SQL_URI": "mysql+pymysql://fixture:marker@127.0.0.1:1/closed"}, {}),
        ({"PI_AUDIT_SQL_URI": "mariadb+pymysql://privacyidea:marker@db.example:3306/audit"}, {"MARIADB_HOST": "elsewhere"}),
        ({"PI_AUDIT_SQL_URI": pg, "PI_AUDIT_SQL_OPTIONS": {"connect_args": {"host": "", "dbname": ""}}}, {}),
        ({"PI_AUDIT_SQL_URI": pg, "PI_AUDIT_SQL_OPTIONS": {"connect_args": {"init_command": "USE other"}}}, {}),
        ({"PI_AUDIT_SQL_URI": pg, "PI_AUDIT_SQL_OPTIONS": {"connect_args": {"read_default_file": "/tmp/my.cnf"}}}, {}),
        ({"PI_AUDIT_SQL_URI": "mysql+pymysql://fixture:marker@127.0.0.1:3306/audit", "PI_AUDIT_SQL_OPTIONS": {"connect_args": {"host": "", "db": ""}}}, {}),
        ({"PI_AUDIT_SQL_URI": "postgresql+psycopg2://fixture:marker@/audit?host=127.0.0.1&host=127.0.0.2&port=5432"}, {}),
    ]
    for settings, extra in external_cases:
        worker,lines = startup(dict(config, **settings), dict(env, **extra))
        assert lines == ["[pi-cron] audit refused: unsafe destination or engine options","[pi-cron] "+r.DISABLED], (settings, extra, lines)
        assert not hasattr(worker,"audit_rotation")
        uri = settings["PI_AUDIT_SQL_URI"]
        try:
            r.destinations(uri, settings.get("PI_AUDIT_SQL_OPTIONS", {}))
        except ValueError:
            pass
        else:
            raise AssertionError("external destination accepted: " + uri)

    # A non-representable timeout uses the documented fallback in the web role.
    worker,lines = startup(config, dict(env, PI_CRON_TASK_TIMEOUT="9"*400))
    assert lines == [
        "[pi-cron] warning: invalid PI_CRON_TASK_TIMEOUT; using 3600",
        "[pi-cron] start timezone=UTC audit=enabled/daily@02:00Z",
    ], lines
    hooks.worker_exit(None,worker)

    # The launched child gets markers only through private stdin, never argv/env.
    marker_db = path / "SYNTHETIC-URI-MARKER.db"
    with sqlite3.connect(marker_db) as conn:
        conn.execute("create table pidea_audit(id integer)")
    marker_config = dict(config, PI_AUDIT_SQL_URI=f"sqlite:///{marker_db}",
                          PI_AUDIT_SQL_OPTIONS={"connect_args":{"check_same_thread":"SYNTHETIC-ENGINE-OPTION-MARKER"}})
    data = r.payload(marker_config, ["--age","1"])
    captured = {}
    class FakePopen:
        pid = 12345
        returncode = 0
        def __init__(self, args, **kwargs):
            captured["args"] = args
            captured["env"] = kwargs.get("env")
            captured["pass_fds"] = kwargs.get("pass_fds")
        def __enter__(self): return self
        def __exit__(self, *exc): return False
        def communicate(self, data=None, timeout=None):
            captured.setdefault("stdin", data)
            return b"0\n", b""
    fd = os.open(os.devnull, os.O_RDONLY)
    try:
        with patch.object(r.subprocess, "Popen", FakePopen), contextlib.redirect_stdout(io.StringIO()):
            r.Rotation(SimpleNamespace(alive=True), data, 60, 0, fd).run()
    finally:
        os.close(fd)
    assert captured["env"] == {} and captured["pass_fds"] == (fd,), captured
    assert not any(marker in " ".join(captured["args"]) for marker in
                   ("web-audit-test","SYNTHETIC-URI-MARKER","SYNTHETIC-ENGINE-OPTION-MARKER")), captured["args"]
    assert captured["stdin"] == data and b"SYNTHETIC-URI-MARKER" in data and b"SYNTHETIC-ENGINE-OPTION-MARKER" in data

    # Daily slots follow the UTC wall clock, while intervals stay monotonic.
    class FakeStop:
        def __init__(self, owner, steps):
            self.owner = owner
            self.steps = list(steps)
            self.flag = False
        def is_set(self):
            return self.flag
        def wait(self, timeout):
            if self.steps:
                wall_delta, mono_delta, stop_after = self.steps.pop(0)
                self.owner.wall += datetime.timedelta(seconds=wall_delta)
                self.owner.mono_value += mono_delta
                if stop_after:
                    self.flag = True
            else:
                self.flag = True
            return self.flag
    class Probe(r.Rotation):
        def __init__(self, hour, wall, steps, seconds=0):
            self.worker = SimpleNamespace(alive=True)
            self.interval = seconds
            self.hour = hour
            self.wall = wall
            self.mono_value = 0.0
            self.runs = []
            self.run_times = []
            self.stop = FakeStop(self, steps)
        def now_utc(self):
            return self.wall
        def mono(self):
            return self.mono_value
        def run(self):
            self.runs.append(self.wall)
            self.run_times.append(self.mono_value)
    start_wall = datetime.datetime(2026,1,1,1,0,tzinfo=datetime.timezone.utc)
    forward = Probe(2, start_wall, [(3600,0,False),(0,0,True)])
    forward.timer()
    assert forward.runs == [datetime.datetime(2026,1,1,2,0,tzinfo=datetime.timezone.utc)], forward.runs
    backward = Probe(2, start_wall, [(-1800,0,False),(5400,0,False),(0,0,True)])
    backward.timer()
    assert backward.runs == [datetime.datetime(2026,1,1,2,0,tzinfo=datetime.timezone.utc)], backward.runs
    coalesced = Probe(2, start_wall, [(3*86400+2*3600,0,False),(0,0,True)])
    coalesced.timer()
    assert len(coalesced.runs) == 1 and coalesced.runs[0].day == 4, coalesced.runs
    interval_probe = Probe(0, start_wall, [(3600,0,False),(0,60,False),(0,0,True)], seconds=60)
    interval_probe.timer()
    assert interval_probe.run_times == [60], interval_probe.run_times
    seconds_probe = Probe(0, start_wall, [
        (86400, 4, False), (0, 1, False),
        (-172800, 4, False), (0, 1, False),
        (0, 0, True),
    ], seconds=5)
    seconds_probe.timer()
    assert seconds_probe.run_times == [5, 10], seconds_probe.run_times
    with patch.dict(os.environ, {"PI_CRON_AUDIT_INTERVAL": "90s"}, clear=True):
        seconds, hour = r.schedule()
    no_hour_probe = Probe(hour, start_wall, [(3600,89,False),(0,1,False),(0,0,True)], seconds=seconds)
    no_hour_probe.timer()
    assert no_hour_probe.run_times == [90], no_hour_probe.run_times
print("PASS (configuration, SQLite identity and lock validation)")
PY

# Each lifecycle case uses its own web start and the loaded destination.
# A count strictly between the seed and low watermark proves a committed batch.
wait_partial() {
    local limit=${1:-4000}
    for ((i=0;i<400;i++)); do
        count=$(dk exec "$web" /opt/privacyidea/bin/python -c \
          'import sqlite3; print(sqlite3.connect("file:/data/privacyidea/destination-SYNTHETIC-URI-MARKER.db?mode=ro", uri=True).execute("select count(*) from pidea_audit").fetchone()[0])')
        if ((count > 10 && count < limit)); then return; fi
        sleep 0.1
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
start_web -e GUNICORN_WEB_CONCURRENCY=2 -e PI_CRON_AUDIT_INTERVAL=5s \
    -e PI_AUDIT_MODULE=privacyidea.lib.auditmodules.containeraudit \
    -e PI_AUDIT_CONTAINER_READ="$sql" -e PI_AUDIT_CONTAINER_WRITE="$sql" \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 -e PI_CRON_AUDIT_LOWWATERMARK=5
wait_line 'audit refused: another worker holds rotation' 20
dk run -d --name "$prefix-peer" -v "$volume:/data/privacyidea" \
    -e PI_SECRET_KEY=web-audit-test -e PI_PEPPER=web-audit-test -e GUNICORN_WEB_CONCURRENCY=1 \
    -e PI_CRON_AUDIT_INTERVAL=5s "$image" >/dev/null
wait_line 'task=audit outcome=ok rc=0 .*rows_deleted=7$' 100
[[ $(fixture count) == '5 8' ]] || fail "expected seven main database deletions"
peer_ready=0
for ((n=0;n<30;n++)); do
    dk logs "$prefix-peer" > "$scratch/peer.log" 2>&1
    if dk exec "$prefix-peer" curl -fsS http://localhost:8080/healthz/readyz >/dev/null 2>&1 &&
        grep -q 'audit refused: another worker holds rotation' "$scratch/peer.log"; then
        peer_ready=1
        break
    fi
    sleep 1
done
(( peer_ready == 1 )) || fail "peer did not become ready and refuse rotation"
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
        if not any(os.readlink(fd) == "/data/privacyidea/.pi_audit_rotation.lock" for fd in (proc/"fd").iterdir()):
            continue
        if b"/opt/privacyidea/audit_rotation.py" in (proc/"cmdline").read_bytes():
            continue
        holders.append(int(proc.name))
    except (PermissionError, FileNotFoundError, ProcessLookupError):
        continue
assert len(holders) == 1, holders
os.kill(holders[0],signal.SIGTERM)
PYOWNER
for ((i=0;i<30;i++)); do
    dk logs "$web" > "$scratch/web.log" 2>&1
    if [[ $(grep -c 'audit=enabled/every:5s' "$scratch/web.log") == 2 ]]; then break; fi
    sleep 1
done
((i < 30)) || fail "replacement did not acquire the lock after clean worker exit"
dk rm -f "$prefix-peer" >/dev/null
stop_web
echo "PASS ($scenario): one owner across workers and replicas, clean takeover"

# Load a test-only post-commit pause in the audit child. A .pth file also
# reaches the real child when launched with its intentionally empty environment.
site_packages=$(dk run --rm --entrypoint /opt/privacyidea/bin/python "$image" \
    -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
cat > "$scratch/lifecycle.pth" <<'PTH'
/audit-fixture
import sys; sys.argv and sys.argv[0] == "/opt/privacyidea/audit_rotation.py" and __import__("audit_lifecycle_gate")
PTH
cat > "$scratch/audit_lifecycle_gate.py" <<'PYGATE'
from contextlib import closing
from pathlib import Path
import sqlite3
import time

from sqlalchemy import event
from sqlalchemy.orm import Session

fixture = Path("/audit-fixture")
target = int((fixture / "pause-at").read_text())
destination = "file:/data/privacyidea/destination-SYNTHETIC-URI-MARKER.db?mode=ro"


@event.listens_for(Session, "after_commit")
def pause_after_batch(_session):
    with closing(sqlite3.connect(destination, uri=True)) as db:
        count = db.execute("SELECT count(*) FROM pidea_audit").fetchone()[0]
    if count != target:
        return

    Path(f"/data/privacyidea/.rotation-paused-{target}").touch()
    deadline = time.monotonic() + 30
    while not (fixture / "resume").exists():
        if time.monotonic() >= deadline:
            raise TimeoutError("audit lifecycle fixture was not released")
        time.sleep(0.02)
PYGATE
chmod 644 "$scratch/lifecycle.pth"

wait_paused_batch() {
    dk exec -i "$web" /opt/privacyidea/bin/python - "$1" "$2" <<'PYPAUSE'
from pathlib import Path
import sqlite3
import sys
import time

target, limit = map(int, sys.argv[1:])
ready = Path(f"/data/privacyidea/.rotation-paused-{target}")
deadline = time.monotonic() + 25
while not ready.exists():
    if time.monotonic() >= deadline:
        raise AssertionError("rotation did not pause after a committed batch")
    time.sleep(0.02)

with sqlite3.connect("file:/data/privacyidea/destination-SYNTHETIC-URI-MARKER.db?mode=ro", uri=True) as db:
    count = db.execute("SELECT count(*) FROM pidea_audit").fetchone()[0]
assert count == target and 10 < count < limit, (count, target, limit)
PYPAUSE
}

for scenario in drain docker-grace gunicorn-grace kill-child timeout kill-owner; do
    seed=4000
    high=3990
    task_timeout=120
    graceful=90
    stop_grace=120
    stop_outer=135
    case "$scenario" in
        drain) seed=400; high=390; task_timeout=30; graceful=5; stop_grace=10; stop_outer=20 ;;
        docker-grace) seed=1200; high=1190; graceful=5; stop_grace=1; stop_outer=20 ;;
        gunicorn-grace) seed=1500; high=1490; graceful=2; stop_grace=10; stop_outer=20 ;;
        kill-child) seed=600; high=100; task_timeout=30 ;;
        timeout) seed=1200; high=1100; task_timeout=3 ;;
        kill-owner) seed=3000; high=100; task_timeout=5 ;;
    esac
    gate_args=()
    if [[ $scenario == drain || $scenario == gunicorn-grace ]]; then
        gate="$scratch/$scenario"
        mkdir -m 755 "$gate"
        # For drain, leave only ten rows to delete once shutdown is underway.
        # For forced shutdown, hold immediately after the first committed row.
        pause_at=20
        [[ $scenario == drain ]] || pause_at=$(( seed - 1 ))
        printf '%s\n' "$pause_at" > "$gate/pause-at"
        cp "$scratch/audit_lifecycle_gate.py" "$gate/"
        chmod 644 "$gate/pause-at" "$gate/audit_lifecycle_gate.py"
        gate_args=(-v "$gate:/audit-fixture:ro" -v "$scratch/lifecycle.pth:$site_packages/audit-lifecycle.pth:ro")
    fi
    fixture seed "$seed"
    start_web -v "$scratch/override:/opt/templates/pi-config.template:ro" "${gate_args[@]}" \
        -e GUNICORN_GRACEFUL_TIMEOUT="$graceful" -e PI_CRON_TASK_TIMEOUT="$task_timeout" \
        -e PI_CRON_AUDIT_INTERVAL=10s -e PI_CRON_AUDIT_HIGHWATERMARK="$high" \
        -e PI_CRON_AUDIT_LOWWATERMARK=10 -e PI_CRON_AUDIT_CHUNKSIZE=1
    wait_line 'audit=enabled/every:10s' 15
    if [[ $scenario == kill-child || $scenario == kill-owner ]]; then
        # Detect the first committed batch and signal the target process in one
        # container exec, so a fast rotation cannot finish in between. The
        # kill-owner case also observes the orphan deadline and lock release.
        dk exec -i "$web" /opt/privacyidea/bin/python - "$scenario" "$seed" "$task_timeout" <<'PYWAITKILL'
import fcntl
import os
from pathlib import Path
import signal
import sqlite3
import sys
import time

lock = "/data/privacyidea/.pi_audit_rotation.lock"
scenario, seed, task_timeout = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
markers = (b"web-audit-test", b"SYNTHETIC-URI-MARKER", b"SYNTHETIC-ENGINE-OPTION-MARKER")
db = sqlite3.connect("file:/data/privacyidea/destination-SYNTHETIC-URI-MARKER.db?mode=ro", uri=True)
deadline = time.monotonic() + 30
child = None
last_absent = time.monotonic()
while True:
    scan_start = time.monotonic()
    if child is None:
        for proc in Path("/proc").glob("[0-9]*"):
            try:
                argv = (proc / "cmdline").read_bytes().split(b"\0")
                if b"/opt/privacyidea/audit_rotation.py" not in argv:
                    continue
                env = (proc / "environ").read_bytes()
                assert env == b"", env
                assert all(marker not in env and all(marker not in arg for arg in argv) for marker in markers), (argv, env)
                child = (int(proc.name), argv, float(argv[2]))
                present = time.monotonic()
                assert last_absent + task_timeout <= child[2] <= present + task_timeout, (last_absent, present, child[2], task_timeout)
                break
            except (PermissionError, FileNotFoundError, ProcessLookupError):
                continue
        if child is None:
            last_absent = scan_start
    try:
        count = db.execute("select count(*) from pidea_audit").fetchone()[0]
    except sqlite3.OperationalError:
        count = seed
    if child is not None and 10 < count < seed:
        break
    if time.monotonic() >= deadline:
        raise AssertionError("rotation did not commit a partial batch")
    time.sleep(0.02)
holders = []
for proc in Path("/proc").glob("[0-9]*"):
    try:
        if not any(os.readlink(fd) == lock for fd in (proc / "fd").iterdir()):
            continue
        argv = (proc / "cmdline").read_bytes().split(b"\0")
        holders.append((int(proc.name), b"/opt/privacyidea/audit_rotation.py" in argv))
    except (PermissionError, FileNotFoundError, ProcessLookupError):
        continue
assert sorted(role for _, role in holders) == [False, True], holders
child_pid, _argv, child_deadline = child
worker_pid = next(pid for pid, role in holders if not role)
if scenario == "kill-child":
    os.kill(child_pid, signal.SIGKILL)
else:
    os.kill(worker_pid, signal.SIGKILL)
    if not os.path.exists(f"/proc/{child_pid}"):
        raise AssertionError("orphan child was not alive after the owner was killed")
    held = os.open(lock, os.O_RDONLY)
    try:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(held)
    else:
        os.close(held)
        raise AssertionError("lock was free while the orphan child was alive")
    while os.path.exists(f"/proc/{child_pid}"):
        if time.monotonic() > child_deadline + 10:
            raise AssertionError("orphan did not exit after its independent deadline")
        time.sleep(0.02)
    stopped = time.monotonic()
    free = os.open(lock, os.O_RDONLY)
    fcntl.flock(free, fcntl.LOCK_EX | fcntl.LOCK_NB)
    os.close(free)
    remaining_db = sqlite3.connect("/data/privacyidea/destination-SYNTHETIC-URI-MARKER.db")
    remaining = remaining_db.execute("select count(*) from pidea_audit").fetchone()[0]
    assert remaining > 10, remaining
    assert stopped >= child_deadline - 0.5, (stopped, child_deadline)
    assert stopped <= child_deadline + 1.5, (stopped, child_deadline)
PYWAITKILL
    else
        partial_limit=$seed
        [[ $scenario != drain ]] || partial_limit=$(( seed / 2 + 1 ))
        if (( ${#gate_args[@]} )); then
            wait_paused_batch "$pause_at" "$partial_limit" || fail "rotation did not pause with a partial batch"
        else
            wait_partial "$partial_limit"
        fi
    fi
    if [[ $scenario == drain || $scenario == *-grace ]]; then
        stop_started_ms=$(date +%s%3N)
        if [[ $scenario == drain ]]; then
            timeout "$stop_outer" docker stop -t "$stop_grace" "$web" >/dev/null &
            stop_pid=$!
            # Release only once the worker acknowledges an unfinished task.
            # Always collect docker stop before reporting a failed handshake.
            announced=0
            if (wait_line 'stopping: task=audit unfinished' 4); then
                touch "$gate/resume"
                announced=1
            fi
            wait "$stop_pid"
            (( announced )) || fail "drain did not reach the shutdown wait"
        else
            timeout "$stop_outer" docker stop -t "$stop_grace" "$web" >/dev/null
        fi
        stop_elapsed_ms=$(( $(date +%s%3N) - stop_started_ms ))
        code=$(dk inspect -f '{{.State.ExitCode}}' "$web")
        expected=0
        [[ $scenario != docker-grace ]] || expected=137
        [[ $code == "$expected" ]] || fail "expected container exit $expected, observed $code"
        wait_line 'stopping: task=audit unfinished' 3
        if [[ $scenario == drain ]]; then
            wait_line 'task=audit outcome=ok rc=0 .*rows_deleted=390$' 3
            [[ $(fixture count) == '12 10' ]] || fail "drained rotation left unexpected counts"
        else
            ! grep -q 'task=audit outcome=' "$scratch/web.log" || fail "forced stop reported completion"
            if [[ $scenario == gunicorn-grace ]]; then
                (( stop_elapsed_ms >= graceful * 1000 - 200 && stop_elapsed_ms <= graceful * 1000 + 3000 )) \
                    || fail "gunicorn graceful stop took ${stop_elapsed_ms}ms, outside the inner-grace bound"
                dk run --rm -i --name "$prefix-lock" -v "$volume:/data/privacyidea" \
                    --entrypoint /opt/privacyidea/bin/python "$image" - <<'PYFREE'
import fcntl
import os
fd = os.open("/data/privacyidea/.pi_audit_rotation.lock", os.O_RDONLY)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
os.close(fd)
PYFREE
            fi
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
                wait_line 'start timezone=UTC audit=disabled' 5
                sleep 12
                dk logs "$web" > "$scratch/web.log" 2>&1
                ! grep -q 'task=audit outcome=' "$scratch/web.log" \
                    || fail "the refused replacement promoted after the lock was freed"
                ;;
        esac
        if [[ $scenario == kill-child || $scenario == timeout ]]; then
            read -r _ remaining <<< "$(fixture count)"
            sleep 3
            dk logs "$web" > "$scratch/web.log" 2>&1
            [[ $(grep -c 'task=audit outcome=' "$scratch/web.log") == 1 ]] || fail "early retry"
            expected_count=0
            next_outcome=nothing-to-rotate
            if (( remaining > high )); then
                expected_count=$((remaining - 10))
                next_outcome=ok
            fi
            wait_line "task=audit outcome=$next_outcome rc=0 .*rows_deleted=$expected_count$" 60
        fi
        dk exec "$web" curl -fsS http://localhost:8080/healthz/readyz >/dev/null || fail "web lost readiness"
        dk logs "$web" > "$scratch/web.log" 2>&1
        ! grep -Fq web-audit-test "$scratch/web.log" || fail "credential marker appeared in logs"
        ! grep -Fq SYNTHETIC-URI-MARKER "$scratch/web.log" || fail "URI marker appeared in logs"
        ! grep -Fq SYNTHETIC-ENGINE-OPTION-MARKER "$scratch/web.log" || fail "engine-option marker appeared in logs"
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

scenario=skip-bootstrap
fixture seed
start_web -e PI_SKIP_BOOTSTRAP=true -e PI_CRON_AUDIT_HOUR=0
wait_line 'audit=enabled/daily@00:00Z' 15
stop_web
echo "PASS ($scenario): rotation starts on a bootstrapped volume with bootstrap explicitly skipped"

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
