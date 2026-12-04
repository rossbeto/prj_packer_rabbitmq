# prj_packer_rabbitmq: builds the AMI `packer-hardened-rabbitmq-ami`.
# `make ci` is exactly what .github/workflows/validate.yml runs. Nothing here talks to AWS.
SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
UV ?= uv
RUN := tools/run-in-container.sh
IMAGE_DIR := images/rabbitmq-debian13
GUARD := scripts/check-release-vars.sh
DEV_VARS := -var-file=common.pkrvars.hcl -var-file=dev.pkrvars.hcl
RELEASE_VARS := -var-file=common.pkrvars.hcl -var-file=release.pkrvars.hcl

.PHONY: help setup galaxy fmt lint lint-py lint-shell lint-packer lint-ansible lint-actions validate bake-dev bake-release test test-py test-bats test-container defs defs-upload forbidden-terms gitleaks ci clean

help: ## List the targets
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

setup: ## Install the Python dev tools (uv) and the git hooks
	$(UV) sync
	$(UV) run pre-commit install --hook-type pre-commit --hook-type commit-msg

fmt: ## Format Python and Packer files
	$(UV) run ruff format .
	$(UV) run ruff check --fix .
	if [ -d $(IMAGE_DIR) ]; then packer fmt $(IMAGE_DIR); fi

lint: lint-py lint-shell lint-packer lint-ansible lint-actions ## All static checks (L0)

lint-py:
	$(UV) run ruff format --check .
	$(UV) run ruff check .
	$(UV) run mypy

