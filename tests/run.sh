#!/bin/bash
# Offline test: run a hook against a fake hub+spoke API (tests/fakeapi.py).
# Scenarios: pre_pass, pre_pdb, pre_codegraded, pre_conditional, post_single, post_eus
#   tests/run.sh pre_pdb playbooks/upgrade_prehook.yml -e upgrade_mode=single-hop -e target_version=4.21.5
SCEN=$1; PB=$2; shift 2
cd "$(dirname "$0")/.."
python3 tests/fakeapi.py "$SCEN" & PID=$!; sleep 1
K8S_AUTH_HOST=http://127.0.0.1:8001 K8S_AUTH_API_KEY=fake K8S_AUTH_VERIFY_SSL=false \
  ansible-playbook "$PB" -e cluster_name=spoke-01 -e spoke_validate_certs=false -e mcp_wait_delay=1 "$@"
RC=$?; kill $PID; exit $RC
