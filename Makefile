# Infra — Unified Infrastructure Makefile
# Usage:  make <target> [STACK=<stack>] [PROFILE=<profile>] [ENV=<env>] [V=-v|-vv|-vvv|-vvvv]
#
# Targets:
#   setup                  Validate environment, check prerequisites and SSH keys
#   packer-validate        Validate Packer template configuration
#   packer-build           Build Packer VM template
#   packer-setup           Interactive Packer setup (updates preseed + version)
#   deploy-provisioner     Deploy the provisioner VM (always run separately)
#   destroy-provisioner    Destroy the provisioner VM
#   deploy-monitoring      Deploy the monitoring VM (Wazuh + Prometheus + Grafana)
#   destroy-monitoring     Destroy the monitoring VM
#   plan                   Terraform plan only (no apply)
#   deploy                 Deploy stack(s): STACK=<name>|all
#   deploy-parallel        Deploy all app stacks in parallel (requires password pre-set)
#   destroy                Destroy a single stack (never 'all')
#   ansible                Re-run Ansible only (skips Terraform)
#   backup-states          Archive all state files to a dated tarball
#   list                   Show which stacks have been deployed
#   clean                  Remove all .terraform directories and lock files
#   help                   Show this message

# ── Load and export env files ────────────────────────────────────────────────────
# versions.env and infra.env are required and tracked in git.
# vsphere.env and secrets.env are gitignored — use -include so 'make help'/'make
# setup' still work before first-time configuration.
include versions.env
include infra.env
-include vsphere.env
-include secrets.env
export

# ── Defaults ────────────────────────────────────────────────────────────────────
STACK      ?= all
PROFILE    ?= debian13
ENV        ?= production
EXTRA_VARS ?=
TAGS       ?=
V          ?=

STACKS  := dev gitlab keycloak nextcloud unifi vaultwarden

# Consumers that support OIDC via Keycloak (phase 1).
# Order matters for `make enable-sso STACK=all`: we turn on the break-glass-
# safest ones first (Grafana admin can still log in locally) and leave
# GitLab/Nextcloud — which most humans use daily — last, so an earlier
# failure is caught before the blast radius widens.
#
# NOTE: `backup` (MinIO) is intentionally NOT in this list. OSS MinIO
# RELEASE.2025-xx removed the console SSO login button; OIDC still works
# for STS/programmatic access and `make enable-sso STACK=backup` still
# configures that, but invoke it explicitly — the `STACK=all` sweep
# skips it to set the right expectation that the web console stays on
# root creds. See docs/runbooks/sso-rollout.md "MinIO console SSO".
SSO_CONSUMERS := monitoring nextcloud gitlab vaultwarden
# `vault` and `backup` are explicit-only (omitted from STACK=all sweep) —
# vault SSO bootstrap fails if KEYCLOAK_CLIENT_SECRET_VAULT is empty, and
# backup/MinIO console SSO is non-trivial (see comment above).
SSO_CONSUMERS_ALL := $(SSO_CONSUMERS) backup vault

# Stacks that have opted into the firewall lockdown mechanism (each role's
# firewall.yml honors `firewall_lockdown_enabled` to scope backend ports to
# Caddy upstream only). Vault and backup/MinIO are intentionally NOT here —
# Vault is hit directly by service tokens from any VM and MinIO API is hit
# directly by restic clients on every VM. Locking those would break those
# flows. UniFi doesn't sit behind Caddy. See enable-lockdown target.
LOCKDOWN_STACKS := vaultwarden
# NB: security_onion is intentionally NOT in this list. SO 2.4 OIDC is a
# Pro-licensed feature gated by `odc` in the `features` pillar. The
# Elastic License 2.0 forbids circumventing the license check, so we do
# not ship `make enable-sso STACK=security_onion`. SOC stays on local
# auth (email + password) — see docs/runbooks/security-onion-server.md
# §"Phase 4 — SSO". Revisit if a Pro license is ever applied.
SCRIPTS := ./scripts

# ── Terraform variable mappings ─────────────────────────────────────────────────
# Derived from versions.env — template version bump = one line change there.
TF_VAR_gbl_template_path := $(DEBIAN_TEMPLATE)

# Derived from vsphere.env — connection settings shared by all stacks.
TF_VAR_gbl_vsphere_server               := $(VSPHERE_SERVER)
TF_VAR_gbl_vsphere_user                 := $(VSPHERE_USER)
TF_VAR_gbl_vsphere_allow_unverified_ssl := $(VSPHERE_ALLOW_UNVERIFIED_SSL)
TF_VAR_gbl_datacenter                   := $(VSPHERE_DATACENTER)
TF_VAR_gbl_datastore                    := $(VSPHERE_DATASTORE)

# Derived from the ENV variable (defaults to "production").
TF_VAR_gbl_environment := $(ENV)

