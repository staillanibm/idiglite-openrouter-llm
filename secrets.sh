#!/bin/bash
# Run by make deploy and make secrets. Gives the proxy the key of OpenRouter: from secrets.env with SECRETS_MODE=local, from Vault with
# SECRETS_MODE=vault. Displays names, never values.
. "$(dirname "$0")/lib.sh"
set -e

# The images are those of the platform: so are the credentials of the registry, if it has some
registry=$(kubectl -n "$IDIG_NAMESPACE" get secret idig-registry --ignore-not-found -o json)
[ -z "$registry" ] || jq --arg ns "$LLM_NAMESPACE" '{apiVersion, kind, type, data,
	metadata: {name: .metadata.name, namespace: $ns, labels: {"app.kubernetes.io/part-of": "llm-openrouter"}}}' <<<"$registry" | $APPLY -f -

external=$(kubectl get crd externalsecrets.external-secrets.io --ignore-not-found -o name)

if [ "$SECRETS_MODE" = local ]; then
	manifests=$(bash -o pipefail -c "$RENDER_LOCAL_SECRETS") || stop "secrets.env is not valid: compare it with secrets.env.example"
	# Those of the other mode, without their Secrets
	[ -z "$external" ] || kn delete externalsecret.external-secrets.io openrouter --cascade=orphan --ignore-not-found
	$APPLY -f - <<<"$manifests"
	exit
fi

# Writes secrets.env to Vault, if it is filled in and if there is a token. The other keys at that path are kept
if [ -n "${VAULT_TOKEN:-}" ] && [ -f secrets.env ]; then
	values=$(secret_values) || stop "secrets.env cannot be read"
	if [ "$(jq length <<<"$values")" -gt 0 ]; then
		mount=$(vault_mount)
		[ -n "$mount" ] || stop "The ClusterSecretStore $VAULT_STORE_NAME does not exist, or does not read Vault"
		path=$mount/data/$VAULT_LLM_PATH
		status=$(vault "$path") || stop "Vault cannot be reached at $VAULT_ADDR"
		case $status in
		200 | 404) ;;
		*) stop "Vault refuses to read $mount/$VAULT_LLM_PATH: HTTP status $status" ;;
		esac
		# "cas": refused if someone else writes in the meantime
		body=$(jq --slurpfile old "$dir/answer" '($old[0].data // {}) as $o
			| {options: {cas: ($o.metadata.version // 0)}, data: (($o.data // {}) + .)}' <<<"$values") || stop "Vault gave an unexpected answer"
		# Nothing to write if Vault has these values
		if ! jq -e --slurpfile old "$dir/answer" '.data == ($old[0].data.data // {})' <<<"$body" >/dev/null; then
			# The values go through the standard input: they are not in the process list
			status=$(vault "$path" -X POST -H 'Content-Type: application/json' --data-binary @- <<<"$body") || stop "Vault cannot be reached at $VAULT_ADDR"
			[ "$status" = 200 ] || stop "Vault refuses to write $mount/$VAULT_LLM_PATH: HTTP status $status"
			echo "Written to $mount/$VAULT_LLM_PATH in Vault: $(jq -r 'keys | join(", ")' <<<"$values")"
		fi
	fi
fi
bash -o pipefail -c "$RENDER_VAULT_SECRETS" | $APPLY -f -
# Read at once, instead of within 10 minutes
kn annotate externalsecret.external-secrets.io openrouter "force-sync=$(date +%s)" --overwrite >/dev/null
kn wait --for=condition=Ready externalsecret.external-secrets.io/openrouter --timeout=60s || stop "Vault does not have OPENROUTER_API_KEY at $VAULT_LLM_PATH.
Write it there, or fill in secrets.env, and VAULT_TOKEN in project.env"
