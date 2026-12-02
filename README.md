# OCP Fleet Upgrade: ACM ClusterCurator + AAP hooks (Phase 1)

Phase 1 of the fleet upgrade demo. **ACM runs the upgrade.** An **AAP prehook decides
whether the upgrade can start**, and an **AAP posthook checks the result**. Both write their
evidence to Git.

```
 trigger_upgrade.yml ──► ClusterCurator (hub, cluster namespace)
                              │
                              ├─ prehook  ──► AAP "OCP Upgrade - Prehook"
                              │                ├─ cluster health (COs, nodes, MCPs)
                              │                ├─ Upgradeable, update path, PDB drain blockers, removed APIs
                              │                ├─ GATE: any FAIL ➜ job fails ➜ curator stops, cluster untouched
                              │                ├─ EUS mode: pause worker MCPs
                              │                └─ evidence ➜ Git
                              │
                              ├─ upgrade  ──► ACM sets channel + desiredUpdate (+ intermediateUpdate for EUS)
                              │
                              └─ posthook ──► AAP "OCP Upgrade - Posthook"
                                               ├─ EUS mode: unpause workers, wait for MCPs to roll
                                               ├─ ClusterVersion = target, Completed
                                               ├─ cluster health (strict: nothing Progressing)
                                               ├─ optional app smoke tests
                                               └─ evidence ➜ Git
```

**How the hooks reach the spokes:** AAP holds **one** hub credential. Each hook looks up the
spoke's API URL from its `ManagedCluster`, and reads a token that ACM's
**ManagedServiceAccount** add-on syncs back to the hub. AAP stores no per-cluster kubeconfigs,
and the spoke service account gets only least-privilege RBAC, which ACM delivers with a
`ManifestWork`.

## Repo layout

| Path | What it is |
|---|---|
| `playbooks/upgrade_prehook.yml` | Prehook job: checks, gate, EUS worker pause, evidence |
| `playbooks/upgrade_posthook.yml` | Posthook job: EUS unpause/wait, validation, evidence |
| `playbooks/trigger_upgrade.yml` | Creates/updates the ClusterCurator (single-hop or EUS) |
| `playbooks/onboard_cluster.yml` | One-time setup per cluster: MSA, RBAC ManifestWork, towerAuthSecret |
| `playbooks/templates/` | ClusterCurator and spoke RBAC templates |
| `roles/spoke_auth` | Hub ➜ spoke API URL + token |
| `roles/cluster_health` | Shared health checks (pre and post) |
| `roles/preflight` | Upgrade readiness checks + `pause_workers.yml` |
| `roles/postflight` | Outcome checks + `unpause_workers.yml` |
| `roles/evidence` | JSON + Markdown report, `set_stats`, push to Git |
| `acm/hub-rbac.yaml` | Hub service account for the "ACM Hub" credential |
| `aap/` | Config-as-code for the AAP objects (`infra.aap_configuration`, from `aap/requirements.yml`) |
| `demo/pdb-blocker.yaml` | The planted failure for the demo |
| `scripts/verify_prereqs.sh` | Read-only prerequisite and onboarding check (PASS/WARN/FAIL) |
| `tests/` | Offline test: runs the hooks against a fake hub + spoke API, no cluster needed |

Each check is recorded as `PASS`, `WARN` or `FAIL`. **Only FAIL blocks the upgrade.**

| Check | Phase | Fails as |
|---|---|---|
| ClusterOperators Available, not Degraded | pre + post | FAIL |
| Nodes Ready and schedulable | pre + post | FAIL |
| MCPs Updated, not Degraded | pre + post | FAIL |
| `Upgradeable=False` on a minor hop | pre | FAIL |
| PDBs with `disruptionsAllowed: 0` | pre | FAIL |
| First hop in `availableUpdates` | pre | WARN (ClusterCurator sets the channel later) |
| Removed APIs still being called (`APIRequestCount`) | pre | WARN |
| ClusterVersion = target, `Completed` | post | FAIL |
| No ClusterOperator Progressing | post | FAIL |
| App smoke tests | post | WARN |

## Prerequisites

- An ACM hub with at least one managed OpenShift cluster
- The **Ansible Automation Platform Resource Operator** installed on the hub. ClusterCurator
  uses it to create the `AnsibleJob`s that launch the hook templates.
