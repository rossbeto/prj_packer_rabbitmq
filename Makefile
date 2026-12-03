# prj_packer_rabbitmq: builds the AMI `packer-hardened-rabbitmq-ami`.
# `make ci` is exactly what .github/workflows/validate.yml runs. Nothing here talks to AWS.
SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
UV ?= uv
RUN := tools/run-in-container.sh
IMAGE_DIR := images/rabbitmq-debian13

.PHONY: help setup fmt lint lint-py lint-shell lint-packer lint-ansible lint-actions validate test test-py test-bats test-container forbidden-terms gitleaks ci clean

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

lint-packer:
	if [ -d $(IMAGE_DIR) ]; then packer fmt -check -diff $(IMAGE_DIR); else echo "packer fmt: phase 002"; fi

lint-ansible:
	if [ -f ansible/playbook.yml ]; then $(UV) run ansible-lint ansible/; else echo "ansible-lint: phase 003"; fi

lint-actions:
	if compgen -G '.github/workflows/*.yml' >/dev/null; then \
	  $(RUN) ACTIONLINT_IMAGE -color; \
	  $(UV) run zizmor --offline .github/workflows; \
	else echo "actionlint + zizmor: phase 008"; fi

validate: ## packer validate with production-shaped values
	echo "packer validate: phase 002"

test: test-py test-bats ## Unit + policy tests (L1)

test-py:
	$(UV) run pytest -q

test-bats:
	$(RUN) BATS_IMAGE -- --recursive --timing tests/bats

test-container: ## L2: Debian 13 systemd container tests (not part of ci)
	echo "test-container: phase 007"

forbidden-terms: ## No employer or internal names in files and commit messages
	python3 scripts/forbidden_terms.py check --history

gitleaks: ## Secret scan of history and working tree
	scripts/gitleaks.sh

ci: lint validate test forbidden-terms gitleaks ## Everything the PR pipeline runs

clean: ## Remove local build output and tool caches
	rm -rf build .pytest_cache .ruff_cache .mypy_cache .hypothesis