# ── Packer variable mappings ─────────────────────────────────────────────────────
# Packer picks up PKR_VAR_* from the environment the same way Terraform uses TF_VAR_*.
# These come from vsphere.env so the pkrvars.json files only contain ISO/VM-sizing data.
PKR_VAR_vcenter_server   := $(VSPHERE_SERVER)
PKR_VAR_vcenter_username := $(VSPHERE_USER)
PKR_VAR_datacenter       := $(VSPHERE_DATACENTER)
PKR_VAR_datastore        := $(VSPHERE_DATASTORE)
PKR_VAR_cluster          := $(VSPHERE_CLUSTER)
PKR_VAR_network_name     := $(VSPHERE_NETWORK)
PKR_VAR_http_ip          := $(PACKER_HTTP_IP)

.DEFAULT_GOAL := help

# ── Help ────────────────────────────────────────────────────────────────────────
.PHONY: help
help:
	@echo ""
	@echo "  Infra — Infrastructure Management"
	@echo "  =================================="
	@echo ""
	@echo "  Packer (template building):"
	@echo "    make packer-setup                  Interactive setup (updates preseed, prompts passwords)"
	@echo "    make packer-validate PROFILE=debian13"
	@echo "    make packer-build    PROFILE=debian13"
	@echo ""
	@echo "  Provisioner VM (run this before anything else):"
	@echo "    make deploy-provisioner"
	@echo "    make destroy-provisioner"
	@echo ""
	@echo "  Backup Server (run after provisioner):"
	@echo "    make deploy-backup"
	@echo "    make destroy-backup"
	@echo ""
	@echo "  Vault Server (secrets backbone — run after backup, before apps):"
	@echo "    make deploy-vault"
	@echo "    make destroy-vault"
	@echo "    make vault-init                      First-boot init (root token + unseal keys)"
	@echo "    make vault-bootstrap                 Apply policies + approle (idempotent)"
	@echo "    make vault-migrate                   Push secrets.env into Vault (brownfield)"
	@echo "    make vault-export                    Emit 'export FOO=bar' lines from Vault"
	@echo "    make vault-token ROLE=infra-readonly Mint a short-lived token for VAULT_TOKEN"
	@echo "    make vault-pki-bootstrap             Stand up Vault PKI (root + intermediate + ACME)"
	@echo "    make vault-pki-distribute            Push the PKI root into every VM's trust store"
	@echo "    make vault-pki-issue HOSTNAME=foo    Mint a leaf cert for foo.int.example.com"
	@echo "    See docs/runbooks/vault-server.md, docs/runbooks/vault-pki.md, and"
	@echo "        docs/runbooks/secrets-migration.md"
	@echo ""
	@echo "  GitLab Runner / CI (self-hosted runner on the Provisioner):"
	@echo "    make gitlab-runner-deploy            (Re-)apply the runner role on the Provisioner"
	@echo "    make gitlab-runner-status            Show the runner's GitLab connectivity"
	@echo "    make vault-bootstrap-gitlab-jwt      Enable Vault JWT auth bound to GitLab's JWKS"
	@echo "    See docs/runbooks/gitlab-runner.md"
	@echo ""
	@echo "  Monitoring Server (Wazuh SIEM + Prometheus + Grafana):"
	@echo "    make deploy-monitoring"
	@echo "    make destroy-monitoring"
	@echo ""
	@echo "  Security Onion (NIDS — ISO install, no TF; runs post-install playbook):"
	@echo "    make deploy-security-onion       (after VM is installed from SO 2.4 ISO)"
	@echo "    See docs/runbooks/security-onion-server.md for the full runbook."
	@echo ""
	@echo "  Stack management:"
	@echo "    make setup                         Check prereqs, set permissions"
	@echo "    make plan    STACK=<stack|all>      Terraform plan only"
	@echo "    make deploy  STACK=<stack|all>      Full deploy (Terraform + Ansible)"
	@echo "    make deploy-parallel               Deploy all app stacks in parallel"
	@echo "    make destroy STACK=<stack>          Destroy one stack (never 'all')"
	@echo "    make force-destroy STACK=<stack>    Destroy + purge external artifacts"
	@echo "                                           (Wazuh agent, Caddy certs, state)"
	@echo "                                           Opt-in: WIPE_BACKUPS=1"
	@echo "                                                   WIPE_REMOTE_STATE=1"
	@echo "                                                   KEEP_VM=1 (artifacts only)"
	@echo "    make ansible STACK=<stack|all>      Ansible only (re-configure)"
	@echo "    make list                           Show deployed stacks"
	@echo ""
	@echo "  Add V=-v (up to -vvvv) for verbose Ansible output, e.g.:"
	@echo "    make ansible STACK=dev V=-vv"
	@echo ""
	@echo "  Valid stacks: dev  gitlab  keycloak  nextcloud  unifi  vaultwarden"
	@echo "  Use STACK=all to target all deployable stacks (excludes provisioner, backup, monitoring)."
	@echo ""
	@echo "  SSO Phase 1 — native OIDC (flip on/off for a running consumer):"
	@echo "    make enable-sso  STACK=<gitlab|nextcloud|monitoring|backup|vault|all>"
	@echo "    make disable-sso STACK=<gitlab|nextcloud|monitoring|backup|vault|all>"
	@echo "      Requires the keycloak stack to be deployed (make deploy STACK=keycloak)"
	@echo ""
	@echo "  SSO Phase 2 — oauth2-proxy in front of Caddy (for upstreams w/o OIDC):"
	@echo "    make enable-forward-auth  SERVICE=<name|all>"
	@echo "    make disable-forward-auth SERVICE=<name|all>"
	@echo "    make list-forward-auth"
	@echo "      Services: prometheus alertmanager minio"
	@echo "      Requires keycloak + Phase 2 client secrets in secrets.env."
	@echo ""
	@echo "  Keycloak brownfield helper (upsert clients into a RUNNING realm):"
	@echo "    make sync-keycloak-clients"
	@echo "      Use after adding a new entry to keycloak_clients or rotating"
	@echo "      a KEYCLOAK_CLIENT_SECRET_* in secrets.env. No realm wipe."
	@echo "      and the per-client secret set in secrets.env."
	@echo "      See docs/runbooks/sso-rollout.md for the full rollout order."
	@echo ""
	@echo "  State:"
	@echo "    make backup-states                 Archive all state files to local dated tarball"
	@echo "    make backup-states-remote          Upload all state files to MinIO (Backup-Server)"
	@echo "    make restore-states-remote STACK=<name|all> [SNAPSHOT=<ts>] [FORCE=1] [LIST=1]"
	@echo "                                        Download state from MinIO (use before plan/destroy on a fresh clone)"
	@echo ""
	@echo "  Maintenance:"
	@echo "    make clean                         Remove .terraform dirs and lock files"
	@echo ""
	@echo "  Options:"
	@echo "    STACK=<name>        Stack name (default: all)"
	@echo "    PROFILE=<name>      Packer profile (default: debian13)"
	@echo "    ENV=<name>          Environment (default: production)"
	@echo "    EXTRA_VARS=<k=v>    Extra Ansible variables (e.g. EXTRA_VARS=\"wireguard_config_region=netherlands1\")"
	@echo "    TAGS=<tag>          Ansible tags to run (e.g. TAGS=caddy)"
	@echo ""

