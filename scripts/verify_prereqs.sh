#!/bin/bash
# Checks the prerequisites in README.md (including "Check these against your lab first").
# Read-only: it creates or changes nothing on the hub, the spokes, AAP or Git.
#
#   scripts/verify_prereqs.sh                       # local tools + ACM hub
#   scripts/verify_prereqs.sh -c spoke-01           # + onboarding, spoke access via the MSA token, AAP
#   scripts/verify_prereqs.sh -c spoke-01 -c spoke-02
#   scripts/verify_prereqs.sh --all                 # every ManagedCluster except local-cluster
#
# Log in to the ACM hub with `oc` first (cluster-admin). The current context is used.
#
# Options:
#   -c, --cluster NAME   check this managed cluster (repeatable)
#   --all                check every managed cluster
#   --skip-aap           don't call the AAP API
#   -h, --help           show this help
#
# Optional environment:
#   AAP_HOST, AAP_TOKEN      check AAP with these (default: the first cluster's towerAuthSecret)
#   EVIDENCE_REPO_URL        check the evidence repo and branch can be reached
#   EVIDENCE_BRANCH          default: main
#   GIT_EVIDENCE_USER, GIT_EVIDENCE_TOKEN   credentials for a private evidence repo
#
# Exit code: 0 = no FAIL (WARNs are allowed), 1 = at least one FAIL, 2 = usage error.

cd "$(dirname "$0")/.." || exit 2

# Names that must match the playbooks and manifests in this repo
MSA_NAME=aap-upgrade-hooks                     # roles/spoke_auth, onboard_cluster.yml
MSA_SPOKE_NS=open-cluster-management-agent-addon
TOWER_SECRET=aap-credential
HUB_SA_NS=aap-fleet-upgrade                    # acm/hub-rbac.yaml
HUB_SA=aap-fleet-upgrade
HOOK_TEMPLATES=("OCP Upgrade - Prehook" "OCP Upgrade - Posthook")
OTHER_TEMPLATES=("OCP Upgrade - Trigger" "OCP Upgrade - Onboard Cluster")

OC="oc --request-timeout=20s"
CURL="curl -sS --connect-timeout 10 --max-time 30"