- The managed-serviceaccount component enabled in MultiClusterEngine:
  ```bash
  oc get multiclusterengine multiclusterengine -o jsonpath='{.spec.overrides.components}' | tr ',' '\n' | grep -A1 managedserviceaccount
  # if disabled:
  oc patch multiclusterengine multiclusterengine --type=merge -p \
    '{"spec":{"overrides":{"components":[{"name":"managedserviceaccount","enabled":true}]}}}'
  ```
- AAP 2.5+, with an EE that has `kubernetes.core`, the Python `kubernetes` client and `git`.
  If yours doesn't, build one from `execution-environment.yml`.
- A Git repo for the evidence (an empty repo with a `main` branch is enough)

Check all of this, and the lab checklist below, with one read-only script (log in to the hub first):

```bash
# local tools + hub
scripts/verify_prereqs.sh
# + onboarding, spoke access via the MSA token, AAP templates
scripts/verify_prereqs.sh -c spoke-01
EVIDENCE_REPO_URL=https://github.com/<you>/ocp-upgrade-evidence.git scripts/verify_prereqs.sh --all
```

## Setup

On zsh (the macOS default), run `setopt interactive_comments` first, so the `#` comments in
these blocks can be pasted as they are.

```bash
# 1. Hub identity for AAP
oc apply -f acm/hub-rbac.yaml
HUB_TOKEN=$(oc get secret aap-fleet-upgrade-token -n aap-fleet-upgrade -o jsonpath='{.data.token}' | base64 -d)

# 2. Push this repo to Git (the AAP project points at it)

# 3. AAP objects as code
# fill in (see below), then: ansible-vault encrypt aap/secrets.yml
cp aap/secrets.example.yml aap/secrets.yml
ansible-galaxy collection install -r collections/requirements.yml
# needs Automation Hub, see below
ansible-galaxy collection install -r aap/requirements.yml
ansible-playbook aap/configure_aap.yml -e @aap/secrets.yml --ask-vault-pass
#    Then give the hook user Execute on the two hook templates (see "aap_hook_token" below)

# 4. Onboard each managed cluster (AAP: launch "OCP Upgrade - Onboard Cluster")
#    or from the CLI:
export K8S_AUTH_HOST=https://api.hub.example.com:6443 K8S_AUTH_API_KEY=$HUB_TOKEN
ansible-playbook playbooks/onboard_cluster.yml -e cluster_name=spoke-01 \
  -e aap_hook_host=https://aap.example.com -e aap_hook_token=<token>

# 5. Check onboarding worked
oc get managedserviceaccount,manifestwork,secret -n spoke-01 | grep -E 'aap-upgrade-hooks|aap-credential'
scripts/verify_prereqs.sh -c spoke-01
```

### Installing the config-as-code collections

`collections/requirements.yml` holds only `kubernetes.core`. AAP installs it on every
project sync, and the hook playbooks need nothing else.

