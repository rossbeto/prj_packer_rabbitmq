# Definitions

`definitions.template.json` is a RabbitMQ definitions document in the **bare** export format, the
format `rabbitmqctl export_definitions` writes. The only difference is that every `password_hash`
names an environment variable (`"@env:USERA_PASSWORD"`) instead of holding a hash.

`rmqdefs` (in `tools/rmqdefs`) renders the template:
- it reads each password from the environment and hashes it locally, the same way RabbitMQ does (`rabbit_password_hashing_sha256`);
- it writes `build/definitions.json` with mode 0600, then validates the result.

No plaintext password and no hash is ever committed: `definitions.json` is git-ignored. On first boot, the AMI imports the document from a file or from Secrets Manager (see `installers/rabbitmq/files/rmq-definitions-bootstrap.sh`).

## Demo topology (vhost `demo`)
| Kind | Name | Notes |
|---|---|---|
| exchange | `orders.events` | topic, durable |
| exchange | `orders.dlx` | fanout, durable, dead-letter exchange |
| queue | `orders.audit` | classic; TTL 2 h; dead-letters to `orders.dlx`; length capped by a policy |
| queue | `orders.billing` | quorum |
| queue | `orders.dead-letter` | classic, `x-max-length` 100000 |
| binding | `orders.events` → `orders.audit` | `orders.#` |
| binding | `orders.events` → `orders.billing` | `orders.*.paid` |
| binding | `orders.dlx` → `orders.dead-letter` | (fanout) |
| policy | `orders-length-limit` | `^orders\.audit$`, `max-length` 100000, queues |

## Users and permissions (least privilege)
| User | Tags | configure | write | read | Role |
|---|---|---|---|---|---|
| `userA` | | `^$` | `^orders\.events$` | `^$` | publisher: publishes to `orders.events` only |
| `userB` | | `^$` | `^$` | `^orders\.(audit\|billing)$` | consumer of the two work queues |
| `userC` | `monitoring` | `^$` | `^$` | `^$` | read-only monitoring through the management API |
| `userAdmin` | `administrator` | `.*` | `.*` | `.*` | **optional**: rendered only if `USERADMIN_PASSWORD` is set |

These permissions were checked on a real 4.0.5 broker (`make test-container`):
- userC's permission entry (`^$` on all three) is needed, not decoration. With it, the monitoring user lists the queues of `demo`. With no entry for the vhost, the same API call returns 401.
- A user without a management tag (userA) gets 401 from the management API.
- The management API listens on `127.0.0.1` only, so reach it through an SSM port forward.

The topology is declared here, so applications never need `configure`. A client that declares with `passive=true` (to check that an object exists) needs no configure permission. That case is not tested here yet; see UNVERIFIED in the plan.

## Render
```bash
read -rs USERA_PASSWORD && export USERA_PASSWORD   # likewise USERB_, USERC_ (and USERADMIN_)
make defs                # build/definitions.json, mode 0600, then rmqdefs validate
```
- A missing or empty variable fails the render and writes nothing.
- An optional user whose variable is unset is dropped, together with its permissions.
- Take the passwords from your password manager. Never put them on a command line: argv is visible to every local user. For the same reason, `rmqdefs hash` reads from stdin or from `--password-env VAR`.

## Validate and review
```bash
uv run rmqdefs validate build/definitions.json              # errors exit 1, one line each
uv run rmqdefs validate --strict build/definitions.json     # warnings fail too
uv run rmqdefs diff old.json build/definitions.json         # what an upload would change
```

The validator refuses a document that has any of the following (the same classes the first-boot bootstrap refuses, caught before upload):
- a leftover `@env:`;
- a user without a hash;
- md5 or an unknown hashing algorithm;
- a `guest` user;
- `internal_cluster_id`;
- a permission for an unknown user or vhost;
- a binding to an object that does not exist (unless `--allow-external`);
- `.*`/`.*`/`.*` for a user without the `administrator` tag;
- `ha-*` policy keys: classic mirroring is gone in 4.x.

It **warns** on:
- `cluster_name`;
- unknown top-level keys;
- a classic queue with no TTL or length limit, from its arguments or from a matching policy.

`diff` prints `+`, `-` and `~` lines. A changed hash shows as `password rotated`; hashes are never printed.

## Upload (a human, with their own credentials)
```bash
make defs-upload SECRET=<secret id or ARN>
```
- It refuses without `SECRET`, without `build/definitions.json`, or without working AWS credentials.
- It re-validates with `--strict` first, prints the command, and then runs `aws secretsmanager put-secret-value`.
- Agents and CI never run it.

## Rotate a password
1. Export the new password(s) and run `make defs`.
2. Review with `rmqdefs diff <previous render> build/definitions.json`: it should list only `~ user …: password rotated`.
3. Run `make defs-upload SECRET=…`.
4. Apply it on the running nodes through the SSM document: `rmq-definitions-bootstrap.sh --force --source=secret`.
5. Delete `build/definitions.json` when you are done.

## Alternatives
- **sha512:** set `"hashing_algorithm": "rabbit_password_hashing_sha512"` on a user. `rmqdefs` hashes accordingly, and the broker accepts both.
- **Other secret stores:** SSM Parameter Store (SecureString) or Vault would also work. They need a matching source in the bootstrap script, which reads only a file or Secrets Manager today.
- **No local passwords at all:** OAuth 2.0 / OIDC through `rabbitmq_auth_backend_oauth2`. Placeholders only in this project, since the identity provider is environment-specific.
