#!/bin/bash
# Offline tests for the host units' safety properties and pbs.sh's CLI exit
# contract.
#
# WHY THESE EXIST. Every case below is a way for a backup that copied nothing to
# report success, or for one run to break another. ColdCopy's first real run
# (2026-11-08) is the example: a stale pbs:latest did not recognise `-d`, printed
# usage, exited 0, and the run was stamped clean. pbs.sh now exits nonzero for an
# unknown option and refuses a destination that is not a mount point; the units
# fail before the container starts if their volume is missing. Those guards are
# only worth having if they stay, so they are pinned here.
#
# Nothing here touches pCloud, a real drive or a container: the unit files are
# checked statically and pbs.sh is only asked about its own options.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PBS="$HERE/../pbs.sh"
PASS=0
FAIL=0

echo "=== the rotation units: the inhibitor and the pre-start cleanup ==="
# These are static assertions on the unit files, not behaviour: podman's own
# semantics (rm refuses a running container, the leading - swallows that) are
# not ours to test offline. What IS ours, and what a copy-paste would break
# silently, is that each unit cleans up ITS OWN container and nobody else's --
# one rotation deleting another's container mid-run would be a far worse bug
# than the wedge this fixes. The inhibitor's --mode is pinned too: block-weak
# is waved through for root and would look identical in review.
#
# A unit directory is named for the host that runs it, so this path moves when
# the rotations move -- as they did from lotor to gloval (RT #1503). The count
# is asserted first because a wrong path is the one way this whole section
# reports nothing interesting: the loop body does fail on a literal glob, but
# only once instead of eighteen times, and a missing unit would not show at all.
UNITS="$HERE/../systemd/gloval"
found=$(ls -1 "$UNITS"/*.service 2>/dev/null | wc -l)
[ "$found" -eq 6 ] \
    && { echo "  PASS: all six rotation units are in $(basename "$UNITS")/"; PASS=$((PASS + 1)); } \
    || { echo "  FAIL: expected 6 rotation units in $UNITS, found $found"; FAIL=$((FAIL + 1)); }
for u in "$UNITS"/*.service; do
    n=$(basename "$u" .service)
    name=$(sed -n 's/^ *--name \(.*\) \\$/\1/p' "$u")
    pre=$(sed -n 's/^ExecStartPre=-\/usr\/bin\/podman rm \(.*\)$/\1/p' "$u")
    if [ -n "$name" ] && [ "$pre" = "$name" ]; then
        echo "  PASS: $n cleans up its own container ($name)"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $n cleans up '$pre' but runs '$name'"; FAIL=$((FAIL + 1))
    fi
    grep -q '^ExecStartPre=-/usr/bin/podman rm ' "$u" \
        && { echo "  PASS: $n ignores a failed pre-start removal"; PASS=$((PASS + 1)); } \
        || { echo "  FAIL: $n would fail the unit when rm refuses"; FAIL=$((FAIL + 1)); }
    grep -qE -- '--mode=block([^-]|$)' "$u" \
        && { echo "  PASS: $n holds a strong block inhibitor"; PASS=$((PASS + 1)); } \
        || { echo "  FAIL: $n does not hold --mode=block"; FAIL=$((FAIL + 1)); }
done
# Six rotations, six distinct containers: a duplicate name means two rotations
# share a container and the pre-start rm of one kills the other.
dupes=$(sed -n 's/^ *--name \(.*\) \\$/\1/p' "$UNITS"/*.service | sort | uniq -d)
[ -z "$dupes" ] \
    && { echo "  PASS: every rotation has its own container name"; PASS=$((PASS + 1)); } \
    || { echo "  FAIL: duplicate container names: $dupes"; FAIL=$((FAIL + 1)); }

echo "=== exedore: the on-site cold copy unit ==="
# A timer-driven copy is only safe if a missing volume FAILS the run, and the
# guard, the mount dependency and the bind mount must all name the same path --
# a copy-paste that moved one of them would sync into the root filesystem.
EX="$HERE/../systemd/exedore"
unit_has() { # <desc> <grep -E pattern> <file>
    grep -qE -- "$2" "$3" \
        && { echo "  PASS: $1"; PASS=$((PASS + 1)); } \
        || { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
}
mnt=$(sed -n 's/^RequiresMountsFor=//p' "$EX/ColdCopy.service")
[ -n "$mnt" ] && { echo "  PASS: ColdCopy.service requires its mount ($mnt)"; PASS=$((PASS + 1)); } \
    || { echo "  FAIL: ColdCopy.service has no RequiresMountsFor"; FAIL=$((FAIL + 1)); }
unit_has "fails the run when $mnt is not mounted" "^ExecStartPre=/usr/bin/mountpoint -q $mnt\$" "$EX/ColdCopy.service"
unit_has "syncs into $mnt and nowhere else"      "-v $mnt:/data " "$EX/ColdCopy.service"
unit_has "cleans up its own container"           '^ExecStartPre=-/usr/bin/podman rm pbs-cold-copy$' "$EX/ColdCopy.service"
unit_has "holds a strong block inhibitor"        '--mode=block([^-]|$)' "$EX/ColdCopy.service"
unit_has "prunes only inside the attic"          "find $mnt/attic -mindepth 1 -maxdepth 1 -type d -mtime \\+[0-9]+ " "$EX/ColdCopy.service"
unit_has "timer catches up after downtime"       '^Persistent=true$' "$EX/ColdCopy.timer"

echo "=== exedore: verify and offline refresh units ==="
# The verify must never be able to write to the copy it judges, must refuse to
# start mid-copy, and must not use Conflicts= (symmetric: a hand-started verify
# would kill an in-flight copy).
unit_has "verify binds the on-site copy read-only" "-v $mnt:/data:ro " "$EX/ColdVerify.service"
unit_has "verify runs pbs -V, not -B"               '-V -m ColdCopy -d /data$' "$EX/ColdVerify.service"
unit_has "verify refuses to start during a copy"    "is-active -q ColdCopy.service" "$EX/ColdVerify.service"
unit_has "verify fails when $mnt is not mounted"    "^ExecStartPre=/usr/bin/mountpoint -q $mnt\$" "$EX/ColdVerify.service"
for u in ColdVerify OfflineCopy; do
    grep -q '^Conflicts=' "$EX/$u.service" \
        && { echo "  FAIL: $u.service uses Conflicts= (would kill a running copy)"; FAIL=$((FAIL + 1)); } \
        || { echo "  PASS: $u.service does not use Conflicts="; PASS=$((PASS + 1)); }
done
# The offline refresh's failure mode was a hand procedure abandoned halfway:
# drive unlocked and mounted, monthly timer stopped. Cleanup must be
# unconditional (ExecStopPost) and in order: unmount, re-lock, timer on.
unit_has "offline refuses without the drive"        '^ExecStartPre=/usr/bin/test -e \$\{SHELF_DEV\}$' "$EX/OfflineCopy.service"
unit_has "offline stops the monthly timer first"    '^ExecStartPre=/usr/bin/systemctl stop ColdCopy.timer$' "$EX/OfflineCopy.service"
pre=$(grep '^ExecStartPre=' "$EX/OfflineCopy.service" | tr '\n' ' ')
case "$pre" in
    *"stop ColdCopy.timer"*"is-active -q ColdCopy.service"*)
        echo "  PASS: offline stops the timer before checking for a running copy"; PASS=$((PASS + 1));;
    *) echo "  FAIL: offline checks for a running copy before stopping the timer (race)"; FAIL=$((FAIL + 1));;
esac
unit_has "offline writes to the shelf, not on-site" '-v /var/mnt/shelf:/data ' "$EX/OfflineCopy.service"
stop=$(grep '^ExecStopPost=' "$EX/OfflineCopy.service" | tr '\n' ' ')
case "$stop" in
    *umount\ /var/mnt/shelf*cryptsetup\ close\ shelf*systemctl\ start\ ColdCopy.timer*)
        echo "  PASS: offline always unmounts, re-locks, then restarts the timer"; PASS=$((PASS + 1));;
    *) echo "  FAIL: offline ExecStopPost cleanup missing or out of order"; FAIL=$((FAIL + 1));;
esac
grep -q '^ExecStopPost=.*mount /dev/mapper/shelf' "$EX/OfflineCopy.service" \
    && { echo "  FAIL: offline mounts in ExecStopPost"; FAIL=$((FAIL + 1)); } \
    || { echo "  PASS: offline never mounts on the way out"; PASS=$((PASS + 1)); }

echo "=== the Servers sync: the perpetually-hot trees ==="
# Static assertions on the exclude list, not on rclone's matching -- the depth
# semantics of these patterns are rclone's and were verified against rclone
# 1.75.2 by hand (a bare directory name matches at any depth, so */.mypy_cache/
# catches one nested five levels down). What IS ours is which trees are on the
# list, because a file that is always being written fails the whole attempt and
# costs a full re-walk of /srv: measured 2026-11-09, attempt 1 failed with 4
# errors and attempt 2 succeeded, so half a 24-minute run moved no bytes.
excl() { # <desc> <pattern>
    grep -qF -- "--exclude \"$2\"" "$PBS" \
        && { echo "  PASS: $1"; PASS=$((PASS + 1)); } \
        || { echo "  FAIL: $1 (no --exclude \"$2\")"; FAIL=$((FAIL + 1)); }
}
excl "InfluxDB's write-ahead log is not synced"  '*/data/engine/wal/'
excl "mypy caches are not synced"                '*/.mypy_cache/'
excl "podman's image store is not synced"        '*/data/containers/'
# The guard that matters most: broadening the WAL pattern to the whole engine
# directory would drop the compacted metrics a restore actually rebuilds from,
# and would look like a tidy-up in review.
grep -qF -- '--exclude "*/data/engine/"' "$PBS" \
    && { echo "  FAIL: the whole InfluxDB engine is excluded, not just the WAL"; FAIL=$((FAIL + 1)); } \
    || { echo "  PASS: InfluxDB's compacted data is still synced"; PASS=$((PASS + 1)); }

echo "=== pbs.sh: the CLI exit contract ==="
# This is what let a stale image report success. -h is a question and answers 0;
# an unknown option means the caller and this pbs disagree, and must not be 0.
pbs_rc() { bash "$PBS" "$@" >/dev/null 2>&1; echo $?; }
exp() {
    local desc=$1 want=$2 got=$3
    if [ "$got" = "$want" ]; then echo "  PASS: $desc"; PASS=$((PASS + 1))
    else echo "  FAIL: $desc (got $got, want $want)"; FAIL=$((FAIL + 1)); fi
}
exp "-h exits 0"                      0 "$(pbs_rc -h)"
exp "an unrecognised option exits 2"  2 "$(pbs_rc -Z)"
exp "ColdCopy's own flags are known"  1 "$(pbs_rc -B -m ColdCopy -d /nonexistent-not-a-mount)"

echo "=== pbs.sh: -V counts every module ==="
# ColdVerify.service trusts pbs -V's exit status. A failed early module must not
# be masked by a later one that passes.
eval "$(sed -n '/^verify() {/,/^}/p' "$PBS")"
verify_FailA() { return 1; }
verify_PassB() { return 0; }
modules="FailA PassB"
verify && { echo "  FAIL: a failed module was masked by a later pass"; FAIL=$((FAIL + 1)); } \
       || { echo "  PASS: a failed module fails -V"; PASS=$((PASS + 1)); }
modules="PassB"
verify && { echo "  PASS: all modules passing passes -V"; PASS=$((PASS + 1)); } \
       || { echo "  FAIL: a clean verify reported failure"; FAIL=$((FAIL + 1)); }

echo "=== pbs.sh: PostgreSQL dumps try the local socket first ==="
# rotv and images-rotv set PGHOST=localhost at runtime and, since 2026-12-02,
# let postgres in only over the socket, so a bare pg_dumpall failed password
# auth and both ROTV dumps were skipped with a warning (a2490). podman-remote is
# a stub that logs each pg_dumpall's arguments; SOCK and TCP pick which succeed.
PGT=$(mktemp -d)
mkdir -p "$PGT/srv/db.example/data/pgdata" "$PGT/stage"
eval "$(sed -n '/^dump_postgresql_databases() {/,/^}/p' "$PBS" | sed "s#/srv/#$PGT/srv/#g")"
podman-remote() {
    case " $* " in
        *" ps "*) echo db.example ;;
        *" -h /run/postgresql "*) echo "socket" >> "$PGT/calls"; echo dump; [ "$SOCK" = ok ] ;;
        *) echo "tcp" >> "$PGT/calls"; echo dump; [ "$TCP" = ok ] ;;
    esac
}
pg_case() { # <socket ok|no> <tcp ok|no>: prints the attempts, kept|dropped, then archive_failed
    SOCK=$1 TCP=$2 archive_failed=0
    rm -f "$PGT/calls" "$PGT/stage/db.example/backups/all-databases.sql"
    dump_postgresql_databases "$PGT/stage" >/dev/null
    tr '\n' ' ' < "$PGT/calls"
    [ -s "$PGT/stage/db.example/backups/all-databases.sql" ] && printf 'kept ' || printf 'dropped '
    echo "$archive_failed"
}
exp "a socket dump needs no fallback"     "socket kept 0"         "$(pg_case ok no)"
exp "a refused socket falls back to TCP"  "socket tcp kept 0"     "$(pg_case no ok)"
exp "every attempt failing drops the file and marks the run failed" \
    "socket tcp tcp dropped 1" "$(pg_case no no)"
