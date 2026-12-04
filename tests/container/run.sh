#!/usr/bin/env bash
# L2: the AMI's life cycle in a Debian 13 container with systemd as PID 1 (make test-container).
#
#   boot 1  "bake":           installer -> smoke test -> security checks -> audit -> final cleanup,
#                             with a builder data volume (loop A, linked as /dev/sdf)
#   boot 2  failed first boot: no data volume, a payload with a dangling binding
#   boot 3  first boot:        a blank data volume (loop B), the rendered demo definitions
#   boot 4  reboot:            same filesystem, marker skip, users unchanged
#   then:   ordering, AMQP/HTTP permissions, re-apply, negative data-volume cases, sandbox score
#
# Safety:
#   - NOT --privileged (see Containerfile): only CAP_SYS_ADMIN and the loop devices named in
#     L2_LOOPS. Before any scenario, the container must show no other block device.
#   - The loop devices are host-global: each must be unbound before the run, and is unbound
#     again on exit, only if it is still bound to this harness's image file.
#   - One container (prjrmq-l2), no published ports; refuses if any prjrmq- container exists.
#   - Passwords are generated per run and never written outside build/l2 (0600, gitignored).
# Needs network (apt) and docker. Evidence and the journal land in build/l2/.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# shellcheck source=tools/versions.env
. tools/versions.env

NAME=prjrmq-l2
IMAGE=prjrmq-l2:local
OUT=build/l2
IN=/w/tests/container/in
DISKS=/srv/prjrmq-disks
read -ra LOOPS <<<"${L2_LOOPS:-loop5 loop6 loop7}"
[ "${#LOOPS[@]}" -eq 3 ] || { echo "L2_LOOPS must name 3 loop devices" >&2; exit 2; }
LOOP_A=/dev/${LOOPS[0]} LOOP_B=/dev/${LOOPS[1]} LOOP_C=/dev/${LOOPS[2]}
RMQ_V=$(sed -n 's/^rabbitmq_version *= *"\(.*\)"/\1/p' images/rabbitmq-debian13/common.pkrvars.hcl)
ERL_V=$(sed -n 's/^erlang_version *= *"\(.*\)"/\1/p' images/rabbitmq-debian13/common.pkrvars.hcl)

say() { printf '\n=== %s\n' "$*"; }
die() {
  echo "run.sh: FAIL: $*" >&2
  exit 1
}

# ── Pre-flight ─────────────────────────────────────────────────────────────────────────────
others=$(docker ps -a --filter name='^prjrmq-' --format '{{.Names}}')
[ -z "$others" ] || die "a prjrmq- container exists already (one at a time): $others"
for l in "${LOOPS[@]}"; do
  [ -b "/dev/$l" ] || die "/dev/$l does not exist on this host"
  [ ! -e "/sys/block/$l/loop/backing_file" ] || die "/dev/$l is in use on this host; set L2_LOOPS"
done
mkdir -p "$OUT"
chmod 0700 "$OUT"

# ── Throw-away credentials and payloads, rendered by rmqdefs (phase 005) ───────────────────
pw() { python3 -c 'import secrets; print(secrets.token_urlsafe(18))'; }
USERA_PASSWORD=$(pw) USERB_PASSWORD=$(pw) USERC_PASSWORD=$(pw) USERB_PASSWORD_NEW=$(pw)
export USERA_PASSWORD USERB_PASSWORD USERC_PASSWORD USERB_PASSWORD_NEW
unset USERADMIN_PASSWORD
uv run --frozen rmqdefs render definitions/definitions.template.json -o "$OUT/definitions.json"
USERB_PASSWORD=$USERB_PASSWORD_NEW uv run --frozen rmqdefs render definitions/definitions.template.json \
  -o "$OUT/definitions-rotated.json"
# A binding whose source exists nowhere: the bootstrap must refuse the whole document.
jq '.bindings += [{"source": "orders.missing", "vhost": "demo", "destination": "orders.audit",
  "destination_type": "queue", "routing_key": "x", "arguments": {}}]' "$OUT/definitions.json" \
  >"$OUT/definitions-dangling.json"
chmod 0600 "$OUT"/definitions*.json

# ── Container ──────────────────────────────────────────────────────────────────────────────
cleanup() {
  local rc=$? l back
  if docker inspect "$NAME" >/dev/null 2>&1; then
    docker exec "$NAME" journalctl --no-pager -o short-monotonic >"$OUT/journal.txt" 2>&1 || true
    docker cp "$NAME:/srv/l2-evidence/." "$OUT/evidence" >/dev/null 2>&1 || true
    for l in "${LOOPS[@]}"; do
      back=$(docker exec "$NAME" losetup -nO BACK-FILE "/dev/$l" 2>/dev/null || true)
      if [[ $back == "$DISKS/"* ]]; then
        docker exec "$NAME" losetup -d "/dev/$l" || true
      fi
    done
    docker rm -f "$NAME" >/dev/null
  fi
  for l in "${LOOPS[@]}"; do
    if [ -e "/sys/block/$l/loop/backing_file" ]; then
      echo "run.sh: WARNING: /dev/$l is still bound ($(cat "/sys/block/$l/loop/backing_file")): it is freed when WSL/the host restarts" >&2
    fi
  done
  exit "$rc"
}
trap cleanup EXIT
# EXIT traps do not run on a signal: turn INT/TERM (Ctrl-C, `timeout`) into an exit, so the
# container and the loop devices are always cleaned up (found when a hung run was killed).
trap 'exit 130' INT
trap 'exit 143' TERM