if [ -t 1 ]; then G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' B=$'\e[1m' D=$'\e[2m' N=$'\e[0m'
else G='' Y='' R='' B='' D='' N=''; fi

NPASS=0 NWARN=0 NFAIL=0
hint()    { if [ -n "$1" ]; then printf '        %s↳ %s%s\n' "$D" "$1" "$N"; fi; }
pass()    { NPASS=$((NPASS + 1)); printf '  %sPASS%s  %s\n' "$G" "$N" "$1"; }
warn()    { NWARN=$((NWARN + 1)); printf '  %sWARN%s  %s\n' "$Y" "$N" "$1"; hint "$2"; }
fail()    { NFAIL=$((NFAIL + 1)); printf '  %sFAIL%s  %s\n' "$R" "$N" "$1"; hint "$2"; }
info()    { printf '  %sinfo%s  %s\n' "$D" "$N" "$1"; }
section() { printf '\n%s%s%s\n' "$B" "$1" "$N"; }

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }

CLUSTERS=()
ALL=false
SKIP_AAP=false
while [ $# -gt 0 ]; do
  case $1 in
    -c|--cluster) [ $# -ge 2 ] || { usage; exit 2; }; CLUSTERS+=("$2"); shift 2 ;;
    --all)        ALL=true; shift ;;
    --skip-aap)   SKIP_AAP=true; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

TMP=$(mktemp -d) || exit 2
chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

# Read a value from the last JSON response ($TMP/out). $1 is a Python expression over `d`.
pyj() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' \
    "$TMP/out" "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
section "Local tools"

for t in oc ansible-playbook ansible-galaxy git curl python3 base64; do
  if command -v "$t" >/dev/null 2>&1; then pass "$t found"
  else fail "$t not found on PATH"; fi
done
command -v oc >/dev/null 2>&1 || { echo; echo "oc is required for the remaining checks."; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo; echo "python3 is required for the remaining checks."; exit 1; }

if command -v ansible-galaxy >/dev/null 2>&1; then
  v=$(ansible-galaxy collection list kubernetes.core 2>/dev/null | awk '$1 == "kubernetes.core" { print $2; exit }')
  if [ -z "$v" ]; then
    fail "kubernetes.core collection not installed" "ansible-galaxy collection install -r collections/requirements.yml"
  elif [ "${v%%.*}" -ge 3 ] 2>/dev/null; then
    pass "kubernetes.core $v"
  else
    fail "kubernetes.core $v is older than 3.0.0" "ansible-galaxy collection install -r collections/requirements.yml --force"
  fi

  v=$(ansible-galaxy collection list infra.aap_configuration 2>/dev/null | awk '$1 == "infra.aap_configuration" { print $2; exit }')
  if [ -n "$v" ]; then pass "infra.aap_configuration $v"
  else warn "infra.aap_configuration not installed (only aap/configure_aap.yml needs it)" \
            "ansible-galaxy collection install -r aap/requirements.yml (needs Automation Hub, see README)"; fi
fi

if command -v ansible-playbook >/dev/null 2>&1; then
  py=$(ansible-playbook --version 2>/dev/null | sed -n 's/^ *python version = .*(\(\/[^)]*\))$/\1/p' | head -1)
  [ -n "$py" ] || py=python3
  if "$py" -c 'import kubernetes' 2>/dev/null; then
    pass "Python kubernetes client importable by Ansible's Python"
  else
    fail "Python kubernetes client missing for $py" "$py -m pip install 'kubernetes>=24.2.0'"
  fi
fi

if [ -f aap/secrets.yml ]; then
  if head -1 aap/secrets.yml | grep -q '^\$ANSIBLE_VAULT'; then pass "aap/secrets.yml exists and is vault-encrypted"
  else warn "aap/secrets.yml is not vault-encrypted" "ansible-vault encrypt aap/secrets.yml"; fi
else
  warn "aap/secrets.yml not found (needed for aap/configure_aap.yml)" "cp aap/secrets.example.yml aap/secrets.yml"
fi

# ---------------------------------------------------------------------------
section "ACM hub"

if ! user=$($OC whoami 2>/dev/null); then
  fail "Not logged in to a cluster with oc" "oc login https://api.<hub>:6443"
  echo; echo "Log in to the ACM hub and run this again."; exit 1
fi
info "Context: $user @ $($OC whoami --show-server 2>/dev/null)"

if [ "$($OC auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ]; then
  pass "Logged-in user is cluster-admin"
else
  warn "Logged-in user is not cluster-admin, so some checks may show false failures"
fi

phase=$($OC get multiclusterhub -A -o jsonpath='{.items[0].status.phase}' 2>/dev/null)
case $phase in
  Running) pass "MultiClusterHub is Running" ;;
  "")      fail "No MultiClusterHub found: this is not an ACM hub" ;;
  *)       warn "MultiClusterHub phase is $phase (expected Running)" ;;
esac

crd_check() {  # crd  description  hint
  if $OC get crd "$1" >/dev/null 2>&1; then pass "$2 ($1)"
  else fail "$2 missing: CRD $1 not found" "$3"; fi
}
crd_check managedclusters.cluster.open-cluster-management.io "ManagedCluster API" ""
crd_check clustercurators.cluster.open-cluster-management.io "ClusterCurator API" ""
crd_check manifestworks.work.open-cluster-management.io "ManifestWork API" ""
crd_check managedclusteraddons.addon.open-cluster-management.io "ManagedClusterAddOn API" ""
crd_check managedserviceaccounts.authentication.open-cluster-management.io "ManagedServiceAccount API" \
  "Enable the managedserviceaccount component in MultiClusterEngine (see README Prerequisites)"