unset -f podman-remote
rm -rf "$PGT"

echo "=== pbs.sh: a failed database dump fails the Servers backup ==="
# A failed dump was only a warning: the unit exited 0 and pCloud kept the old
# copy, so the ROTV breakage showed up only as Nagios aging days later (a2496).
# A failed MariaDB dump must mark the run, and backup_Servers must still sync
# /srv and then return nonzero, so backup() reports it and runs the next module.
MDT=$(mktemp -d)
mkdir -p "$MDT/srv/db.example/data/mariadb" "$MDT/stage"
eval "$(sed -n '/^dump_mariadb_databases() {/,/^}/p' "$PBS" | sed "s#/srv/#$MDT/srv/#g")"
podman-remote() { case " $* " in *" ps "*) echo db.example ;; *) [ "$MARIA" = ok ] ;; esac; }
md_case() { # <ok|no>: prints archive_failed after the dump
    MARIA=$1 archive_failed=0
    dump_mariadb_databases "$MDT/stage" >/dev/null
    echo "$archive_failed"
}
exp "a good MariaDB dump leaves the run clean"   0 "$(md_case ok)"
exp "a failed MariaDB dump marks the run failed" 1 "$(md_case no)"
unset -f podman-remote dump_mariadb_databases

# backup_Servers with every outside call stubbed; rclone logs what it was asked.
eval "$(sed -n '/^backup_Servers() {/,/^}/p' "$PBS" | sed 's#/usr/bin/rclone#rclone_stub#g')"
eval "$(sed -n '/^backup() {/,/^}/p' "$PBS")"
rclone_checkers=1 rclone_transfers=1 rclone_stats=
rclone_stub() { echo "$1 ${*: -2:1}" >> "$MDT/rclone"; }
hostname() { echo host.example; }
debug() { :; }
dump_mariadb_databases() { [ "$DUMP" = ok ] || archive_failed=1; }
dump_postgresql_databases() { :; }
backup_sqlite_databases() { :; }
backup_host_config() { :; }
backup_srv_metadata() { :; }
srv_case() { # <ok|no>: prints the module's status, then whether /srv was synced
    DUMP=$1 rotations=Weekly-1; rm -f "$MDT/rclone"
    backup_Servers >/dev/null; local rc=$?
    grep -q '^sync /srv$' "$MDT/rclone" 2>/dev/null && echo "$rc synced" || echo "$rc unsynced"
}
exp "a clean Servers run returns 0"                         "0 synced" "$(srv_case ok)"
exp "a failed dump still syncs /srv, then returns nonzero"  "1 synced" "$(srv_case no)"
modules="ServersStub PassB"
backup_ServersStub() { DUMP=no rotations=Weekly-1; backup_Servers >/dev/null; }
backup_PassB() { echo ran > "$MDT/next"; }
backup; got=$?
exp "backup() reports the failed module and still runs the next one" "1 ran" \
    "$got $(cat "$MDT/next" 2>/dev/null)"
