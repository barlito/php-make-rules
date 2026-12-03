#!/usr/bin/env bash
# Round trip of db.backup / db.restore against a real Postgres container
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
image="postgres@sha256:f9cf3e1f0066f0eb0c48707d864f0ac5941e9ff454a072077d97a4d278d07d73"
name="pgtest-db-$$"
cleanup() { docker rm -f "$name" >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT

failures=0
fail() { echo "FAIL: $1"; failures=$((failures + 1)); }
pass() { echo "ok:   $1"; }

ln -s "$root" "$work/make"
printf 'stack_name=pgtest\ndb_user=app\ndb_name=app\nprod_host=localhost\nimage_name=x/y\ninclude make/entrypoint.mk\n' > "$work/Makefile"

docker run -d --name "$name" --label com.docker.swarm.service.name=pgtest_db \
  -e POSTGRES_USER=app -e POSTGRES_PASSWORD=app -e POSTGRES_DB=app "$image" >/dev/null || exit 1
docker exec -u root "$name" sh -c 'mkdir -p /backups && chown postgres /backups'

for _ in $(seq 1 60); do
  docker exec "$name" pg_isready -U app -d app >/dev/null 2>&1 && break
  sleep 1
done
sleep 2

sql() { docker exec "$name" psql -U app -d app -tA -c "$1"; }
mk() { (cd "$work" && make --no-print-directory "$@"); }
rows() { sql 'SELECT string_agg(v, $$,$$ ORDER BY id) FROM t'; }

sql "CREATE TABLE t (id int PRIMARY KEY, v text); INSERT INTO t VALUES (1, 'original')" >/dev/null

mk db.backup >/dev/null || fail "db.backup failed"
dump="$(docker exec "$name" sh -c 'ls -1t /backups/pgtest[-_]*.dump | head -1' | xargs -r basename)"
[ -n "$dump" ] && pass "backup written: $dump" || fail "no dump written"

sql "UPDATE t SET v = 'mutated'; INSERT INTO t VALUES (2, 'extra'); CREATE TABLE junk (a int)" >/dev/null
mk db.restore dump=1 >/dev/null || fail "db.restore failed"
[ "$(rows)" = "original" ] && pass "restore brings the original rows back" || fail "rows after restore: $(rows)"
[ "$(sql "SELECT to_regclass('junk')")" = "" ] && pass "objects created after the backup are gone" || fail "junk table survived the restore"

sql "UPDATE t SET v = 'precious'" >/dev/null
docker exec "$name" sh -c "head -c 200 /backups/$dump > /backups/pgtest-corrupt-20260101-000000.dump"
mk db.restore dump=pgtest-corrupt-20260101-000000.dump >/dev/null 2>&1 && fail "corrupt dump restored without error" || pass "corrupt dump is refused"
[ "$(rows)" = "precious" ] && pass "failed restore leaves the data intact" || fail "data after failed restore: $(rows)"

# SQL that fails after the schema reset has run: the reset must be rolled back with it
mk db.restore dump="$dump" db_schemas="public 1bad" >/dev/null 2>&1 && fail "broken restore SQL reported success" || pass "restore failing midway is reported"
[ "$(rows)" = "precious" ] && pass "failed transaction keeps the previous schema" || fail "data after midway failure: $(rows)"

# A dump holding a non-public schema: pg_dump emits CREATE SCHEMA for it, so the reset must only drop it
sql "UPDATE t SET v = 'original'; CREATE SCHEMA audit; CREATE TABLE audit.log (id int, msg text); INSERT INTO audit.log VALUES (1, 'kept')" >/dev/null
mk db.backup >/dev/null || fail "db.backup with a second schema failed"
audit_dump="$(docker exec "$name" sh -c 'ls -1t /backups/pgtest_unversioned-*.dump | head -1' | xargs -r basename)"
sql "UPDATE t SET v = 'mutated'; INSERT INTO audit.log VALUES (2, 'extra'); CREATE TABLE audit.junk (a int); CREATE TABLE pubjunk (a int)" >/dev/null
mk db.restore dump="$audit_dump" db_schemas="public audit" >/dev/null 2>"$work/err" && pass "restore of a dump with a non-public schema" || fail "restore with schema audit: $(cat "$work/err")"
[ "$(rows)" = "original" ] && pass "public rows restored" || fail "public rows: $(rows)"
[ "$(sql 'SELECT string_agg(msg, $$,$$) FROM audit.log')" = "kept" ] && pass "audit schema restored" || fail "audit rows: $(sql 'SELECT string_agg(msg, $$,$$) FROM audit.log' 2>&1)"
[ "$(sql "SELECT to_regclass('audit.junk')")" = "" ] && [ "$(sql "SELECT to_regclass('pubjunk')")" = "" ] && pass "objects created after the backup are gone from both schemas" || fail "junk survived in a schema"

# Retention: only the newest backup_keep dumps of the prefix stay
for _ in 1 2 3; do sleep 1; mk db.backup backup_keep=2 >/dev/null || fail "db.backup with retention failed"; done
count="$(docker exec "$name" sh -c 'ls -1 /backups/pgtest_unversioned-*.dump | wc -l')"
[ "$count" = 2 ] && pass "backup_keep=2 leaves the 2 newest dumps" || fail "dumps left: $count"
docker exec "$name" sh -c 'touch /backups/pgtest_rollback-20200101-000000.dump /backups/pgtest-v1-20200101-000000.dump'
sleep 1; mk db.backup backup_keep=1 >/dev/null
docker exec "$name" sh -c 'ls /backups/pgtest_rollback-20200101-000000.dump /backups/pgtest-v1-20200101-000000.dump' >/dev/null 2>&1 && pass "other prefixes are never pruned" || fail "retention touched another prefix"
sleep 1; mk db.backup backup_keep=0 >/dev/null; sleep 1; mk db.backup backup_keep=0 >/dev/null
[ "$(docker exec "$name" sh -c 'ls -1 /backups/pgtest_unversioned-*.dump | wc -l')" -ge 3 ] && pass "backup_keep=0 disables retention" || fail "backup_keep=0 pruned"

# Global cap: newest backup_max dumps of the stack over every name shape, ordered by the timestamp in the name
ex() { docker exec "$name" sh -c "$1"; }
seed() { ex 'cd /backups && rm -f -- *.dump *.tar.gz .*.tmp; for f in pgtest-20200101-000001 pgtest-v1-20200101-000002 pgtest_rollback-20200101-000003 pgtest_unversioned-20200101-000004 pgtest-v2-20200101-000005 pgtest-v10-20190101-000000 pgtest-pre-pg18 pgtest-old other_x-20200101-000000; do touch $f.dump; done; touch pgtest-old.tar.gz; touch -d 2030-01-01 pgtest-v10-20190101-000000.dump'; }
present() { ex "ls /backups/$1" >/dev/null 2>&1; }
seed
mk db.backup backup_keep=0 backup_max=3 >/dev/null || fail "db.backup with a cap failed"
new="$(ex 'ls -1 /backups/pgtest_unversioned-2*.dump | sort | tail -1' | xargs -r basename)"
[ "$(ex 'ls -1 /backups/pgtest*-[0-9]*-[0-9]*.dump | wc -l')" = 3 ] && present pgtest-v2-20200101-000005.dump && present pgtest_unversioned-20200101-000004.dump && pass "backup_max=3 keeps the 3 newest by name timestamp, whatever the shape or mtime" || fail "cap result: $(ex 'ls /backups')"
present pgtest-pre-pg18.dump && present pgtest-old.tar.gz && present other_x-20200101-000000.dump && pass "files outside the pattern are never removed" || fail "foreign file removed"
[ "$(ex "stat -c %a /backups/$new")" = 600 ] && pass "dump written with mode 0600" || fail "dump mode: $(ex "stat -c %a /backups/$new")"
[ -z "$(ex 'ls -A /backups | grep "^\."')" ] && pass "no temp file left behind" || fail "temp file left"

# The dump chosen for a restore is never purged, by the cap or by the per-prefix retention
seed
printf 'pgtest-20200101-000001.dump' > "$work/state"
mk db.backup backup_keep=0 backup_max=1 rollback_state="$work/state" >/dev/null || fail "db.backup with a protected dump failed"
present pgtest-20200101-000001.dump && ! present pgtest-v1-20200101-000002.dump && ! present pgtest_rollback-20200101-000003.dump && pass "cap spares the resolved dump and the new one" || fail "protected cap: $(ex 'ls /backups')"
seed
printf 'pgtest_unversioned-20200101-000004.dump' > "$work/state"
ex 'touch /backups/pgtest_unversioned-20200101-000005.dump'
mk db.backup backup_keep=1 backup_max=0 rollback_state="$work/state" >/dev/null || fail "db.backup with a protected prefix dump failed"
present pgtest_unversioned-20200101-000004.dump && ! present pgtest_unversioned-20200101-000005.dump && pass "per-prefix retention spares the resolved dump" || fail "protected keep: $(ex 'ls /backups')"
seed
mk db.backup backup_keep=0 backup_max=0 >/dev/null; [ "$(ex 'ls -1 /backups/pgtest*-[0-9]*-[0-9]*.dump | wc -l')" -ge 7 ] && pass "backup_max=0 is unlimited" || fail "backup_max=0 pruned"
mk db.backup backup_max=many >/dev/null 2>&1 && fail "invalid backup_max accepted" || pass "invalid backup_max is refused"

# A failing, empty or unreadable dump fails the backup, leaves no file and purges nothing
seed
mk db.backup backup_max=1 db_name=missing >/dev/null 2>&1 && fail "pg_dump failure reported success" || pass "pg_dump failure fails the backup"
[ "$(ex 'ls -A /backups | wc -l')" = 10 ] && pass "failed dump purges nothing and leaves no temp file" || fail "after failed dump: $(ex 'ls -A /backups')"
for body in ': > "$f"' 'echo junk > "$f"'; do
  ex "printf '#!/bin/sh\nfor f; do :; done\n$body\n' > /usr/local/bin/pg_dump && chmod +x /usr/local/bin/pg_dump"
  mk db.backup backup_max=1 >/dev/null 2>&1 && fail "bad dump accepted ($body)" || pass "bad dump fails the backup ($body)"
  ex 'rm -f /usr/local/bin/pg_dump'
done
[ "$(ex 'ls -A /backups | wc -l')" = 10 ] && pass "bad dumps leave nothing behind and purge nothing" || fail "after bad dumps: $(ex 'ls -A /backups')"

if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "all postgres tests passed"