# ── Environment setup ───────────────────────────────────────────────────────────
.PHONY: setup
setup:
	@$(SCRIPTS)/setup.sh

# ── Packer ─────────────────────────────────────────────────────────────────────
.PHONY: packer-setup
packer-setup:
	@cd packer && bash scripts/setup_debian.sh

.PHONY: packer-validate
packer-validate:
	@$(SCRIPTS)/packer.sh --action validate --profile $(PROFILE)

.PHONY: packer-build
packer-build:
	@$(SCRIPTS)/packer.sh --action build --profile $(PROFILE)

.PHONY: packer-list
packer-list:
	@$(SCRIPTS)/packer.sh --action list

# ── Provisioner (always explicit) ───────────────────────────────────────────────
.PHONY: deploy-provisioner
deploy-provisioner:
	@$(SCRIPTS)/deploy.sh --stack provisioner --env $(ENV)

.PHONY: destroy-provisioner
destroy-provisioner:
	@$(SCRIPTS)/destroy.sh --stack provisioner --env $(ENV)

# ── Backup (always explicit — like provisioner) ──────────────────────────────
.PHONY: deploy-backup
deploy-backup:
	@$(SCRIPTS)/deploy.sh --stack backup --env $(ENV)

.PHONY: destroy-backup
destroy-backup:
	@$(SCRIPTS)/destroy.sh --stack backup --env $(ENV)

# ── Monitoring (always explicit — like provisioner and backup) ───────────────
.PHONY: deploy-monitoring
deploy-monitoring:
	@$(SCRIPTS)/deploy.sh --stack monitoring --env $(ENV)

.PHONY: destroy-monitoring
destroy-monitoring:
	@$(SCRIPTS)/destroy.sh --stack monitoring --env $(ENV)

# ── Vault (always explicit — secrets backbone) ───────────────────────────────
# Greenfield order: provisioner → backup → vault → monitoring → keycloak → apps.
# Brownfield: deploy any time; existing stacks keep using secrets.env until you
# migrate them via `make vault-migrate` (see docs/runbooks/secrets-migration.md).
#
# After `make deploy-vault` the VM is up but Vault is sealed + uninitialised.
# Next steps:
#   make vault-init                 # one-time: init + save unseal keys
#   make vault-bootstrap            # apply policies + approle (idempotent)
#   make vault-migrate              # push secrets.env → Vault (idempotent)
#   make enable-sso STACK=vault     # optional: federate UI to Keycloak
.PHONY: deploy-vault
deploy-vault:
	@$(SCRIPTS)/deploy.sh --stack vault --env $(ENV)

