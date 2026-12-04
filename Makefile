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

.PHONY: help setup galaxy fmt lint lint-py lint-shell lint-packer lint-ansible lint-actions lint-terraform scan-iac validate bake-dev bake-release test test-py test-bats test-container defs defs-upload forbidden-terms gitleaks ci clean

help: ## List the targets
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

setup: ## Install the Python dev tools (uv) and the git hooks
	$(UV) sync
	$(UV) run pre-commit install --hook-type pre-commit --hook-type commit-msg

fmt: ## Format Python and Packer files
	$(UV) run ruff format .
	$(UV) run ruff check --fix .
	if [ -d $(IMAGE_DIR) ]; then packer fmt $(IMAGE_DIR); fi

lint: lint-py lint-shell lint-packer lint-ansible lint-actions lint-terraform ## All static checks (L0)

lint-py: ## ruff format/check + mypy (strict)
	$(UV) run ruff format --check .
	$(UV) run ruff check .
	$(UV) run mypy

lint-shell: ## shellcheck every shell script (default severity, follows sources)
	mapfile -d '' scripts < <(tools/shell-scripts.sh); \
	$(UV) run shellcheck -x "$${scripts[@]}"
	$(UV) run shellcheck tests/bats/*.bats tests/bats/test_helper.bash  # as the pre-commit hook does

lint-packer: ## packer fmt -check
	if [ -d $(IMAGE_DIR) ]; then packer fmt -check -diff $(IMAGE_DIR); else echo "packer fmt: phase 002"; fi

galaxy: ## Install the pinned Ansible collections into ansible/.collections (network, once)
	$(UV) run ansible-galaxy collection install -r ansible/requirements.yml -p ansible/.collections >/dev/null
	echo "galaxy: collections as pinned in ansible/requirements.yml"

# ansible-core on Python >= 3.13 warns about DSA support in cryptography; not ours to fix.
ANSIBLE_ENV := ANSIBLE_CONFIG=ansible/ansible.cfg PYTHONWARNINGS="ignore:DSA is deprecated"

lint-ansible: galaxy ## ansible-lint (production profile) + playbook syntax check
	$(ANSIBLE_ENV) $(UV) run ansible-lint -q ansible/
	$(ANSIBLE_ENV) $(UV) run ansible-playbook --syntax-check -i localhost, ansible/playbook.yml

lint-actions: ## actionlint + zizmor on .github/workflows
	if compgen -G '.github/workflows/*.yml' >/dev/null; then \
	  $(RUN) ACTIONLINT_IMAGE -color; \
	  $(UV) run zizmor --offline .github/workflows; \
	else echo "actionlint + zizmor: phase 008"; fi

# Terraform modules under infra/: fmt -check, validate, and `terraform test` against a MOCKED
# aws provider (no credentials, nothing created), in the pinned TERRAFORM_IMAGE. Network: the
# provider download only, cached in build/. Applying a module is a human step (docs/ci.md).
TF_MODULES := infra/github-oidc infra/rabbitmq-node
lint-terraform: ## terraform fmt/validate/test (mocked provider) for every module under infra/
	for m in $(TF_MODULES); do tools/terraform-check.sh "$$m"; done

# IaC misconfiguration scan (trivy config) of infra/. Fails on MEDIUM and above. Network: the
# checks bundle (B-27: pin it).
scan-iac: ## trivy config on infra/ (MEDIUM+ fails)
	$(RUN) TRIVY_IMAGE --network --cache build/trivy-cache -- config --cache-dir /cache \
	  --disable-telemetry --skip-version-check --exit-code 1 --severity MEDIUM,HIGH,CRITICAL infra/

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
# SKIP_CREATE=true: the whole bake (every check, the evidence) without registering an AMI;
# the first real run should be one (docs/first-real-build.md).
SKIP_CREATE ?= false
bake-dev: ## (human, L3) Bake a test- AMI from this checkout (SKIP_CREATE=true: no AMI)
	case "$(SKIP_CREATE)" in true|false) ;; *) echo "SKIP_CREATE must be true or false"; exit 2;; esac
	$(GUARD) --bake $(IMAGE_DIR) $(DEV_VARS)
	cd $(IMAGE_DIR) && packer init . && packer build $(DEV_VARS) -var skip_create_ami=$(SKIP_CREATE) .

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

test-container: ## L2: the AMI life cycle in a Debian 13 systemd container (network, docker; not part of ci)
	tests/container/run.sh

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

ci: lint scan-iac validate test forbidden-terms gitleaks ## Everything the PR pipeline runs

clean: ## Remove local build output and tool caches
	rm -rf build .pytest_cache .ruff_cache .mypy_cache .hypothesis .coverage