say "image"
docker build -q --build-arg DEBIAN_IMAGE="$DEBIAN_IMAGE" -t "$IMAGE" -f tests/container/Containerfile tests/container >/dev/null
devices=(--device /dev/loop-control)
for l in "${LOOPS[@]}"; do devices+=(--device "/dev/$l"); done
docker run -d --name "$NAME" --hostname rmq-l2 --memory 2g \
  --cap-add SYS_ADMIN --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
  --cgroupns=private --tmpfs /run --tmpfs /run/lock -e container=docker \
  "${devices[@]}" -v "$PWD:/w:ro" "$IMAGE" >/dev/null

in_c() { docker exec "$NAME" "$@"; }
# Runs an in-container scenario; the named variables are passed by NAME (-e VAR), so their
# values never appear in a command line.
scenario() { # <script> [VAR...]
  local script=$1 env=() v
  shift
  for v in "$@"; do env+=(-e "$v"); done
  say "$script"
  # The time limit runs INSIDE the container: killing `docker exec` leaves the process running.
  docker exec "${env[@]}" -e RABBITMQ_VERSION="$RMQ_V" -e ERLANG_VERSION="$ERL_V" \
    -e LOOP_A="$LOOP_A" -e LOOP_B="$LOOP_B" -e LOOP_C="$LOOP_C" "$NAME" \
    timeout --kill-after=10 "${L2_SCENARIO_TIMEOUT:-900}" "$IN/$script"
}
booted() {
  local s
  s=$(docker exec "$NAME" systemctl is-system-running 2>/dev/null || true)
  [[ $s == running || $s == degraded ]]
}
wait_boot() {
  local i
  for ((i = 0; i < 90; i++)); do
    if booted; then return 0; fi
    sleep 2
  done
  die "the container did not finish booting"
}
reboot() {
  say "reboot"
  docker restart -t 60 "$NAME" >/dev/null
  wait_boot
}
put_payload() { # <host file>
  docker cp "$1" "$NAME:/etc/rmq-ami/definitions.json"
  in_c sh -c 'chown root:root /etc/rmq-ami/definitions.json && chmod 0600 /etc/rmq-ami/definitions.json'
}

wait_boot
# THE GUARD: no block device but ours, so nothing in this run can touch a host disk.
blocks=$(in_c find /dev -type b | sort)
want=$(printf '%s\n' "$LOOP_A" "$LOOP_B" "$LOOP_C" | sort)
[ "$blocks" = "$want" ] || die "unexpected block devices in the container: ${blocks//$'\n'/ }"
echo "block devices in the container: ${blocks//$'\n'/ } (ours only)"

# ── Boot 1: the bake ───────────────────────────────────────────────────────────────────────
# Sparse files. 8G: disk_free_limit is 2GB, and a 2G volume put the broker in a disk alarm that
# blocked every publisher (a hang, found in the first L2 run).
in_c sh -c "mkdir -p $DISKS /srv/l2-evidence && truncate -s 8G $DISKS/a.img $DISKS/b.img $DISKS/c.img"
in_c losetup "$LOOP_A" "$DISKS/a.img"
in_c ln -sf "$LOOP_A" /dev/sdf # what amazon-ec2-utils' udev rule does on EC2 (no udev here)
scenario 10-bake.sh
in_c losetup -d "$LOOP_A" # the builder's volume is not part of the AMI
in_c rm -f /dev/sdf "$DISKS/a.img"

# ── Boot 2: a failed first boot (no data volume, bad payload) ──────────────────────────────
in_c mkdir -p /etc/rmq-ami
put_payload "$OUT/definitions-dangling.json"
in_c sed -i 's/^RMQ_DATA_WAIT_SECONDS=.*/RMQ_DATA_WAIT_SECONDS=5/' /etc/default/rmq-data-volume
reboot
scenario 20-failed-first-boot.sh

# ── Boot 3: the real first boot of a node ──────────────────────────────────────────────────
in_c losetup "$LOOP_B" "$DISKS/b.img"
in_c sed -i -e "s|^RMQ_DATA_DEVICE=.*|RMQ_DATA_DEVICE=$LOOP_B|" \
  -e 's/^RMQ_DATA_VOLUME_REQUIRED=.*/RMQ_DATA_VOLUME_REQUIRED=true/' /etc/default/rmq-data-volume
put_payload "$OUT/definitions.json"
reboot
scenario 30-first-boot.sh USERA_PASSWORD USERB_PASSWORD USERC_PASSWORD

# ── Boot 4: reboot idempotency ─────────────────────────────────────────────────────────────
scenario 40-before-reboot.sh
reboot
scenario 41-after-reboot.sh USERA_PASSWORD

# ── On the running node ────────────────────────────────────────────────────────────────────
scenario 50-ordering.sh
put_payload "$OUT/definitions-rotated.json"
scenario 60-reapply.sh USERB_PASSWORD USERB_PASSWORD_NEW
scenario 70-data-volume-negatives.sh
scenario 80-sandbox.sh

say "PASS: every L2 scenario (evidence and journal in $OUT/)"