.PHONY: destroy-vault
destroy-vault:
	@$(SCRIPTS)/destroy.sh --stack vault --env $(ENV)

# ── Vault lifecycle helpers ──────────────────────────────────────────────────
# vault-init        First-boot only. SSHes to the Vault VM, runs
#                   `vault operator init -key-shares=5 -key-threshold=3`,
#                   writes init.json (root token + 5 unseal keys) to
#                   /etc/vault.d/init.json (root:vault, 0640) AND populates
#                   /etc/vault.d/unseal.keys for the auto-unseal helper.
#                   PRINTS the root token + unseal keys to stdout — copy
#                   them somewhere safe (password manager) IMMEDIATELY.
#                   Re-running on an already-initialised Vault is a no-op.
# vault-bootstrap   Re-runs the role with TAGS=bootstrap to enable kv-v2,
#                   write policies, enable approle. Idempotent.
# vault-migrate     Reads secrets.env and pushes every defined secret into
#                   Vault under canonical paths. Idempotent.
# vault-export      Pulls secrets from Vault and emits `export FOO=...`
#                   lines. Use as `eval $(make vault-export)` in your shell
#                   before running other make targets so existing playbooks
#                   keep working without code changes.
# vault-token       Mint a short-lived token for VAULT_TOKEN in secrets.env.
#                   ROLE=infra-readonly|infra-admin (default infra-readonly).
.PHONY: vault-init vault-bootstrap vault-migrate vault-export vault-token vault-renew
vault-init:
	@$(SCRIPTS)/vault-init.sh

vault-bootstrap:
	@TAGS=bootstrap $(SCRIPTS)/deploy.sh --stack vault --env $(ENV) --ansible-only $(V)

vault-migrate:
	@$(SCRIPTS)/vault-migrate-secrets.sh

vault-export:
	@$(SCRIPTS)/vault-export-env.sh

vault-token:
	@$(SCRIPTS)/vault-token.sh $(if $(ROLE),--role $(ROLE))

# Extend the TTL of the VAULT_TOKEN in secrets.env. Renew up to
# explicit_max_ttl; once that's reached, mint fresh with `make vault-token`.
# AppRole-based machine identity (no static token) is Future Work §4 — it
# lands when GitLab CI runners land.
vault-renew:
	@$(SCRIPTS)/vault-renew.sh

# ── GitLab Runner / CI helpers ───────────────────────────────────────────────
# gitlab-runner-deploy        Re-run the gitlab_runner role on the Provisioner.
#                              Idempotent. Reads GITLAB_RUNNER_AUTH_TOKEN from
#                              secrets.env. No-op if the token is empty.
# gitlab-runner-status        Show the runner's connectivity + tags from the VM.
# vault-bootstrap-gitlab-jwt  Enable the JWT auth method on Vault and bind it
#                              to the GitLab JWKS issuer. Idempotent. Run AFTER
#                              `make deploy STACK=gitlab` and after the runner
#                              is registered.
.PHONY: gitlab-runner-deploy gitlab-runner-status vault-bootstrap-gitlab-jwt
gitlab-runner-deploy:
	@TAGS=gitlab_runner $(SCRIPTS)/deploy.sh --stack provisioner --env $(ENV) --ansible-only $(V)

gitlab-runner-status:
	@ssh debian@10.10.40.5 'sudo gitlab-runner verify && sudo gitlab-runner list' || \
	  echo "gitlab-runner not installed/registered yet on the Provisioner — see docs/runbooks/gitlab-runner.md"

vault-bootstrap-gitlab-jwt:
	@EXTRA_VARS="vault_gitlab_jwt_enabled=true" TAGS=gitlab_jwt \
		$(SCRIPTS)/deploy.sh --stack vault --env $(ENV) --ansible-only $(V)

# ── Vault PKI (internal CA) ──────────────────────────────────────────────────
# vault-pki-bootstrap   Mount pki/ + pki_int/, generate root, sign
#                       intermediate, enable ACME on the intermediate.
#                       Idempotent — re-running on a bootstrapped Vault
#                       is a no-op. Requires Vault initialised + unsealed.
#                       After this, run `make ansible STACK=all
#                       TAGS=internal_ca` (or just any deploy) to push
#                       the root cert into every VM's system trust store.
# vault-pki-issue       Mint a leaf cert against pki_int/<role> for a
#                       given hostname. CN/SAN must match a domain in
#                       vault_pki_allowed_domains (default:
#                       int.example.com + svc.example.com). Writes
#                       cert.pem / key.pem / chain.pem to ./outputs/pki/.
.PHONY: vault-pki-bootstrap vault-pki-issue
vault-pki-bootstrap:
	@EXTRA_VARS="vault_pki_enabled=true" TAGS=pki \
		$(SCRIPTS)/deploy.sh --stack vault --env $(ENV) --ansible-only $(V)

