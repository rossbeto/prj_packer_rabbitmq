#!/usr/bin/env bash
# Apply a RabbitMQ definitions document: users (password HASHES), vhosts, permissions, policies,
# exchanges, queues, bindings. First boot via rmq-definitions-bootstrap.service; on demand via
# the SSM document (D-45):  rmq-definitions-bootstrap.sh --force --source=secret
#
#   --force | true     run even if the done marker exists (bare true/false: SSM {{ force }})
#   --source=auto      file, then secret (default)
#   --source=file      $RMQ_DEFINITIONS_FILE (tests and break-glass)
#   --source=secret    Secrets Manager; the secret's name is the instance tag $RMQ_SECRET_TAG
#   --file=PATH        payload file for --source=file/auto
#
# Payload forms (detected in this ORDER; see payload_form):
#   wrapped  {"definitions": {...}}
#   bare     the document exactly as `rabbitmqctl export_definitions` writes it (preferred)
# Plaintext passwords are not a supported form (D-42), and the instance user-data is not a source:
# user-data is readable by anything that can reach IMDS or call DescribeInstanceAttribute (D-41).
#
# Never prints the payload or any password hash. Adapted from the reference RabbitMQ image.
set -euo pipefail

DEFAULTS_FILE=${RMQ_DEFAULTS_FILE:-/etc/default/rmq-ami}
IMDS_ENDPOINT=${IMDS_ENDPOINT:-http://169.254.169.254}

log() { echo "rmq-definitions-bootstrap: $*" >&2; }
die() {
  echo "rmq-definitions-bootstrap: ERROR: $*" >&2
  exit 1
}

load_defaults() {
  if [ -f "$DEFAULTS_FILE" ]; then
    # shellcheck source=/dev/null
    . "$DEFAULTS_FILE"
  fi
  STATE_DIR=${RMQ_STATE_DIR:-/var/lib/rabbitmq}
  DONE_MARKER=$STATE_DIR/.rmq-bootstrap-done
  SECRET_TAG=${RMQ_SECRET_TAG:-RabbitMQDefinitionsSecret}
  DEFS_FILE=${RMQ_DEFINITIONS_FILE:-/etc/rmq-ami/definitions.json}
  BROKER_WAIT=${RMQ_BROKER_WAIT_SECONDS:-90}
  IMPORT_TIMEOUT=${RMQ_IMPORT_TIMEOUT:-120}
}

# ── IMDSv2 ───────────────────────────────────────────────────────────────────
IMDS_TOKEN=""
imds() {
  if [ -z "$IMDS_TOKEN" ]; then
    IMDS_TOKEN=$(curl -fsS --max-time 2 -X PUT "$IMDS_ENDPOINT/latest/api/token" \
      -H "X-aws-ec2-metadata-token-ttl-seconds: 300" 2>/dev/null || true)
  fi
  curl -fsS --max-time 2 -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" \
    "$IMDS_ENDPOINT/latest/$1" 2>/dev/null || true
}

# Without a route to the API (no NAT, no VPC endpoint) the CLI HANGS instead of failing (L-30).
aws_() { aws --cli-connect-timeout 5 --cli-read-timeout 10 "$@"; }

# ── Payload ──────────────────────────────────────────────────────────────────
TOPOLOGY_KEYS='has("vhosts") or has("queues") or has("exchanges") or has("bindings")
  or has("permissions") or has("policies") or has("parameters") or has("topic_permissions")
  or has("global_parameters")'

# wrapped | bare | invalid. The order is the point (L-29): a bare export also has "users", so a
# users-first test once routed exports to a plaintext branch and created blank-password,
# wide-open users while dropping all topology.
payload_form() {
  if jq -e 'type == "object" and has("definitions")' >/dev/null 2>&1 <<<"$1"; then
    echo wrapped
  elif jq -e "type == \"object\" and (($TOPOLOGY_KEYS)
      or (has(\"users\") and any(.users[]?; has(\"password_hash\"))))" >/dev/null 2>&1 <<<"$1"; then
    echo bare
  else
    echo invalid
  fi
}

PAYLOAD="" PAYLOAD_SOURCE=""

try_file() {
  if [ ! -f "$DEFS_FILE" ]; then
    log "no $DEFS_FILE"
    return 1
  fi
  local content
  content=$(cat "$DEFS_FILE")
  # Not a definitions document: fall through to the next source (auto), as the reference did.
  if [ "$(payload_form "$content")" = invalid ]; then
    log "$DEFS_FILE is not a definitions document"
    return 1
  fi
  PAYLOAD=$content
  PAYLOAD_SOURCE="file:$DEFS_FILE"
}

try_secret() {
  local iid region name
  iid=$(imds meta-data/instance-id)
  region=$(imds meta-data/placement/region)
  if [ -z "$iid" ] || [ -z "$region" ]; then
    log "IMDS gave no instance-id/region (not on EC2, or IMDS unreachable)"
    return 1
  fi
  # IMDS instance tags first (needs instance_metadata_tags = enabled; no IAM), then DescribeTags.
  name=$(imds "meta-data/tags/instance/${SECRET_TAG}")
  if [ -z "$name" ]; then
    log "instance tags not in IMDS; falling back to ec2:DescribeTags"
    name=$(aws_ ec2 describe-tags --region "$region" \
      --filters "Name=resource-id,Values=${iid}" "Name=key,Values=${SECRET_TAG}" \
      --query 'Tags[0].Value' --output text 2>/dev/null || true)
    [ "$name" = "None" ] && name=""
  fi
  if [ -z "$name" ]; then
    log "the instance tag ${SECRET_TAG} is not set"
    return 1
  fi
  if ! PAYLOAD=$(aws_ secretsmanager get-secret-value --region "$region" \
    --secret-id "$name" --query SecretString --output text); then
    log "could not read the secret $name"
    return 1
  fi
  PAYLOAD_SOURCE="secretsmanager:$name"
}

# A hint only: this unit never waits for cloud-init (see the unit file).
hint_cloud_init() {
  command -v cloud-init >/dev/null 2>&1 || return 0
  local st
  st=$(cloud-init status 2>/dev/null || true)
  case $st in
    *running* | *"not run"*)
      log "HINT: cloud-init reports '$st': a file written by user-data may not exist yet."
      log "HINT: re-run with --source=file once cloud-init is done, or use the secret."
      ;;
  esac
}

rmq_users() { rabbitmqctl -q list_users --formatter json | jq -r '.[].user'; }
# "name<TAB>password_hash" of the broker's users. Captured and compared only, never printed.
rmq_user_hashes() {
  local out
  out=$(rabbitmqctl -q export_definitions -)
  jq -r '(.users // [])[] | "\(.name)\t\(.password_hash // "")"' <<<"$out"
}

# Exchanges and queues are per vhost, so they are compared as "vhost<TAB>name" keys. (The
# reference listed only the default vhost "/": topology in any other vhost never "landed" and
# bindings into it were not checked against the broker. Found against a real 4.0.5 broker.)
# -s = silent: no "name" table header (-q alone still prints it).
payload_keys() { # <exchanges|queues> <defs>
  jq -r --arg k "$1" '(.[$k] // [])[] | "\(.vhost // "/")\t\(.name)"' <<<"$2"
}
payload_vhosts() {
  jq -r '[(.exchanges, .queues, .bindings // [])[]? | .vhost // "/"] | unique[]' <<<"$1"
}
broker_keys() { # <exchanges|queues> <defs>: the broker's objects in the vhosts the payload uses
  local vh names
  while IFS= read -r vh; do
    [ -n "$vh" ] || continue
    names=$(rabbitmqctl -s "list_$1" -p "$vh" name)
    while IFS= read -r n; do
      # an `if`, not `[ ] && ...`: a false test as the loop's last command fails the function
      if [ -n "$n" ]; then printf '%s\t%s\n' "$vh" "$n"; fi
    done <<<"$names"
  done <<<"$(payload_vhosts "$2")"
}

# ── Validation: BEFORE touching the broker ───────────────────────────────────
validate() {
  local defs=$1 n have_x have_q dangling="" vh src dst dtype unbound

  # Every user must carry a password hash, and not an md5 one (D-42): an export from an old
  # broker may still hold rabbit_password_hashing_md5, and a user without a hash would be
  # created without a usable password.
  if jq -e '(.users // []) | any(.password_hash == null or .password_hash == "")' >/dev/null <<<"$defs"; then
    die "a user in the payload has no password_hash (plaintext passwords are not accepted)"
  fi
  if jq -e '(.users // []) | any(.hashing_algorithm == "rabbit_password_hashing_md5")' >/dev/null <<<"$defs"; then
    die "a user in the payload uses rabbit_password_hashing_md5; regenerate it with sha256 (scripts/rmqdefs)"
  fi

  # This runs once, at first boot: a payload with no users would leave only guest.
  n=$(jq '(.users // []) | length' <<<"$defs")
  if [ "$n" -eq 0 ]; then
    if [ -z "$(rmq_users | grep -vx guest || true)" ]; then
      die "the payload provisions no users and the broker has none but guest; refusing"
    fi
    log "the payload has no users; keeping the accounts already on the broker"
  fi

  # Every binding must resolve against the payload OR the broker (an incremental payload may
  # bind onto an existing exchange). import_definitions would fail too, but half-applied.
  have_x=$({ payload_keys exchanges "$defs"; broker_keys exchanges "$defs"; } | sort -u)
  have_q=$({ payload_keys queues "$defs"; broker_keys queues "$defs"; } | sort -u)
  while IFS=$'\t' read -r vh src dst dtype; do
    # "" is the default exchange: always present in every vhost.
    if [ -n "$src" ] && ! grep -qxF -- "$vh"$'\t'"$src" <<<"$have_x"; then
      dangling+=" source-exchange:$vh/$src"
    fi
    if [ "$dtype" = queue ]; then
      grep -qxF -- "$vh"$'\t'"$dst" <<<"$have_q" || dangling+=" queue:$vh/$dst"
    else
      grep -qxF -- "$vh"$'\t'"$dst" <<<"$have_x" || dangling+=" exchange:$vh/$dst"
    fi
  done < <(jq -r '(.bindings // [])[] | [(.vhost // "/"), .source, .destination, .destination_type] | @tsv' <<<"$defs")
  if [ -n "$dangling" ]; then
    die "bindings reference objects in neither the payload nor the broker:$dangling"
  fi

  # Not fatal (a dead-letter exchange may have no binding yet), but an unbound exchange
  # discards every publish silently.
  unbound=$(jq -r '((.bindings // []) | map("\(.vhost // "/")/\(.source)")) as $b
    | (.exchanges // [])[] | "\(.vhost // "/")/\(.name)" | select(. as $k | ($b | index($k)) == null)' <<<"$defs")
  if [ -n "$unbound" ]; then
    log "WARNING: exchanges with no binding (publishes to them are dropped): $(tr '\n' ' ' <<<"$unbound")"
  fi
}

# Names in the payload that the broker does not show yet ("" when everything landed).
# "passwords": users whose CURRENT hash on the broker is not the payload's. On a re-apply
# (--force, a rotation) every user already exists, so existence alone "lands" at once, before
# the asynchronous import has written the new hash (found by L2: the new password was refused
# right after "definitions imported"). Only names are reported, never hashes.
missing_objects() {
  local defs=$1 kind want have miss out=""
  for kind in exchanges queues users passwords; do
    if [ "$kind" = users ]; then
      want=$(jq -r '(.users // [])[].name' <<<"$defs" | sort -u)
      [ -n "$want" ] || continue
      have=$(rmq_users | sort -u)
    elif [ "$kind" = passwords ]; then
      want=$(jq -r '(.users // [])[] | select(.password_hash) | "\(.name)\t\(.password_hash)"' <<<"$defs" | sort -u)
      [ -n "$want" ] || continue
      have=$(rmq_user_hashes | sort -u)
      miss=$(comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$have") | cut -f1)
      [ -z "$miss" ] || out+=" passwords: $(tr '\n' ' ' <<<"$miss")"
      continue
    else
      want=$(payload_keys "$kind" "$defs" | sort -u)
      [ -n "$want" ] || continue
      have=$(broker_keys "$kind" "$defs" | sort -u)
    fi
    miss=$(comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$have"))
    [ -z "$miss" ] || out+=" $kind: $(tr '\t\n' '/ ' <<<"$miss")"
  done
  printf '%s' "$out"
}

main() {
  local force=0 source=auto file_override="" arg
  for arg in "$@"; do
    case $arg in
      --force | true) force=1 ;;
      false) force=0 ;;
      --source=*) source=${arg#*=} ;;
      --file=*) file_override=${arg#*=} ;;
      "") ;;
      *) die "unknown argument: $arg" ;;
    esac
  done
  case $source in auto | file | secret) ;; *) die "invalid --source: $source (auto, file, secret)" ;; esac

  load_defaults
  [ -n "$file_override" ] && DEFS_FILE=$file_override

  if [ -f "$DONE_MARKER" ] && [ "$force" -eq 0 ]; then
    log "already bootstrapped and --force not given; nothing to do"
    return 0
  fi

  local i
  for ((i = 0; i < BROKER_WAIT; i += 5)); do
    rabbitmq-diagnostics --quiet check_running >/dev/null 2>&1 && break
    sleep 5
  done
  rabbitmq-diagnostics --quiet check_running >/dev/null 2>&1 || die "the broker did not become ready in ${BROKER_WAIT}s"

  case $source in
    file) try_file || die "--source=file but no payload at $DEFS_FILE" ;;
    secret) try_secret || die "--source=secret but no payload from Secrets Manager" ;;
    auto)
      if ! try_file && ! try_secret; then
        hint_cloud_init
        die "no payload: tried $DEFS_FILE and Secrets Manager (tag $SECRET_TAG)"
      fi
      ;;
  esac
  log "payload source: $PAYLOAD_SOURCE"

  local form defs
  form=$(payload_form "$PAYLOAD")
  log "payload form: $form"
  case $form in
    wrapped) defs=$(jq '.definitions' <<<"$PAYLOAD") ;;
    bare) defs=$(jq '.' <<<"$PAYLOAD") ;;
    *) die "the payload is not a definitions document (no topology and no hashed users)" ;;
  esac
  PAYLOAD=""

  # ── Sanitise: an export carries the exporting broker's identity ────────────
  if jq -e '(.global_parameters // []) | any(.name == "internal_cluster_id")' >/dev/null <<<"$defs"; then
    log "dropping global parameter internal_cluster_id (it names the exporting cluster)"
    defs=$(jq '.global_parameters |= map(select(.name != "internal_cluster_id"))' <<<"$defs")
  fi
  local cluster_name
  cluster_name=$(jq -r '(.global_parameters // []) | map(select(.name == "cluster_name")) | .[0].value // empty' <<<"$defs")
  if [ -n "$cluster_name" ]; then
    log "NOTE: the payload sets cluster_name '$cluster_name' (rename: rabbitmqctl set_cluster_name)"
  fi

  validate "$defs"

  # ── Stage and import ───────────────────────────────────────────────────────
  # The NODE (user rabbitmq) reads the file, not this script: root-owned 0640 fails. And not
  # /tmp: the broker's PrivateTmp=yes (D-21) gives it a different /tmp (L-28).
  local stage
  stage=$(mktemp "$STATE_DIR/.import-definitions.XXXXXX")
  # shellcheck disable=SC2064 # expand now: $stage is local
  trap "rm -f '$stage'" EXIT
  printf '%s\n' "$defs" >"$stage"
  chown rabbitmq:rabbitmq "$stage"
  chmod 0400 "$stage"
  log "importing: $(jq -r '[(.users//[]|length|"\(.) users"), (.vhosts//[]|length|"\(.) vhosts"),
    (.permissions//[]|length|"\(.) permissions"), (.exchanges//[]|length|"\(.) exchanges"),
    (.queues//[]|length|"\(.) queues"), (.bindings//[]|length|"\(.) bindings"),
    (.policies//[]|length|"\(.) policies")] | join(", ")' <<<"$defs")"
  rabbitmqctl import_definitions "$stage" >/dev/null

  # import_definitions is ASYNCHRONOUS ("Successfully started definition import"). Returning now
  # would keep guest (the new users are not there yet) and write the marker for an import that
  # may still fail, after which the unit never retries (L-28). Wait for the objects to land.
  log "import started; waiting up to ${IMPORT_TIMEOUT}s for it to land"
  local missing
  for ((i = 0; ; i += 2)); do
    missing=$(missing_objects "$defs")
    [ -z "$missing" ] && break
    if [ "$i" -ge "$IMPORT_TIMEOUT" ]; then
      die "the import did not complete within ${IMPORT_TIMEOUT}s; still missing:$missing"
    fi
    sleep 2
  done
  log "definitions imported"

  # ── guest: delete only when another account can still log in ───────────────
  local users others
  users=$(rmq_users)
  # Count non-empty names other than guest (an empty list is one empty line in a here-string).
  others=$(grep -cvx -e guest -e '' <<<"$users" || true)
  if [ "$others" -eq 0 ]; then
    log "WARNING: keeping guest: no other account exists"
  elif grep -qx guest <<<"$users"; then
    log "deleting the default guest user"
    rabbitmqctl -q delete_user guest
  fi

  touch "$DONE_MARKER"
  chown rabbitmq:rabbitmq "$DONE_MARKER"
  log "done (source: $PAYLOAD_SOURCE)"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