unset -f rclone_stub hostname debug dump_mariadb_databases dump_postgresql_databases \
    backup_sqlite_databases backup_host_config backup_srv_metadata backup_Servers \
    backup_ServersStub backup_PassB backup
rm -rf "$MDT"

echo "=== pbs.sh: a file that vanished mid-copy is not a failed cold copy ==="
# The 2026-12-02 run on Exedore failed Backups/Servers on nothing but source
# files that were gone by the time rclone opened them, and Cold Copy Freshness
# sat CRITICAL for two weeks over it (a2527). The lines below are the shapes it
# logged, with the paths shortened. Only exit 1 with every error on the list is
# forgiven; one error of any other kind keeps the item failed.
CCT=$(mktemp -d)
eval "$(sed -n '/^cold_only_vanished() {/,/^}$/p' "$PBS")"
V1='2026/12/02 11:40:24 ERROR : breetai.example/Projects-deleted/2026-12-02/x/.claude.json: Failed to copy: failed to open source object: pcloud error: File not found. (2009)'
V2='2026/12/02 11:46:33 ERROR : dolza.example/Projects/seat/.venv/lib/x.py: Failed to copy: failed to open source object: pcloud error: 404 Not Found (404)'
V3='2026/12/03 07:44:44 ERROR : dolza.example/Projects/seat/.venv: Failed to update directory timestamp or metadata: chtimes /data/pcloud/Backups/Servers/dolza.example/Projects/seat/.venv: no such file or directory'
V4='2026/12/03 07:44:44 ERROR : Local file system at /data/pcloud/Backups/Servers: not deleting files as there were IO errors'
V5='2026/12/03 07:44:44 ERROR : Local file system at /data/pcloud/Backups/Servers: failed to set directory modtime: 20 errors: last error: chtimes /data/pcloud/Backups/Servers/dolza.example/Projects/seat: no such file or directory'
ATT='2026/12/03 07:44:44 ERROR : Attempt 3/3 failed with 526 errors and: failed to set directory modtime: 20 errors: last error: chtimes /data/x: no such file or directory'
STATS='2026/12/03 07:44:44 NOTICE:    1.2 GiB / 1.2 GiB, 100%, 0 B/s, ETA -'
NOSPC='2026/12/03 07:44:44 ERROR : a/b.bin: Failed to copy: write /data/pcloud/Backups/Servers/a/b.bin: no space left on device'
TOKEN='2026/12/03 07:44:44 ERROR : a/b.bin: Failed to copy: failed to open source object: pcloud error: Log in failed. (2000)'
# A destination folder gone with nothing vanished under it, and one outside the item.
UNREL='2026/12/03 07:44:44 ERROR : gloval.example/srv/app: Failed to update directory timestamp or metadata: chtimes /data/pcloud/Backups/Servers/gloval.example/srv/app: no such file or directory'
OUTSIDE='2026/12/03 07:44:44 ERROR : x: Failed to update directory timestamp or metadata: chtimes /data/pcloud/Documents/dolza.example/Projects/seat: no such file or directory'
# A sibling whose name only starts like the vanished file's folder.
PREFIX='2026/12/03 07:44:44 ERROR : dolza.example/Projects/se: Failed to update directory timestamp or metadata: chtimes /data/pcloud/Backups/Servers/dolza.example/Projects/se: no such file or directory'
cov() { printf '%s\n' "$@" > "$CCT/log"; cold_only_vanished "$CCT/log" /data/pcloud/Backups/Servers >/dev/null && echo yes || echo no; }
exp "every error a vanished source file is forgiven"      yes "$(cov "$STATS" "$V1" "$V2" "$V3" "$V4" "$V5" "$ATT")"
exp "a full disk among the vanished files is not"         no  "$(cov "$V1" "$V2" "$NOSPC" "$ATT")"
exp "a pCloud login failure is not a vanished file"       no  "$(cov "$V1" "$TOKEN")"
exp "a log with no errors at all proves nothing"          no  "$(cov "$STATS")"
exp "a missing destination folder with nothing vanished under it is not" no "$(cov "$V1" "$V2" "$UNREL")"
exp "a missing destination folder outside the item is not" no "$(cov "$V2" "$OUTSIDE")"
exp "a folder that only shares a name prefix is not"     no  "$(cov "$V2" "$PREFIX")"
exp "folder errors alone, with no vanished file, are not" no  "$(cov "$V3" "$V4")"

