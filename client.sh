#!/bin/bash
# Run by make client, client-delete and client-list. The proxy only keeps the hash of a secret: it is displayed once.
. "$(dirname "$0")/lib.sh"
set -e
action=$1 name=${2:-}

if [ "$action" = list ]; then
	kn get configmap -l llm-client=true -o custom-columns='CLIENT:.metadata.name,PROJECT:.data.project,CREATED:.metadata.creationTimestamp'
	exit
fi
# A dot is for the clients of the projects of a self-service, such as orders.billing
[[ $name =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || stop "The name of a client has lowercase letters, digits and dashes, 63 at most: $name"
found=$(kn get configmap "$name" --ignore-not-found -o json)
if [ -n "$found" ] && [ "$(jq -r '.metadata.labels["llm-client"]' <<<"$found")" != true ]; then
	stop "$name is not the name of a client: the proxy uses it"
fi

if [ "$action" = delete ]; then
	[ -n "$found" ] || stop "The client $name does not exist"
	kn delete configmap "$name"
	exit
fi
secret=sk-idig-$(od -An -v -N24 -tx1 /dev/urandom | tr -d ' \n')
hash=$(printf 'Bearer %s' "$secret" | sha256sum | cut -d' ' -f1)
jq -n --arg name "$name" --arg ns "$LLM_NAMESPACE" --arg hash "$hash" '{apiVersion: "v1", kind: "ConfigMap",
	metadata: {name: $name, namespace: $ns, labels: {"llm-client": "true"}}, data: {project: $name, sha256: $hash}}' | $APPLY -f - >&2
echo "Works within 10 seconds. The secret is displayed once:" >&2
printf 'base URL: https://%s/v1\nid:       %s\nsecret:   %s\n' "$LLM_HOSTNAME" "$name" "$secret"