crd_check ansiblejobs.tower.ansible.com "AAP Resource Operator (AnsibleJob API)" \
  "Install the Ansible Automation Platform Resource Operator on the hub"

msa_versions=$($OC get crd managedserviceaccounts.authentication.open-cluster-management.io \
  -o jsonpath='{.spec.versions[?(@.served==true)].name}' 2>/dev/null)
if [ -n "$msa_versions" ]; then
  if echo " $msa_versions " | grep -q ' v1beta1 '; then pass "ManagedServiceAccount serves v1beta1"
  else fail "ManagedServiceAccount serves [$msa_versions], not v1beta1" \
            "Update apiVersion in playbooks/onboard_cluster.yml"; fi
fi

mce=$($OC get multiclusterengine -o jsonpath='{.items[0].spec.overrides.components[?(@.name=="managedserviceaccount")].enabled}' 2>/dev/null)
if $OC get clustermanagementaddon managed-serviceaccount >/dev/null 2>&1; then
  pass "managed-serviceaccount add-on is enabled on the hub"
elif [ "$mce" = false ]; then
  fail "managedserviceaccount is disabled in MultiClusterEngine" \
    "oc patch multiclusterengine multiclusterengine --type=merge -p '{\"spec\":{\"overrides\":{\"components\":[{\"name\":\"managedserviceaccount\",\"enabled\":true}]}}}'"
else
  fail "ClusterManagementAddOn managed-serviceaccount not found" \
    "Enable the managedserviceaccount component in MultiClusterEngine (see README Prerequisites)"
fi

CC_API=--api-version=cluster.open-cluster-management.io/v1beta1
if $OC explain clustercurator.spec.upgrade.intermediateUpdate $CC_API >/dev/null 2>&1; then
  pass "ClusterCurator supports spec.upgrade.intermediateUpdate (EUS mode)"
else
  warn "ClusterCurator has no spec.upgrade.intermediateUpdate: EUS mode will not work, single-hop is fine"
fi
if $OC explain clustercurator.spec.upgrade.prehook.type $CC_API >/dev/null 2>&1; then
  pass "ClusterCurator hooks support the type field"
else
  warn "ClusterCurator hooks have no type field (it is dropped silently, which is harmless)"
fi

# Hub identity for AAP (acm/hub-rbac.yaml)
if [ -n "$($OC get secret aap-fleet-upgrade-token -n "$HUB_SA_NS" -o jsonpath='{.data.token}' 2>/dev/null)" ]; then
  pass "Hub service account token exists ($HUB_SA_NS/aap-fleet-upgrade-token)"
else
  fail "Hub service account token missing" "oc apply -f acm/hub-rbac.yaml"
fi
as="system:serviceaccount:$HUB_SA_NS:$HUB_SA"
missing=""
for p in "list managedclusters.cluster.open-cluster-management.io" \
         "create clustercurators.cluster.open-cluster-management.io" \
         "patch clustercurators.cluster.open-cluster-management.io" \
         "create managedserviceaccounts.authentication.open-cluster-management.io" \
         "create managedclusteraddons.addon.open-cluster-management.io" \
         "create manifestworks.work.open-cluster-management.io" \
         "get secrets" "create secrets" \
         "list ansiblejobs.tower.ansible.com"; do
  r=$($OC auth can-i $p --all-namespaces --as="$as" 2>/dev/null)
  case $r in
    yes) ;;
    no)  missing="$missing, $p" ;;
    *)   missing="unknown"; break ;;
  esac
done
case $missing in
  "")      pass "Hub service account has the RBAC the playbooks need" ;;
  unknown) warn "Could not check hub service account RBAC (impersonation not allowed?)" ;;
  *)       fail "Hub service account cannot:${missing#,}" "oc apply -f acm/hub-rbac.yaml" ;;
esac

spokes=$($OC get managedclusters -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -vx local-cluster)
if [ -n "$spokes" ]; then
  pass "Managed clusters: $(echo "$spokes" | tr '\n' ' ')"
