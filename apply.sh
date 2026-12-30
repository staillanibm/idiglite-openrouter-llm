#!/bin/bash
# Run by make deploy: applies the manifests, then waits until the gateway serves them
. "$(dirname "$0")/lib.sh"
set -e
manifests=$(bash -o pipefail -c "$RENDER")
hash() { kn get deployment gateway -o jsonpath='{.spec.template.metadata.annotations.idig\.datapower\.ibm\.com/config-hash}' 2>/dev/null || true; }
before=$(hash)
sync=$(kn get configmap clients-sync -o jsonpath='{.data}' 2>/dev/null || true)
changed=
kubectl diff --server-side --force-conflicts -f - <<<"$manifests" >/dev/null 2>&1 || changed=1
$APPLY -f - <<<"$manifests"
# The script is a file that is already read
[ -z "$sync" ] || [ "$sync" = "$(kn get configmap clients-sync -o jsonpath='{.data}')" ] || kn rollout restart deployment/clients-sync
if [ -n "$changed" ]; then
	echo "Waiting for the operator, a minute at most"
	# It takes a while to see a change, and says until then that the gateway is ready
	for _ in {1..60}; do [ "$(hash)" = "$before" ] || break; sleep 1; done
	# The changes can come in several times
	sleep 3
fi
kn rollout status deployment/clients-sync --timeout=120s
# A configuration that the gateway refuses shows here: no need to wait until the end
end=$((SECONDS + 300))
until kn rollout status deployment/gateway --timeout=5s 2>/dev/null; do
	pod=$(kn get pod -o json | jq -r '[.items[] | select(any(.status.containerStatuses[]?; .restartCount > 1 and .ready == false))
		| select(.metadata.name | startswith("gateway-")) | .metadata.name][0] // empty')
	if [ -n "$pod" ]; then
		kn logs "$pod" --previous --tail=12 >&2 || true
		stop "The gateway does not start, see above"
	fi
	[ "$SECONDS" -lt "$end" ] || stop "The gateway is not ready: kubectl -n $LLM_NAMESPACE describe pod"
done
echo
echo "https://$LLM_HOSTNAME/v1. To give an access: make client NAME=team-a"