lint-shell: ## shellcheck every shell script (default severity, follows sources)
	mapfile -d '' scripts < <(tools/shell-scripts.sh); \
	$(UV) run shellcheck -x "$${scripts[@]}"
	$(UV) run shellcheck tests/bats/*.bats tests/bats/test_helper.bash  # as the pre-commit hook does

lint-packer:
	if [ -d $(IMAGE_DIR) ]; then packer fmt -check -diff $(IMAGE_DIR); else echo "packer fmt: phase 002"; fi

galaxy: ## Install the pinned Ansible collections into ansible/.collections (network, once)
	$(UV) run ansible-galaxy collection install -r ansible/requirements.yml -p ansible/.collections >/dev/null
	echo "galaxy: collections as pinned in ansible/requirements.yml"

# ansible-core on Python >= 3.13 warns about DSA support in cryptography; not ours to fix.
ANSIBLE_ENV := ANSIBLE_CONFIG=ansible/ansible.cfg PYTHONWARNINGS="ignore:DSA is deprecated"

lint-ansible: galaxy ## ansible-lint (production profile) + playbook syntax check
	$(ANSIBLE_ENV) $(UV) run ansible-lint -q ansible/
	$(ANSIBLE_ENV) $(UV) run ansible-playbook --syntax-check -i localhost, ansible/playbook.yml

lint-actions:
	if compgen -G '.github/workflows/*.yml' >/dev/null; then \
	  $(RUN) ACTIONLINT_IMAGE -color; \
	  $(UV) run zizmor --offline .github/workflows; \
	else echo "actionlint + zizmor: phase 008"; fi

validate: ## packer validate with production-shaped values, plus runs that must fail
	cd $(IMAGE_DIR) && packer init . >/dev/null
	$(GUARD) $(IMAGE_DIR) $(DEV_VARS)
	$(GUARD) $(IMAGE_DIR) $(RELEASE_VARS) -var git_commit=abc1234
	cd $(IMAGE_DIR) && packer validate $(DEV_VARS) .
	cd $(IMAGE_DIR) && packer validate $(RELEASE_VARS) -var git_commit=abc1234 .
	# Negative runs: each MUST fail, and for the expected reason (L-02: no vacuous negatives).
	cd $(IMAGE_DIR); \
	if out=$$(packer validate -var-file=common.pkrvars.hcl -var base_ami_id= . 2>&1); then \
	  echo "FAIL: validate accepted an empty base_ami_id"; exit 1; fi; \
	if [[ $$out != *"base_ami_id must be"* ]]; then echo "FAIL: wrong reason: $$out"; exit 1; fi; \
	if out=$$(packer validate -var-file=common.pkrvars.hcl -var ssh_interface=telnet . 2>&1); then \
	  echo "FAIL: validate accepted an unknown ssh_interface"; exit 1; fi; \
	if [[ $$out != *"ssh_interface must be"* ]]; then echo "FAIL: wrong reason: $$out"; exit 1; fi; \
	if out=$$(packer validate -var-file=common.pkrvars.hcl -var 'ssh_build_cidrs=["198.51.100.7/32'"'"' x"]' . 2>&1); then \
	  echo "FAIL: validate accepted a non-CIDR ssh_build_cidrs entry"; exit 1; fi; \
	if [[ $$out != *"ssh_build_cidrs entry must be"* ]]; then echo "FAIL: wrong reason: $$out"; exit 1; fi
	rc=0; $(GUARD) $(IMAGE_DIR) $(RELEASE_VARS) >/dev/null 2>&1 || rc=$$?; \
	if [ "$$rc" -ne 3 ]; then echo "FAIL: release with git_commit=local: guard exit $$rc, expected 3"; exit 1; fi
	rc=0; $(GUARD) --bake $(IMAGE_DIR) $(DEV_VARS) >/dev/null 2>&1 || rc=$$?; \
	if [ "$$rc" -ne 4 ]; then echo "FAIL: placeholder base AMI: guard exit $$rc, expected 4"; exit 1; fi
	echo "validate: 2 positive, 5 negative runs as expected"

# ── L3: real AWS bakes. A HUMAN runs these, with their own credentials; agents and CI never do.
bake-dev: ## (human, L3) Bake a test- AMI from this checkout
	$(GUARD) --bake $(IMAGE_DIR) $(DEV_VARS)
	cd $(IMAGE_DIR) && packer init . && packer build $(DEV_VARS) -var skip_create_ami=false .

bake-release: ## (human, L3) Bake a release AMI from a clean, committed HEAD
	if [ -n "$$(git status --porcelain)" ]; then echo "refused: uncommitted changes"; exit 1; fi
	$(GUARD) --bake $(IMAGE_DIR) $(RELEASE_VARS) -var git_commit=$$(git rev-parse HEAD)
	cd $(IMAGE_DIR) && packer init . && packer build $(RELEASE_VARS) -var git_commit=$$(git rev-parse HEAD) -var skip_create_ami=false .

test: test-py test-bats ## Unit + policy tests (L1)

test-py: galaxy ## pytest: policy tests + rmqdefs (coverage gate 90 % on rmqdefs)
	$(UV) run pytest -q --cov=rmqdefs --cov-report=term-missing:skip-covered --cov-fail-under=90

test-bats: ## bats unit tests, in the pinned bats image plus jq (built locally once)
	. tools/versions.env; \
	docker build -q --build-arg BATS_IMAGE="$$BATS_IMAGE" -t "$$BATS_JQ_IMAGE" tests/bats >/dev/null
	$(RUN) BATS_JQ_IMAGE -- --recursive --timing tests/bats

test-container: ## L2: real packages and broker in the pinned Debian 13 image (network; not part of ci)
	. tools/versions.env; \
	rmq=$$(sed -n 's/^rabbitmq_version *= *"\(.*\)"/\1/p' $(IMAGE_DIR)/common.pkrvars.hcl); \
	erl=$$(sed -n 's/^erlang_version *= *"\(.*\)"/\1/p' $(IMAGE_DIR)/common.pkrvars.hcl); \
	docker run --rm --name prjrmq-l2-rabbitmq -v "$$PWD:/w:ro" -e RABBITMQ_VERSION="$$rmq" -e ERLANG_VERSION="$$erl" \
	  "$$DEBIAN_IMAGE" bash -c 'apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends jq python3 procps iproute2 >/dev/null && /w/tests/container/rabbitmq-layer.sh'
	# The systemd boot checks (units, ordering, data volume on a loop device) come in phase 007.

# ── Definitions (phase 005). The passwords come from the environment, never from a file in the repo.
DEFS_TEMPLATE := definitions/definitions.template.json
DEFS_OUT := build/definitions.json

defs: ## Render the template to build/definitions.json (0600) and validate it (USER*_PASSWORD env)
	$(UV) run rmqdefs render $(DEFS_TEMPLATE) -o $(DEFS_OUT)
	$(UV) run rmqdefs validate $(DEFS_OUT)

# (human) Writes to a real AWS account. Agents and CI never run this.
defs-upload: ## (human) Put build/definitions.json into the Secrets Manager secret SECRET=<id|arn>
	if [ -z "$${SECRET:-}" ]; then echo "refused: set SECRET=<secret id or ARN>"; exit 1; fi
	if [ ! -f $(DEFS_OUT) ]; then echo "refused: no $(DEFS_OUT); run make defs first"; exit 1; fi
	$(UV) run rmqdefs validate --strict $(DEFS_OUT)
	if ! aws sts get-caller-identity >/dev/null; then echo "refused: no usable AWS credentials"; exit 1; fi
	echo "+ aws secretsmanager put-secret-value --secret-id $$SECRET --secret-string file://$(DEFS_OUT)"
	aws secretsmanager put-secret-value --secret-id "$$SECRET" --secret-string file://$(DEFS_OUT) --query VersionId --output text

forbidden-terms: ## No employer or internal names in files and commit messages
	python3 scripts/forbidden_terms.py check --history

gitleaks: ## Secret scan of history and working tree
	scripts/gitleaks.sh

ci: lint validate test forbidden-terms gitleaks ## Everything the PR pipeline runs

clean: ## Remove local build output and tool caches
	rm -rf build .pytest_cache .ruff_cache .mypy_cache .hypothesis .coverage