# backup_ColdCopy itself, rclone stubbed: the marker must say 0 for a vanish-only
# exit 1 and keep a real failure, and the module must fail only for the latter.
# The mount guard is cut out because a test cannot make a mount point.
eval "$(sed -n '/^backup_ColdCopy() {/,/^}$/p' "$PBS" \
    | sed 's#/usr/bin/rclone#rclone_stub#g; s#stat -c %d "\$cold_dest/\.\."#echo parent#')"
cold_items() { printf '%s\n' Backups/Servers Documents; }
debug() { :; }
rclone_checkers=1 rclone_transfers=1 rclone_stats= markers=pcloud:/Backups/Rotations
cold_dest=$CCT/dest cold_min_free_pct=0 COLD_HOST=host.example
mkdir -p "$cold_dest"
rclone_stub() {
    case $1 in
        rcat) cat > "$CCT/marker" ;;
        sync) [ "${*: -2:1}" = pcloud:Backups/Servers ] || return 0
              printf '%s\n' "${SERVERS_LOG[@]}" | sed "s#/data/#$cold_dest/#g" >&2; return "$SERVERS_RC" ;;
    esac
}
cc_case() { # <rclone exit> <log lines...>: prints the module status, then Servers' marker status
    SERVERS_RC=$1; shift; SERVERS_LOG=("$@")
    backup_ColdCopy >/dev/null 2>&1; local rc=$?
    echo "$rc $(awk -F'|' '$2 == "Backups/Servers" {print $6}' "$CCT/marker")"
}
exp "a clean Servers copy is clean"                       "0 0" "$(cc_case 0 "$STATS")"
exp "a vanish-only exit 1 is a clean copy in the marker"  "0 0" "$(cc_case 1 "$V2" "$V3" "$ATT")"
exp "a real error alongside them still fails the item"    "1 1" "$(cc_case 1 "$V1" "$NOSPC")"
exp "an unrelated missing destination folder still fails"  "1 1" "$(cc_case 1 "$V2" "$UNREL")"
exp "a vanish-only log with another exit code still fails" "1 7" "$(cc_case 7 "$V1")"
unset -f cold_only_vanished cold_items debug rclone_stub backup_ColdCopy
rm -rf "$CCT"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
