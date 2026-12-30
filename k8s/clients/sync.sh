#!/bin/bash
# Copies the clients of the Secret llm-clients to Valkey, where the gateway looks for them. Displays names, never hashes.
# No braces around a variable here: make deploy would replace it
set -uo pipefail
trap 'exit 0' TERM
sa=/var/run/secrets/kubernetes.io/serviceaccount
url="https://kubernetes.default.svc/api/v1/namespaces/$NAMESPACE/secrets/llm-clients"
# Without this container, the access ends after this time, in seconds
expiry=3600
before=

valkey() { valkey-cli -h "$VALKEY_HOST" "$@"; }
key() { printf 'dpn:SB:client:%s:%s:/' "$1" "$SUBDOMAIN"; }

sync() {
	local status lines id project hash record found old
	status=$(curl -sS --max-time 10 --cacert "$sa/ca.crt" -H @<(printf 'Authorization: Bearer %s' "$(<"$sa/token")") -o /tmp/clients -w '%{http_code}' "$url") || return 1
	case $status in
	200) ;;
	# No client yet
	404) echo '{}' >/tmp/clients ;;
	*) echo "Kubernetes refuses to give the clients: HTTP status $status"; return 1 ;;
	esac
	# Only what is complete and valid
	lines=$(jq -r '.data // {} | to_entries[] | .key as $id | (.value | @base64d | fromjson? // {}) | [$id, .project // "", .sha256 // ""]
		| select((.[0] | test("^[a-z0-9.-]+$")) and (.[1] | test("^[a-z0-9-]+$")) and (.[2] | test("^[0-9a-f]{64}$"))) | join(" ")' /tmp/clients) || return 1
	# Everything is refused if Valkey does not answer: valkey-cli does not always tell
	[ "$(valkey PING 2>/dev/null)" = PONG ] || { echo "Valkey does not answer"; return 1; }

	while read -r id project hash; do
		[ -n "$id" ] || continue
		# The gateway wants the bytes of the hash in base64
		hash=$(printf "$(sed 's/../\\x&/g' <<<"$hash")" | base64 -w0)
		record=$(jq -nc --arg id "$id" --arg project "$project" --arg hash "$hash" \
			'{identifiers: [{clientId: {value: $id, secretHash: $hash}}], plans: ["default"], groupId: $project, state: "enabled"}')
		[ "$(valkey SET "$(key "$id")" "$record" EX $expiry)" = OK ] || { echo "Valkey refuses to write"; return 1; }
	done <<<"$lines"

	# The clients that no longer exist
	found=$(valkey --scan --pattern "$(key '*')") || return 1
	while read -r old; do
		[ -n "$old" ] || continue
		id=$(cut -d: -f4 <<<"$old")
		cut -d' ' -f1 <<<"$lines" | grep -qxF -- "$id" || valkey DEL "$old" >/dev/null || return 1
	done <<<"$found"

	if [ "$lines" != "$before" ]; then echo "Clients: $(cut -d' ' -f1 <<<"$lines" | paste -sd' ')"; before=$lines; fi
	date +%s >/tmp/synced
}

while true; do
	sync
	sleep 5 &
	wait $!
done