vault-pki-issue:
	@$(SCRIPTS)/vault-pki-issue.sh $(if $(HOSTNAME),--hostname $(HOSTNAME)) $(if $(TTL),--ttl $(TTL))

# Push the Vault PKI root cert into every VM's system trust store. Run AFTER
# `make vault-pki-bootstrap`. Idempotent — re-running on a VM that already
# has the cert is a no-op.
#
# Why per-stack iteration rather than a single `--stack all` call: deploy.sh
# in ansible-only mode aborts the whole sweep on the first stack with no
# inventory file (`exit 1` from inside the loop). On a partially-deployed
# estate that would silently skip every stack listed after the missing one.
# This target instead loops every known stack — deployed or not — and only
# invokes deploy.sh when an inventory file exists, so a half-built estate
# distributes the cert to everything that's actually up.
.PHONY: vault-pki-distribute
vault-pki-distribute:
	@for s in provisioner backup vault monitoring keycloak dev gitlab nextcloud unifi vaultwarden; do \
	  if [ -f outputs/terraform/$$s.json ]; then \
	    echo "==> Distributing Vault PKI root to $$s"; \
	    TAGS=internal_ca $(SCRIPTS)/deploy.sh --stack $$s --env $(ENV) --ansible-only $(V) || \
	      echo "  (failed for $$s — see log; continuing)"; \
	  else \
	    echo "==> Skipping $$s (not deployed)"; \
	  fi; \
	done

# ── Stack operations ────────────────────────────────────────────────────────────
.PHONY: plan
plan:
	@$(SCRIPTS)/deploy.sh --stack $(STACK) --env $(ENV) --plan-only

.PHONY: deploy
deploy:
	@$(SCRIPTS)/deploy.sh --stack $(STACK) --env $(ENV) $(V)

# Internal per-stack target used by deploy-parallel.
# Not intended for direct use — use 'make deploy STACK=<name>' instead.
.PHONY: deploy-single-%
deploy-single-%:
	@$(SCRIPTS)/deploy.sh --stack $* --env $(ENV)

# Parallel deploy: all app stacks at once.
# Requires TF_VAR_gbl_vsphere_password to be exported in the current shell
# (so each subprocess does not get an interactive password prompt).
# Example pre-set:  export TF_VAR_gbl_vsphere_password=yourpass && make deploy-parallel
.PHONY: deploy-parallel
deploy-parallel:
	@$(MAKE) -j$(words $(STACKS)) $(foreach s,$(STACKS),deploy-single-$(s))

.PHONY: destroy
destroy:
	@$(SCRIPTS)/destroy.sh --stack $(STACK) --env $(ENV)

# Force-destroy: Terraform destroy + chase down external artifacts
# (Wazuh agent, Caddy certs, local state, known_hosts). Opt-in flags:
#   WIPE_BACKUPS=1      also purge MinIO bucket + rclone NFS mirror
#   WIPE_REMOTE_STATE=1 also delete remote Terraform state copy
#   KEEP_VM=1           skip 'terraform destroy' (clean artifacts only)
#   YES=1               skip interactive confirmation
# Example:
#   make force-destroy STACK=dev WIPE_BACKUPS=1
.PHONY: force-destroy
force-destroy:
	@$(SCRIPTS)/force-destroy.sh --stack $(STACK) --env $(ENV) \
		$(if $(filter 1 true yes,$(WIPE_BACKUPS)),--wipe-backups) \
		$(if $(filter 1 true yes,$(WIPE_REMOTE_STATE)),--wipe-remote-state) \
		$(if $(filter 1 true yes,$(KEEP_VM)),--keep-vm) \
		$(if $(filter 1 true yes,$(YES)),--yes)

.PHONY: ansible
ansible:
	@$(SCRIPTS)/deploy.sh --stack $(STACK) --env $(ENV) --ansible-only $(V)