else
  fail "No managed clusters other than local-cluster"
fi

if $ALL; then
  while IFS= read -r s; do [ -n "$s" ] && CLUSTERS+=("$s"); done <<< "$spokes"
fi

# ---------------------------------------------------------------------------
AAP_SOURCE_HOST=""
AAP_SOURCE_TOKEN=""

check_cluster() {
  local c=$1 url avail token_b64 ca_b64 cv code rc k s
  section "Managed cluster: $c"

  if ! $OC get managedcluster "$c" >/dev/null 2>&1; then
    fail "ManagedCluster $c not found on the hub"
    return
  fi
  avail=$($OC get managedcluster "$c" -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}')
  if [ "$avail" = True ]; then pass "ManagedCluster is Available"
  else fail "ManagedCluster is not Available (status: ${avail:-unknown})"; fi

  vendor=$($OC get managedcluster "$c" -o jsonpath='{.metadata.labels.vendor}')
  ocpv=$($OC get managedcluster "$c" -o jsonpath='{.metadata.labels.openshiftVersion}')
  if [ "$vendor" = OpenShift ]; then pass "OpenShift ${ocpv:-(version unknown)}"
  else fail "vendor label is '${vendor:-none}', not OpenShift"; fi

  url=$($OC get managedcluster "$c" -o jsonpath='{.spec.managedClusterClientConfigs[0].url}')
  if [ -n "$url" ]; then pass "API URL: $url"
  else warn "No API URL in managedClusterClientConfigs" "Pass spoke_api_url in the hook extra_vars"; fi

  # --- onboarding (playbooks/onboard_cluster.yml)
  local onboard_hint="Run playbooks/onboard_cluster.yml for $c (or AAP: OCP Upgrade - Onboard Cluster)"
  if ! $OC get managedclusteraddon managed-serviceaccount -n "$c" >/dev/null 2>&1; then
    fail "managed-serviceaccount add-on not enabled for $c" "$onboard_hint"
  else
    s=$($OC get managedclusteraddon managed-serviceaccount -n "$c" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')
    if [ "$s" = True ]; then pass "managed-serviceaccount add-on is Available"
    else fail "managed-serviceaccount add-on is not Available (status: ${s:-unknown})" \
              "oc get managedclusteraddon managed-serviceaccount -n $c -o yaml"; fi
  fi

  if $OC get managedserviceaccount "$MSA_NAME" -n "$c" >/dev/null 2>&1; then
    pass "ManagedServiceAccount $MSA_NAME exists"
  else
    fail "ManagedServiceAccount $MSA_NAME not found" "$onboard_hint"
  fi

  token_b64=$($OC get secret "$MSA_NAME" -n "$c" -o jsonpath='{.data.token}' 2>/dev/null)
  ca_b64=$($OC get secret "$MSA_NAME" -n "$c" -o jsonpath='{.data.ca\.crt}' 2>/dev/null)
  if [ -n "$token_b64" ] && [ -n "$ca_b64" ]; then
    pass "Token secret $c/$MSA_NAME has token and ca.crt"
  else
    fail "Token secret $c/$MSA_NAME missing or incomplete" \
      "Wait for the add-on to sync it, or: $onboard_hint"
  fi

  s=$($OC get manifestwork "$MSA_NAME-rbac" -n "$c" \
      -o jsonpath='{.status.conditions[?(@.type=="Applied")].status}/{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)
  case $s in
    True/True) pass "ManifestWork $MSA_NAME-rbac is Applied and Available" ;;
    "")        fail "ManifestWork $MSA_NAME-rbac not found" "$onboard_hint" ;;
    *)         fail "ManifestWork $MSA_NAME-rbac is not applied (Applied/Available = $s)" \
                    "oc get manifestwork $MSA_NAME-rbac -n $c -o yaml" ;;
  esac

  local th tt tl
  th=$($OC get secret "$TOWER_SECRET" -n "$c" -o jsonpath='{.data.host}' 2>/dev/null)
  tt=$($OC get secret "$TOWER_SECRET" -n "$c" -o jsonpath='{.data.token}' 2>/dev/null)
  tl=$($OC get secret "$TOWER_SECRET" -n "$c" -o jsonpath='{.metadata.labels.cluster\.open-cluster-management\.io/type}' 2>/dev/null)
  if [ -n "$th" ] && [ -n "$tt" ]; then
    th=$(printf '%s' "$th" | base64 --decode)
    pass "towerAuthSecret $c/$TOWER_SECRET has host ($th) and token"
    [ "$tl" = ansible ] || warn "towerAuthSecret is missing the label cluster.open-cluster-management.io/type=ansible"
    if [ -z "$AAP_SOURCE_HOST" ]; then
      AAP_SOURCE_HOST=$th
      AAP_SOURCE_TOKEN=$(printf '%s' "$tt" | base64 --decode)
    fi
  else
    fail "towerAuthSecret $c/$TOWER_SECRET missing or incomplete" "$onboard_hint"
  fi

  # --- the spoke itself, reached the same way the hooks reach it
  if [ -z "$url" ] || [ -z "$token_b64" ] || [ -z "$ca_b64" ]; then
    warn "Skipping spoke API checks (no API URL or token)"
    return
  fi
  printf 'Authorization: Bearer %s\n' "$(printf '%s' "$token_b64" | base64 --decode)" > "$TMP/spoke.hdr"
  printf '%s' "$ca_b64" | base64 --decode > "$TMP/spoke-ca.crt"
  local tls=(--cacert "$TMP/spoke-ca.crt")

  code=$($CURL "${tls[@]}" -H @"$TMP/spoke.hdr" -o "$TMP/out" -w '%{http_code}' \
         "$url/apis/config.openshift.io/v1/clusterversions/version" 2>/dev/null)
  rc=$?
  if [ $rc -eq 60 ] || [ $rc -eq 35 ] || [ $rc -eq 77 ]; then
    tls=(-k)
    code=$($CURL -k -H @"$TMP/spoke.hdr" -o "$TMP/out" -w '%{http_code}' \
           "$url/apis/config.openshift.io/v1/clusterversions/version" 2>/dev/null)
    rc=$?
    [ $rc -eq 0 ] && warn "ca.crt in $c/$MSA_NAME does not validate the spoke API certificate" \
                          "For the lab, pass spoke_validate_certs=false in the hook extra_vars"
  fi
  case $code in
    200) cv=$(pyj 'd["status"]["desired"]["version"]')
         pass "Spoke API reachable with the MSA token (ClusterVersion ${cv:-?})" ;;
    401) fail "Spoke rejected the MSA token (401)" "Token expired or not synced yet: oc get managedserviceaccount $MSA_NAME -n $c -o yaml"; return ;;
    403) fail "MSA token cannot read ClusterVersion on the spoke (403)" \
              "RBAC not delivered, or the SA is not in $MSA_SPOKE_NS: oc get manifestwork $MSA_NAME-rbac -n $c -o yaml" ;;
    *)   fail "Cannot reach the spoke API at $url (curl rc=$rc, HTTP ${code:-none})"; return ;;
  esac

  # Which namespace did the SA land in? (SelfSubjectReview, Kubernetes 1.28+ / OCP 4.15+)
  echo '{"apiVersion":"authentication.k8s.io/v1","kind":"SelfSubjectReview"}' > "$TMP/ssr.json"
  code=$($CURL "${tls[@]}" -H @"$TMP/spoke.hdr" -H 'Content-Type: application/json' -o "$TMP/out" -w '%{http_code}' \
         -X POST --data @"$TMP/ssr.json" "$url/apis/authentication.k8s.io/v1/selfsubjectreviews" 2>/dev/null)
  if [ "$code" = 201 ] || [ "$code" = 200 ]; then
    who=$(pyj 'd["status"]["userInfo"]["username"]')
    if [ "$who" = "system:serviceaccount:$MSA_SPOKE_NS:$MSA_NAME" ]; then
      pass "Spoke SA is $MSA_SPOKE_NS/$MSA_NAME"
    else
      fail "Spoke SA is $who, but the RBAC binds $MSA_SPOKE_NS/$MSA_NAME" \
           "Change msa_spoke_namespace in playbooks/onboard_cluster.yml and onboard again"
    fi
  fi

  # The least-privilege RBAC from spoke-rbac-manifestwork.yaml.j2
  missing=""
  for k in "config.openshift.io clusterversions list" \
           "config.openshift.io clusteroperators list" \
           "_ nodes list" \
           "machineconfiguration.openshift.io machineconfigpools list" \
           "machineconfiguration.openshift.io machineconfigpools patch" \
           "policy poddisruptionbudgets list" \
           "apiserver.openshift.io apirequestcounts list"; do
    set -- $k
    g=$1; [ "$g" = _ ] && g=""
    printf '{"apiVersion":"authorization.k8s.io/v1","kind":"SelfSubjectAccessReview","spec":{"resourceAttributes":{"group":"%s","resource":"%s","verb":"%s"}}}' \
      "$g" "$2" "$3" > "$TMP/ssar.json"
    $CURL "${tls[@]}" -H @"$TMP/spoke.hdr" -H 'Content-Type: application/json' -o "$TMP/out" \
      -X POST --data @"$TMP/ssar.json" "$url/apis/authorization.k8s.io/v1/selfsubjectaccessreviews" 2>/dev/null
    [ "$(pyj 'd["status"]["allowed"]')" = True ] || missing="$missing, $3 $2"
  done
  if [ -z "$missing" ]; then pass "Spoke SA has the RBAC the hooks need"
  else fail "Spoke SA cannot:${missing#,}" "oc get manifestwork $MSA_NAME-rbac -n $c -o yaml"; fi

  # Single-node OpenShift: platform PDBs allow 0 disruptions
  code=$($CURL "${tls[@]}" -H @"$TMP/spoke.hdr" -o "$TMP/out" -w '%{http_code}' "$url/api/v1/nodes" 2>/dev/null)
  if [ "$code" = 200 ]; then
    n=$(pyj 'len(d["items"])')
    if [ "$n" = 1 ]; then
      warn "Single-node cluster: the PDB check will FAIL on platform PDBs" \
           "Set pdb_ignore_openshift_namespaces: true in the hook extra_vars"
    else
      info "$n nodes"
    fi
  fi
}

