#!/usr/bin/env bats
# installers/rabbitmq/files/rmq-definitions-bootstrap.sh against a fake broker (fixtures/fake-rabbitmq),
# with IMDS (curl) and the AWS CLI stubbed. No network, no AWS.

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper


setup() {
  init_stubs
  SCRIPT="$REPO_ROOT/installers/rabbitmq/files/rmq-definitions-bootstrap.sh"
  DEMO="$REPO_ROOT/tests/bats/fixtures/definitions-demo.json"
  export FAKE_RMQ="$BATS_TEST_TMPDIR/broker"
  mkdir -p "$FAKE_RMQ" "$BATS_TEST_TMPDIR/state"
  echo guest >"$FAKE_RMQ/users"
  printf '*\t%s\n' "" amq.direct amq.topic >"$FAKE_RMQ/exchanges"
  : >"$FAKE_RMQ/queues"
  ln -s "$REPO_ROOT/tests/bats/fixtures/fake-rabbitmq" "$STUB_BIN/rabbitmqctl"
  ln -s "$REPO_ROOT/tests/bats/fixtures/fake-rabbitmq" "$STUB_BIN/rabbitmq-diagnostics"
  export RMQ_DEFAULTS_FILE="$BATS_TEST_TMPDIR/defaults"
  cat >"$RMQ_DEFAULTS_FILE" <<EOT
RMQ_STATE_DIR=$BATS_TEST_TMPDIR/state
RMQ_DEFINITIONS_FILE=$BATS_TEST_TMPDIR/definitions.json
RMQ_SECRET_TAG=RabbitMQDefinitionsSecret
RMQ_BROKER_WAIT_SECONDS=10
RMQ_IMPORT_TIMEOUT=10
EOT
  export IMDS_TAG="" DESCRIBE_TAG=None SECRET_JSON=""
  make_stub _ curl '
url=${*: -1}
case $url in
  */api/token) echo tok ;;
  */meta-data/instance-id) echo i-0123456789abcdef0 ;;
  */placement/region) echo eu-west-1 ;;
  */tags/instance/*) [ -n "$IMDS_TAG" ] || exit 22; echo "$IMDS_TAG" ;;
  *) exit 22 ;;
esac'
  make_stub _ aws '
case "$*" in
  *"ec2 describe-tags"*) echo "$DESCRIBE_TAG" ;;
  *"secretsmanager get-secret-value"*) [ -n "$SECRET_JSON" ] || exit 255; cat "$SECRET_JSON" ;;
  *) exit 99 ;;
esac'
  for t in chown sleep; do make_stub _ "$t" ':'; done
  export PATH="$STUB_BIN:$PATH"
  MARKER="$BATS_TEST_TMPDIR/state/.rmq-bootstrap-done"
}

with_file() { cp "${1:-$DEMO}" "$BATS_TEST_TMPDIR/definitions.json"; }
payload() { jq "$1" "$DEMO" >"$BATS_TEST_TMPDIR/definitions.json"; }
broker_calls() { cat "$FAKE_RMQ/calls" 2>/dev/null || true; }

@test "bare definitions from the file: imported, waited for, guest deleted, marker written" {
  with_file
  run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "payload form: bare"
  assert_output --partial "definitions imported"
  assert_output --partial "deleting the default guest user"
  run cat "$FAKE_RMQ/users"
  refute_line guest
  assert_line userA
  assert_file_exist "$MARKER"
}

@test "the payload and the hashes are never printed" {
  with_file
  run "$SCRIPT" --source=file
  assert_success
  refute_output --partial "FAKE-HASH"
  refute_output --partial "password_hash"
}

@test "the staged file is under the state dir, 0400, and removed afterwards" {
  with_file
  run "$SCRIPT" --source=file
  assert_success
  run cat "$STUB_BIN/chown.calls"
  assert_line --regexp "^rabbitmq:rabbitmq $BATS_TEST_TMPDIR/state/\.import-definitions\.[A-Za-z0-9]{6}$"
  run stat -c %a "$FAKE_RMQ/imported.json.mode"
  assert_output 400
  run find "$BATS_TEST_TMPDIR/state" -name '.import-definitions.*'
  assert_output ""
}

@test "the wrapped form is unwrapped" {
  jq '{definitions: .}' "$DEMO" >"$BATS_TEST_TMPDIR/definitions.json"
  run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "payload form: wrapped"
  run jq -r '.users[0].name' "$FAKE_RMQ/imported.json"
  assert_output userA
}

@test "the marker makes it a no-op; --force (and bare 'true') runs again" {
  with_file
  touch "$MARKER"
  run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "nothing to do"
  assert_equal "$(broker_calls)" ""
  run "$SCRIPT" true --source=file
  assert_success
  assert_output --partial "definitions imported"
}

@test "an invalid --source or argument dies before anything else" {
  run "$SCRIPT" --source=imds
  assert_failure 1
  assert_output --partial "invalid --source"
  run "$SCRIPT" --bogus
  assert_failure 1
  assert_equal "$(broker_calls)" ""
}

@test "secret: name from the IMDS instance tag" {
  IMDS_TAG=rmq/demo SECRET_JSON=$DEMO run "$SCRIPT" --source=secret
  assert_success
  assert_output --partial "payload source: secretsmanager:rmq/demo"
  run cat "$STUB_BIN/aws.calls"
  assert_output --partial "--cli-connect-timeout 5 --cli-read-timeout 10 secretsmanager get-secret-value --region eu-west-1 --secret-id rmq/demo"
  refute_output --partial "describe-tags"
}

@test "secret: falls back to ec2:DescribeTags when IMDS has no tags" {
  DESCRIBE_TAG=rmq/demo SECRET_JSON=$DEMO run "$SCRIPT" --source=secret
  assert_success
  assert_output --partial "falling back to ec2:DescribeTags"
  assert_output --partial "secretsmanager:rmq/demo"
}

@test "secret: no tag anywhere dies, and nothing is imported" {
  run "$SCRIPT" --source=secret
  assert_failure 1
  assert_output --partial "RabbitMQDefinitionsSecret is not set"
  refute_output --partial "import_definitions"
  assert_file_not_exist "$MARKER"
}

@test "auto: file first, then the secret" {
  IMDS_TAG=rmq/demo SECRET_JSON=$DEMO run "$SCRIPT"
  assert_success
  assert_output --partial "secretsmanager:rmq/demo"
  with_file
  rm -f "$MARKER"
  run "$SCRIPT"
  assert_output --partial "payload source: file:"
}

@test "auto: a file that is not a definitions document falls through to the secret" {
  echo '{"hello": "world"}' >"$BATS_TEST_TMPDIR/definitions.json"
  IMDS_TAG=rmq/demo SECRET_JSON=$DEMO run "$SCRIPT"
  assert_success
  assert_output --partial "is not a definitions document"
  assert_output --partial "secretsmanager:rmq/demo"
}

@test "plaintext users (no password_hash) are refused before any import" {
  echo '{"users":[{"name":"x","password":"secret"}],"vhosts":[{"name":"/"}]}' >"$BATS_TEST_TMPDIR/definitions.json"
  run "$SCRIPT" --source=file
  assert_failure 1
  assert_output --partial "no password_hash"
  refute_output --partial "secret\""
  run grep -c import_definitions "$FAKE_RMQ/calls"
  assert_output 0
}

@test "an md5 user is refused" {
  payload '.users[0].hashing_algorithm = "rabbit_password_hashing_md5"'
  run "$SCRIPT" --source=file
  assert_failure 1
  assert_output --partial "rabbit_password_hashing_md5"
}

@test "no users in the payload and only guest on the broker: refused" {
  payload 'del(.users) | del(.permissions)'
  run "$SCRIPT" --source=file
  assert_failure 1
  assert_output --partial "no users"
}

@test "a dangling binding dies and NO import is attempted" {
  payload '.bindings[0].destination = "nope"'
  run "$SCRIPT" --source=file
  assert_failure 1
  assert_output --partial "queue:demo/nope"
  run grep -c import_definitions "$FAKE_RMQ/calls"
  assert_output 0
}

@test "a queue of the same name in ANOTHER vhost does not satisfy a binding" {
  printf '/\torders.audit\n' >"$FAKE_RMQ/queues"
  payload '.queues = []'
  run "$SCRIPT" --source=file
  assert_failure 1
  assert_output --partial "queue:demo/orders.audit"
}

@test "topology in a non-default vhost is waited for in THAT vhost" {
  with_file
  FAKE_LAND_AFTER=1 run "$SCRIPT" --source=file
  assert_success
  run grep -c -- "-s list_queues -p demo name" "$FAKE_RMQ/calls"
  refute_output 0
}

@test "a binding onto an exchange that already exists on the broker is fine" {
  payload '.bindings[0].source = "amq.topic" | .exchanges = []'
  run "$SCRIPT" --source=file
  assert_success
}

@test "an unbound exchange is only a warning" {
  payload '.exchanges += [{"name": "orders.dlx", "vhost": "demo", "type": "fanout"}]'
  run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "WARNING: exchanges with no binding"
  assert_output --partial "demo/orders.dlx"
}

@test "internal_cluster_id is stripped before the import" {
  payload '.global_parameters = [{"name": "internal_cluster_id", "value": "rabbitmq-cluster-id-x"}, {"name": "cluster_name", "value": "old"}]'
  run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "dropping global parameter internal_cluster_id"
  assert_output --partial "cluster_name 'old'"
  run jq -r '[.global_parameters[].name] | join(",")' "$FAKE_RMQ/imported.json"
  assert_output cluster_name
}

@test "the asynchronous import lands after 3 polls: success" {
  with_file
  FAKE_LAND_AFTER=3 run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "definitions imported"
  assert_file_exist "$MARKER"
}

@test "an import that never lands: dies, guest kept, NO marker" {
  with_file
  FAKE_LAND_AFTER=never run "$SCRIPT" --source=file
  assert_failure 1
  assert_output --partial "did not complete within 10s"
  assert_output --partial "users: userA userB"
  run cat "$FAKE_RMQ/users"
  assert_line guest
  assert_file_not_exist "$MARKER"
}

@test "a re-apply waits for the NEW password hash, not just for the user to exist" {
  # The users and topology are already there, with userB's OLD hash (a rotation).
  with_file
  run "$SCRIPT" --source=file
  assert_success
  jq '(.users[] | select(.name == "userB") | .password_hash) = "NEW-FAKE-HASH"' "$DEMO" \
    >"$BATS_TEST_TMPDIR/definitions.json"
  rm -f "$FAKE_RMQ/polls"
  FAKE_LAND_AFTER=never run "$SCRIPT" --force --source=file
  assert_failure 1
  assert_output --partial "still missing: passwords: userB"
  refute_output --partial "NEW-FAKE-HASH"
  rm -f "$FAKE_RMQ/polls"
  FAKE_LAND_AFTER=3 run "$SCRIPT" --force --source=file
  assert_success
  assert_output --partial "definitions imported"
  run awk -F '\t' '$1 == "userB" {print $2}' "$FAKE_RMQ/hashes"
  assert_output NEW-FAKE-HASH
}

@test "a topology-only payload keeps the existing accounts (and removes guest)" {
  printf '%s\n' guest admin0 >"$FAKE_RMQ/users"
  payload 'del(.users) | del(.permissions)'
  run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "keeping the accounts already on the broker"
  assert_output --partial "deleting the default guest user"
  run cat "$FAKE_RMQ/users"
  assert_output admin0
}

@test "guest is kept when no other account exists after the import" {
  payload '.users = [{"name": "guest", "password_hash": "eA==", "hashing_algorithm": "rabbit_password_hashing_sha256", "tags": []}] | del(.permissions)'
  run "$SCRIPT" --source=file
  assert_success
  assert_output --partial "WARNING: keeping guest"
  run cat "$FAKE_RMQ/users"
  assert_output guest
}

@test "a broker that never becomes ready dies without importing" {
  with_file
  FAKE_RUNNING_RC=69 run "$SCRIPT" --source=file
  assert_failure 1
  assert_output --partial "did not become ready"
  run grep -c import_definitions "$FAKE_RMQ/calls"
  assert_output 0
}