# ── Keycloak / SSO ──────────────────────────────────────────────────────────
# Brownfield flow: infrastructure is already up and we want to flip OIDC
# login on for an existing consumer without touching anything else.
#
# How it works:
#   - Sets <service>_oidc_enabled=true for the target stack via EXTRA_VARS
#   - Runs `make ansible` with TAGS=oidc so only the OIDC-related tasks fire
#     (compose re-render + force-recreate for container stacks; gitlab.rb
#     re-render + reconfigure for GitLab).
#   - Does NOT touch Terraform. Does NOT touch unrelated stacks.
#
# Greenfield flow: all stacks empty, no `enable-sso` needed.
#   `make deploy STACK=all` brings up keycloak first (it is first in
#   DEPLOYABLE_STACKS) and every consumer stays with its default
#   <service>_oidc_enabled=false. Flip them on afterwards with this target,
#   or set the flag in the stack's group_vars and re-deploy.
#
# See docs/runbooks/sso-rollout.md for the full rollout sequence, including
# which order to flip consumers and how to fail back if OIDC breaks.
#
# Usage:
#   make enable-sso STACK=gitlab       # one consumer
#   make enable-sso STACK=all           # every SSO-capable consumer (see SSO_CONSUMERS)
#
# Each consumer's break-glass local login stays working:
#   - GitLab: `root` + local password
#   - Nextcloud: `admin` + local password, or append ?direct=1 to /login
#   - Grafana: `admin` + local password (sign-in form not disabled)
#   - MinIO: root credentials still valid for API + console
.PHONY: enable-sso disable-sso
enable-sso:
	@if [ "$(STACK)" = "all" ]; then \
		for s in $(SSO_CONSUMERS); do \
			echo "==> Enabling OIDC on stack: $$s"; \
			$(MAKE) enable-sso STACK=$$s || exit 1; \
		done; \
	else \
		case "$(STACK)" in \
			gitlab)      key="gitlab_oidc_enabled"      ;; \
			nextcloud)   key="nextcloud_oidc_enabled"   ;; \
			monitoring)  key="grafana_oidc_enabled"     ;; \
			backup)      key="minio_oidc_enabled"       ;; \
			vault)       key="vault_oidc_enabled"       ;; \
			vaultwarden) key="vaultwarden_oidc_enabled" ;; \
			*) echo "ERROR: SSO is not supported for stack '$(STACK)'. Supported: $(SSO_CONSUMERS_ALL)"; exit 1 ;; \
		esac; \
		gvfile="./ansible/inventory/group_vars/stack_$(STACK)/main.yml"; \
		if grep -q "^$$key:" "$$gvfile"; then \
			sed -i "s|^$$key:.*|$$key: true|" "$$gvfile"; \
		else \
			printf '\n%s: true\n' "$$key" >> "$$gvfile"; \
		fi; \
		echo "==> Persisted $$key=true to $$gvfile"; \
		echo "==> Running Ansible on '$(STACK)' with TAGS=oidc"; \
		TAGS=oidc $(SCRIPTS)/deploy.sh --stack $(STACK) --env $(ENV) --ansible-only $(V); \
	fi

# Disable OIDC on a consumer — same flow with the flag set to false.
# Useful if Keycloak is offline and you need to fall back faster than restoring
# the identity provider. After re-enabling, run `make enable-sso STACK=<name>`.
disable-sso:
	@if [ "$(STACK)" = "all" ]; then \
		for s in $(SSO_CONSUMERS); do $(MAKE) disable-sso STACK=$$s || exit 1; done; \
	else \
		case "$(STACK)" in \
			gitlab)      key="gitlab_oidc_enabled"      ;; \
			nextcloud)   key="nextcloud_oidc_enabled"   ;; \
			monitoring)  key="grafana_oidc_enabled"     ;; \
			backup)      key="minio_oidc_enabled"       ;; \
			vault)       key="vault_oidc_enabled"       ;; \
			vaultwarden) key="vaultwarden_oidc_enabled" ;; \
			*) echo "ERROR: SSO is not supported for stack '$(STACK)'. Supported: $(SSO_CONSUMERS_ALL)"; exit 1 ;; \
		esac; \
		gvfile="./ansible/inventory/group_vars/stack_$(STACK)/main.yml"; \
		if grep -q "^$$key:" "$$gvfile"; then \
			sed -i "s|^$$key:.*|$$key: false|" "$$gvfile"; \
		else \
			printf '\n%s: false\n' "$$key" >> "$$gvfile"; \
		fi; \
		echo "==> Persisted $$key=false to $$gvfile"; \
		echo "==> Running Ansible on '$(STACK)' with TAGS=oidc"; \
		TAGS=oidc $(SCRIPTS)/deploy.sh --stack $(STACK) --env $(ENV) --ansible-only $(V); \
	fi