for c in "${CLUSTERS[@]}"; do check_cluster "$c"; done
rm -f "$TMP/spoke.hdr" "$TMP/spoke-ca.crt"

# ---------------------------------------------------------------------------
section "Ansible Automation Platform"

AAP_HOST=${AAP_HOST:-$AAP_SOURCE_HOST}
AAP_TOKEN=${AAP_TOKEN:-$AAP_SOURCE_TOKEN}
if $SKIP_AAP; then
  info "Skipped (--skip-aap)"
elif [ -z "$AAP_HOST" ] || [ -z "$AAP_TOKEN" ]; then
  warn "Skipped: no AAP host/token" "Pass -c <onboarded cluster>, or set AAP_HOST and AAP_TOKEN"
else
  AAP_HOST=${AAP_HOST%/}
  printf 'Authorization: Bearer %s\n' "$AAP_TOKEN" > "$TMP/aap.hdr"
  base=""
  for p in /api/controller/v2 /api/v2; do
    code=$($CURL -o "$TMP/out" -w '%{http_code}' "$AAP_HOST$p/ping/" 2>/dev/null)
    if [ "$code" = 200 ]; then base="$AAP_HOST$p"; break; fi
  done
  if [ -z "$base" ]; then
    fail "AAP controller API not reachable at $AAP_HOST" "Check the host in the towerAuthSecret (AAP 2.5+: the platform gateway URL)"
  else
    pass "AAP controller API at $base (version $(pyj 'd["version"]'))"
    [ "${base##*/api/}" = v2 ] && warn "$AAP_HOST answers on /api/v2 only (AAP 2.4 or a direct controller URL)" \
                                       "For AAP 2.5+, use the platform gateway URL as the towerAuthSecret host"

    code=$($CURL -H @"$TMP/aap.hdr" -o "$TMP/out" -w '%{http_code}' "$base/me/" 2>/dev/null)
    if [ "$code" = 200 ]; then
      pass "AAP token is valid (user $(pyj 'd["results"][0]["username"]'))"

      for t in "${HOOK_TEMPLATES[@]}" "${OTHER_TEMPLATES[@]}"; do
        $CURL -H @"$TMP/aap.hdr" -o "$TMP/out" "$base/job_templates/?name=${t// /%20}" 2>/dev/null
        id=$(pyj 'd["results"][0]["id"] if d["count"] else ""')
        hook=false
        for h in "${HOOK_TEMPLATES[@]}"; do [ "$h" = "$t" ] && hook=true; done
        if [ -z "$id" ]; then
          if $hook; then fail "Job template '$t' not found or not visible to this token" \
                              "ansible-playbook aap/configure_aap.yml -e @aap/secrets.yml --ask-vault-pass"
          else info "Job template '$t' not visible to this token (fine for an execute-only hook token)"; fi
          continue
        fi
        ask=$(pyj 'd["results"][0]["ask_variables_on_launch"]')
        if $hook; then
          if [ "$ask" = True ]; then pass "'$t' exists and prompts for variables on launch"
          else fail "'$t' has ask_variables_on_launch off: cluster_name will be dropped"; fi
          code=$($CURL -H @"$TMP/aap.hdr" -o "$TMP/out" -w '%{http_code}' "$base/job_templates/$id/launch/" 2>/dev/null)
          if [ "$code" = 200 ]; then pass "Token can launch '$t'"
          else fail "Token cannot launch '$t' (HTTP $code)" "Give the token's user Execute on the template"; fi
        else
          pass "'$t' exists"
        fi
      done
    else
      fail "AAP rejected the token (HTTP $code)" "Create a new token and update the towerAuthSecret (onboard the cluster again)"
    fi
  fi
  rm -f "$TMP/aap.hdr"