`aap/requirements.yml` is for `configure_aap.yml` only, which you run from your workstation.
`infra.aap_configuration` depends on `ansible.platform` and `ansible.controller`. Those are
certified collections on **Red Hat Automation Hub**, not on galaxy.ansible.com. Without
Automation Hub, `ansible-galaxy` loops for a long time ("looking at multiple versions of
infra.aap_configuration") and then fails or settles on an old version.

1. Get an offline token from https://console.redhat.com/ansible/automation-hub/token.
2. Point `ansible-galaxy` at Automation Hub first and Galaxy second, for this shell only.
   The token stays out of `ansible.cfg` and your shell history:
   ```bash
   export ANSIBLE_GALAXY_SERVER_LIST=automation_hub,galaxy
   export ANSIBLE_GALAXY_SERVER_AUTOMATION_HUB_URL=https://console.redhat.com/api/automation-hub/content/published/
   export ANSIBLE_GALAXY_SERVER_AUTOMATION_HUB_AUTH_URL=https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token
   export ANSIBLE_GALAXY_SERVER_GALAXY_URL=https://galaxy.ansible.com/
   read -rs ANSIBLE_GALAXY_SERVER_AUTOMATION_HUB_TOKEN && export ANSIBLE_GALAXY_SERVER_AUTOMATION_HUB_TOKEN

   ansible-galaxy collection install -r aap/requirements.yml
   ```

### Filling in `aap/secrets.yml`

`aap/secrets.yml` is git-ignored. Encrypt it once it's filled in:
`ansible-vault encrypt aap/secrets.yml`.

| Key | Where it comes from |
|---|---|
| `aap_hostname`, `aap_username`, `aap_password` | Your AAP admin login. For AAP 2.5+ use the platform gateway URL. Only `configure_aap.yml` uses these. |
| `project_scm_url` | This repo's HTTPS clone URL. If the repo is private, the AAP project also needs a GitHub credential. |
| `hub_api_url`, `hub_token` | The ACM hub (see below) |
| `evidence_repo_url`, `evidence_git_user`, `evidence_git_token` | The evidence repo (see below) |
| `aap_hook_token` | A token that can only launch the hook templates (see below) |

#### `hub_api_url` and `hub_token`

Log in to the hub as cluster-admin, then:

```bash
# hub_api_url, e.g. https://api.hub.example.com:6443
oc whoami --show-server

oc apply -f acm/hub-rbac.yaml
# hub_token (eyJ...)
oc get secret aap-fleet-upgrade-token -n aap-fleet-upgrade \
  -o jsonpath='{.data.token}' | base64 -d; echo
```

If the token comes back empty, wait a few seconds and run the command again. To test it:

```bash
oc --server="$(oc whoami --show-server)" \
   --token="$(oc get secret aap-fleet-upgrade-token -n aap-fleet-upgrade -o jsonpath='{.data.token}' | base64 -d)" \
   get managedclusters
```

Don't use `oc whoami -t`. That is your personal login token: it expires in about a day and
has all your permissions.

#### `evidence_repo_url`, `evidence_git_user` and `evidence_git_token`

1. Create an empty **private** repo, e.g. `ocp-upgrade-evidence`, with at least one commit on
   `main`. The evidence push fails if the branch doesn't exist.
   ```bash
   gh repo create ocp-upgrade-evidence --private --add-readme
   ```
2. Create a GitHub **fine-grained** personal access token:
   *Settings → Developer settings → Personal access tokens → Fine-grained tokens*.
   - Repository access: **Only select repositories** → the evidence repo
   - Permissions: **Contents: Read and write**, nothing else
   - An expiry that covers your demo
3. Fill in `evidence_repo_url` (the HTTPS clone URL), `evidence_git_user` (your GitHub
   username) and `evidence_git_token`.

Don't use your `gh` login token or a classic token. Those can reach all your repos, and this
one is stored in AAP.

#### `aap_hook_token`

This is the token ClusterCurator uses to launch the hook templates. Onboarding copies it into
each cluster's `aap-credential` secret on the hub, so give it as little access as possible:
a dedicated user who can only **execute** the two hook templates.

The templates only exist after `configure_aap.yml` has run, so create the user and token
first and grant the access afterwards.

1. **Create the user.** In AAP, go to *Access Management → Users → Create user*:
   username `acm-hooks`, user type **Normal user**, organization `Default`.
2. **Create a `write`-scoped token for that user.** `curl` asks for the password:
   ```bash
   # same as aap_hostname
   AAP=https://aap.example.com

   # AAP 2.5+ (platform gateway)
   curl -s -u acm-hooks -X POST "$AAP/api/gateway/v1/tokens/" \
     -H 'Content-Type: application/json' \
     -d '{"description":"ACM ClusterCurator hooks","scope":"write"}' \
     | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])'

   # AAP 2.4: use $AAP/api/v2/tokens/ instead
   ```
   Or sign in as `acm-hooks` in the UI and go to the user menu → *User details → Tokens →
   Create token*, with scope **Write**. A `read` token can't launch jobs. AAP shows the token
   only once, so copy it into `aap_hook_token`.
3. **Run `configure_aap.yml`** (step 3 above).
4. **Grant Execute.** For both *OCP Upgrade - Prehook* and *OCP Upgrade - Posthook*, go to
   *Automation Execution → Templates → (template) → User access → Add roles*, then choose user
   `acm-hooks` and the role **JobTemplate Execute**. Don't grant anything else.
5. **Verify:**
   ```bash
   read -rs AAP_TOKEN && export AAP_TOKEN AAP_HOST=https://aap.example.com
   scripts/verify_prereqs.sh
   ```
   AAP should report that the token is valid, that both hook templates prompt for variables
   on launch, and that the token can launch both. The Trigger and Onboard templates show as
   "not visible to this token", which is expected.

**Lab shortcut:** an admin token works without steps 1 and 4, but every onboarded cluster's
hub namespace would then hold full AAP admin rights. Use it only on a throwaway lab.

## Run an upgrade

```bash
# Single hop (minor or z-stream)
ansible-playbook playbooks/trigger_upgrade.yml \
  -e cluster_name=spoke-01 -e upgrade_mode=single-hop -e target_version=4.21.5

# EUS-to-EUS (control plane 4.20 -> 4.21 -> 4.22, workers reboot once)
ansible-playbook playbooks/trigger_upgrade.yml \
  -e cluster_name=spoke-01 -e upgrade_mode=eus \
  -e intermediate_version=4.21.5 -e target_version=4.22.2
```

Or launch **OCP Upgrade - Trigger** in AAP and fill in the survey.

Follow it:

```bash
oc get clustercurator spoke-01 -n spoke-01 \
  -o jsonpath='{range .status.conditions[*]}{.type}{"\t"}{.status}{"\t"}{.message}{"\n"}{end}'
oc get ansiblejob -n spoke-01
oc --context spoke-01 get clusterversion,mcp
```

## Demo script (about 10 minutes)

1. **Show the setup:** one hub credential in AAP, the ClusterCurator CR, and the two hook
   templates.
2. **Break it:** `oc --context spoke-01 apply -f demo/pdb-blocker.yaml`
3. **Trigger:** launch *OCP Upgrade - Trigger*. The prehook fails on
   *No PDBs blocking node drain*. ClusterCurator stops, and the cluster version stays the same.
4. **Show the evidence:** open `evidence/spoke-01/*_prehook_*.md` in Git. It shows a FAIL,
   which check, which job and who launched it.
5. **Fix it:** `oc --context spoke-01 delete -f demo/pdb-blocker.yaml`, then trigger again.
6. **Watch it go:** prehook PASS, then the upgrade in the ACM console, then posthook PASS.
   Git now holds the full set of pre and post evidence.

The message to land: *the problem was caught before the maintenance window was wasted, and
the audit trail wrote itself.*

## Check these against your lab first

These depend on your ACM/AAP versions, so confirm them before demo day:

- [ ] `oc explain clustercurator.spec.upgrade` lists **`intermediateUpdate`** (needed for EUS
      mode) and the hook **`type`** field. If `type` is missing, it is silently dropped, which
      is harmless.
- [ ] The managed-serviceaccount SA lands in **`open-cluster-management-agent-addon`** on the
      spoke (`oc --context spoke-01 get sa -A | grep aap-upgrade-hooks`). If not, change
      `msa_spoke_namespace` in `onboard_cluster.yml`.
- [ ] The MSA CRD version is `authentication.open-cluster-management.io/v1beta1`
      (`oc api-resources | grep managedserviceaccount`).
- [ ] The towerAuthSecret `host` works for your AAP version. For AAP 2.5+ use the platform
      gateway URL. Run a hook once and check `oc get ansiblejob -n spoke-01 -o yaml`.
- [ ] The ClusterCurator condition names (used only by `wait_for_curation=true` in the
      trigger) match what the "Follow it" command shows.
- [ ] The `ca.crt` in the MSA secret validates the spoke API certificate. If your
      API uses a custom certificate, pass `spoke_validate_certs=false` for the lab.
- [ ] **Single-node OpenShift lab:** platform PDBs allow 0 disruptions on SNO. Set
      `pdb_ignore_openshift_namespaces: true` in the hook `extra_vars`.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Hook job runs but `cluster_name` is empty | `ask_variables_on_launch` is off on the job template |
| No `AnsibleJob` created | Resource Operator not installed, or towerAuthSecret missing/wrong |
| `Secret spoke-01/aap-upgrade-hooks not found` | Cluster not onboarded, or the add-on isn't running yet |
| 403 from the spoke | ManifestWork not applied: `oc get manifestwork aap-upgrade-hooks-rbac -n spoke-01 -o yaml` |
| Re-trigger does nothing | The trigger clears `desiredCuration` first. Check it was cleared. |
| Evidence push fails | Git credential, or the branch doesn't exist yet in the evidence repo |

## Next phases

- **WF-10 Assess**, as a scheduled readiness report for the whole fleet (reuses `preflight` read-only)
- **WF-20 Pre-flight**, at T-7d and T-1h (reuses `cluster_health` and `preflight`)
- **Approval node** with ServiceNow
- **WF-30 waves**: canary ➜ wave1 ➜ wave2, picked by ACM labels (wraps `trigger_upgrade.yml`)
- **EDA**: react to ACM alerts during the soak period and hold the next wave