# ── Firewall lockdown (post-bringup hardening) ──────────────────────────────
# Toggles whether Caddy-fronted backend ports are wide-open on the LAN or
# scoped to the Provisioner IP only. Default is wide-open so initial
# bringup / debugging by hitting `http://<vm-ip>:<port>` directly is easy.
# Once a stack is healthy, flip the toggle:
#
#   make enable-lockdown  STACK=vaultwarden   # one stack
#   make enable-lockdown  STACK=all           # every stack in LOCKDOWN_STACKS
#   make disable-lockdown STACK=vaultwarden   # rollback (e.g. for debugging)
#
# State is persisted to `group_vars/stack_<name>/main.yml` as
# `firewall_lockdown_enabled: true|false` so it survives subsequent
# `make ansible` runs. The role's firewall.yml runs both the open-mode
# rule and the lockdown-mode rule every play, with `delete:` toggled by
# the flag — so the transition is idempotent in either direction.
.PHONY: enable-lockdown disable-lockdown
enable-lockdown:
	@if [ "$(STACK)" = "all" ]; then \
		for s in $(LOCKDOWN_STACKS); do \
			echo "==> Enabling firewall lockdown on stack: $$s"; \
			$(MAKE) enable-lockdown STACK=$$s || exit 1; \
		done; \
	else \
		case " $(LOCKDOWN_STACKS) " in \
			*" $(STACK) "*) ;; \
			*) echo "ERROR: lockdown is not supported for stack '$(STACK)'. Supported: $(LOCKDOWN_STACKS)"; exit 1 ;; \
		esac; \
		gvfile="./ansible/inventory/group_vars/stack_$(STACK)/main.yml"; \
		if grep -q "^firewall_lockdown_enabled:" "$$gvfile"; then \
			sed -i "s|^firewall_lockdown_enabled:.*|firewall_lockdown_enabled: true|" "$$gvfile"; \
		else \
			printf '\nfirewall_lockdown_enabled: true\n' >> "$$gvfile"; \
		fi; \
		echo "==> Persisted firewall_lockdown_enabled=true to $$gvfile"; \
		echo "==> Running Ansible on '$(STACK)' with TAGS=firewall"; \
		TAGS=firewall $(SCRIPTS)/deploy.sh --stack $(STACK) --env $(ENV) --ansible-only $(V); \
	fi

disable-lockdown:
	@if [ "$(STACK)" = "all" ]; then \
		for s in $(LOCKDOWN_STACKS); do \
			echo "==> Disabling firewall lockdown on stack: $$s"; \
			$(MAKE) disable-lockdown STACK=$$s || exit 1; \
		done; \
	else \
		case " $(LOCKDOWN_STACKS) " in \
			*" $(STACK) "*) ;; \
			*) echo "ERROR: lockdown is not supported for stack '$(STACK)'. Supported: $(LOCKDOWN_STACKS)"; exit 1 ;; \
		esac; \
		gvfile="./ansible/inventory/group_vars/stack_$(STACK)/main.yml"; \
		if grep -q "^firewall_lockdown_enabled:" "$$gvfile"; then \
			sed -i "s|^firewall_lockdown_enabled:.*|firewall_lockdown_enabled: false|" "$$gvfile"; \
		else \
			printf '\nfirewall_lockdown_enabled: false\n' >> "$$gvfile"; \
		fi; \
		echo "==> Persisted firewall_lockdown_enabled=false to $$gvfile"; \
		echo "==> Running Ansible on '$(STACK)' with TAGS=firewall"; \
		TAGS=firewall $(SCRIPTS)/deploy.sh --stack $(STACK) --env $(ENV) --ansible-only $(V); \
	fi

# ── Phase 2 SSO: oauth2-proxy + Caddy forward_auth ──────────────────────────────
# Toggle an upstream into/out of the oauth2-proxy gate. Edits the state
# file (ansible/inventory/group_vars/stack_provisioner/forward_auth.yml)
# via scripts/forward-auth-toggle.py, then re-runs Ansible on the
# provisioner stack so Caddy re-renders and the oauth2-proxy container is
# created/removed.
#
# Services (per-service isolation: own Keycloak client, own cookie domain):
#   Monitoring:  prometheus alertmanager
#   Backup:      minio   (browser SSO gate — OSS MinIO console has no native)
#
# Pre-conditions (the Ansible role `assert`s these — make will fail fast
# if they're missing):
#   1. Keycloak is up and the homelab realm exists.
#   2. The oauth2-proxy-<svc> Keycloak client exists (shipped in the
#      realm bootstrap; if Keycloak was deployed before Phase 2 landed
#      you need to add the clients manually via the admin UI — see
#      docs/runbooks/oauth2-proxy.md).
#   3. KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_<SVC> is set in secrets.env.
#
# Rollback:
#   `make disable-forward-auth SERVICE=<name>` — Caddy stops sending that
#   service through oauth2-proxy and talks directly to the upstream
#   again. Safe to run even if Keycloak is down.
#
#   Emergency: edit forward_auth.yml and set `oauth2_proxy_enabled: false`
#   then `make ansible STACK=provisioner` — kills every oauth2-proxy
#   container and strips every forward_auth block in one shot.
.PHONY: enable-forward-auth disable-forward-auth list-forward-auth
enable-forward-auth:
	@if [ -z "$(SERVICE)" ]; then \
		echo "ERROR: SERVICE is required. Usage: make enable-forward-auth SERVICE=<name|all>"; \
		echo "Valid services: prometheus alertmanager minio all"; \
		exit 2; \
	fi
	@$(SCRIPTS)/forward-auth-toggle.py enable "$(SERVICE)"
	@echo "==> Re-running Ansible on provisioner (TAGS=forward_auth) to apply changes"
	@TAGS=forward_auth $(SCRIPTS)/deploy.sh --stack provisioner --env $(ENV) --ansible-only $(V)

