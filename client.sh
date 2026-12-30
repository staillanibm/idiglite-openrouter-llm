#!/bin/bash
# Run by make client, client-delete and client-list. A client is an id, its project, and the hash of its secret, which is displayed once.
# It is in Vault with SECRETS_MODE=vault, in the Secret llm-clients otherwise.
. "$(dirname "$0")/lib.sh"
set -e
action=$1 name=${2:-}

if [ "$action" = list ]; then
	kn get secret llm-clients --ignore-not-found -o json | jq -rs '["CLIENT", "PROJECT"], (.[0].data // {} | to_entries[] | [.key, (.value | @base64d | fromjson.project)]) | @tsv' | column -t
	exit
fi
# A dot is for the clients of the projects of a self-service, such as orders.billing
[[ $name =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || stop "The name of a client has lowercase letters, digits and dashes, 63 at most: $name"

if [ "$SECRETS_MODE" = vault ]; then
	[ -n "${VAULT_TOKEN:-}" ] || stop "Set VAULT_TOKEN in project.env: the clients are in Vault"
	mount=$(vault_mount)
	[ -n "$mount" ] || stop "The ClusterSecretStore $VAULT_STORE_NAME does not exist, or does not read Vault"
	path=$LLM_NAMESPACE/provisioned/clients/$name
	# Takes the expected HTTP status, then the arguments of vault
	write() {
		local expected=$1 status
		shift
		status=$(vault "$@") || stop "Vault cannot be reached at $VAULT_ADDR"
		[ "$status" = "$expected" ] || stop "Vault refuses to write $mount/$path: HTTP status $status"
		# Read at once, instead of within 30 seconds
		kn annotate externalsecret.external-secrets.io llm-clients "force-sync=$(date +%s%N)" --overwrite >/dev/null
	}
fi

if [ "$action" = delete ]; then
	if [ "$SECRETS_MODE" = vault ]; then
		write 204 "$mount/metadata/$path" -X DELETE
	elif [ -n "$(kn get secret llm-clients --ignore-not-found -o name)" ]; then
		kn patch secret llm-clients --type=merge -p "{\"data\": {\"$name\": null}}" >/dev/null
	fi
	echo "Refused within 10 seconds: $name"
	exit
fi
secret=sk-idig-$(od -An -v -N24 -tx1 /dev/urandom | tr -d ' \n')
hash=$(printf 'Bearer %s' "$secret" | sha256sum | cut -d' ' -f1)
client=$(jq -nc --arg name "$name" --arg hash "$hash" '{project: $name, sha256: $hash}')
if [ "$SECRETS_MODE" = vault ]; then
	write 200 "$mount/data/$path" -X POST -H 'Content-Type: application/json' --data-binary @- <<<"{\"data\": $client}"
else
	[ -n "$(kn get secret llm-clients --ignore-not-found -o name)" ] || kn create secret generic llm-clients >/dev/null
	jq -nc --arg name "$name" --arg client "$client" '{data: {($name): ($client | @base64)}}' | kn patch secret llm-clients --type=merge --patch-file /dev/stdin >/dev/null
fi
echo "Works within 10 seconds. The secret is displayed once:" >&2
printf 'base URL: https://%s/v1\nid:       %s\nsecret:   %s\n' "$LLM_HOSTNAME" "$name" "$secret"