fi

# ---------------------------------------------------------------------------
section "Evidence Git repo"

if [ -z "${EVIDENCE_REPO_URL:-}" ]; then
  warn "Skipped: EVIDENCE_REPO_URL not set"
else
  branch=${EVIDENCE_BRANCH:-main}
  cat > "$TMP/askpass" <<'EOF'
#!/bin/sh
case "$1" in Username*) printf '%s\n' "$GIT_EVIDENCE_USER" ;; *) printf '%s\n' "$GIT_EVIDENCE_TOKEN" ;; esac
EOF
  chmod 700 "$TMP/askpass"
  export GIT_EVIDENCE_USER GIT_EVIDENCE_TOKEN
  if out=$(GIT_ASKPASS="$TMP/askpass" GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$EVIDENCE_REPO_URL" "$branch" 2>&1); then
    if [ -n "$out" ]; then pass "Evidence repo reachable, branch $branch exists"
    else fail "Evidence repo reachable, but branch $branch does not exist" "Push an initial commit to $branch"; fi
  else
    fail "Cannot reach the evidence repo" "Check the URL and GIT_EVIDENCE_USER / GIT_EVIDENCE_TOKEN"
  fi
fi

# ---------------------------------------------------------------------------
printf '\n%sSummary:%s %s%d PASS%s, %s%d WARN%s, %s%d FAIL%s\n' \
  "$B" "$N" "$G" "$NPASS" "$N" "$Y" "$NWARN" "$N" "$R" "$NFAIL" "$N"
[ ${#CLUSTERS[@]} -eq 0 ] && info "No cluster checked: pass -c <name> or --all to check onboarding and spoke access"
[ "$NFAIL" -eq 0 ]