disable-forward-auth:
	@if [ -z "$(SERVICE)" ]; then \
		echo "ERROR: SERVICE is required. Usage: make disable-forward-auth SERVICE=<name|all>"; \
		exit 2; \
	fi
	@$(SCRIPTS)/forward-auth-toggle.py disable "$(SERVICE)"
	@echo "==> Re-running Ansible on provisioner (TAGS=forward_auth) to apply changes"
	@TAGS=forward_auth $(SCRIPTS)/deploy.sh --stack provisioner --env $(ENV) --ansible-only $(V)

list-forward-auth:
	@$(SCRIPTS)/forward-auth-toggle.py list | sed 's/^/  - /' | grep . || echo '  (none enabled)'

# Sync the keycloak_clients list into a running Keycloak via kcadm.sh.
# Use this when:
#   - You added a new client to ansible/roles/keycloak/defaults/main.yml
#     (or a client's redirect URI / secret changed in secrets.env) AND
#     the Keycloak stack is already deployed. The realm JSON bootstrap
#     is only read once on first boot, so subsequent edits don't land
#     without this sync.
#   - You rotated KEYCLOAK_CLIENT_SECRET_* values and want to push them.
#
# Does NOT delete clients that exist in Keycloak but not in defaults —
# manual UI-created clients survive. To remove a client, do it in the
# admin UI and also delete its entry from defaults/main.yml.
.PHONY: sync-keycloak-clients
sync-keycloak-clients:
	@echo "==> Reconciling keycloak_clients into the running homelab realm"
	@TAGS=clients $(SCRIPTS)/deploy.sh --stack keycloak --env $(ENV) --ansible-only $(V)

.PHONY: truenas
truenas:
	@cd ansible && ansible-playbook playbooks/truenas.yml $(if $(TAGS),--tags $(TAGS)) $(V)

# ── Security Onion (ISO-installed, no TF — same shape as truenas) ───────────
# VM is provisioned manually from the SO 2.4 ISO per
# docs/runbooks/security-onion-server.md. This target only runs the
# post-install integration playbook (node_exporter, Wazuh agent, so-allow,
# optional OIDC). Idempotent; safe to re-run.
.PHONY: deploy-security-onion
deploy-security-onion:
	@cd ansible && ansible-playbook playbooks/security-onion.yml $(if $(TAGS),--tags $(TAGS)) $(V)

# There is intentionally no `destroy-security-onion` — the VM is managed by
# hand in ESXi (snapshot + power-off + delete) per the runbook. A stray
# Makefile target implying "destroy via automation" would be misleading.

# ── Utility targets ─────────────────────────────────────────────────────────────
.PHONY: list
list:
	@echo "Deployed stacks (have state files):"
	@for s in provisioner backup vault monitoring dev gitlab keycloak nextcloud unifi vaultwarden; do \
		[ -f outputs/states/$$s/terraform.tfstate ] \
			&& echo "  ✓ $$s" \
			|| echo "  - $$s (not deployed)"; \
	done

.PHONY: clean
clean:
	@echo "Removing .terraform directories and lock files..."
	@rm -rf terraform/stacks/*/.terraform terraform/stacks/*/.terraform.lock.hcl
	@echo "Done."

# ── State management ────────────────────────────────────────────────────────────
.PHONY: backup-states
backup-states:
	@BACKUP="outputs/states/backup-$$(date +%Y%m%d-%H%M%S).tar.gz"; \
	tar -czf "$$BACKUP" outputs/states/*/terraform.tfstate 2>/dev/null && \
	echo "State archive created: $$BACKUP" || \
	echo "No state files found to archive."

# Upload all Terraform state files to MinIO on the Backup-Server.
# Auto-discovers deployed stacks by scanning outputs/states/.
# Idempotent — safe to re-run after adding new stacks.
.PHONY: backup-states-remote
backup-states-remote:
	@$(SCRIPTS)/backup-states-remote.sh

# Download Terraform state file(s) from MinIO on the Backup-Server.
# Usage:
#   make restore-states-remote STACK=dev
#   make restore-states-remote STACK=all
#   make restore-states-remote STACK=dev SNAPSHOT=20260419-120000
#   make restore-states-remote STACK=dev LIST=1
#   make restore-states-remote STACK=dev FORCE=1
.PHONY: restore-states-remote
restore-states-remote:
	@$(SCRIPTS)/restore-states-remote.sh --stack $(STACK) --env $(ENV) \
		$(if $(SNAPSHOT),--snapshot $(SNAPSHOT)) \
		$(if $(filter 1 true yes,$(FORCE)),--force) \
		$(if $(filter 1 true yes,$(LIST)),--list)
