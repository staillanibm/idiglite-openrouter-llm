#!/bin/bash
# Same as "make precheck", which provides the values of project.env. Read-only: nothing is changed.
# Fails if something prevents the installation; a warning or a skipped check does not count as a failure.
cd "$(dirname "$0")" || exit 1
[ -n "${RENDER:-}" ] || exec make --no-print-directory precheck
. ./lib.sh

check_tools() {
	local tool absent=0
	section Tools
	for tool in kubectl flux jq curl; do
		if command -v "$tool" >/dev/null; then
			ok "$tool is installed"
		else
			fail "$tool is missing"
			absent=1
		fi
	done
	return $absent
}

# Takes a variable, the pattern of its values, and what to do
valid() { [[ ${!1} =~ ^($2)$ ]] || { fail "$1 is not valid: ${!1}" "$3"; bad=1; }; }

check_values() {
	local v bad=0 out label='[a-z0-9]([a-z0-9-]*[a-z0-9])?' amount='[0-9]+(\.[0-9]+)?'
	section project.env
	for v in LLM_NAMESPACE IDIG_NAMESPACE GATEWAY_NAME GATEWAY_NAMESPACE TLS_ISSUER_NAME; do valid $v "$label" "Lowercase letters, digits and dashes"; done
	valid LLM_HOSTNAME "$label(\.$label)+" "Lowercase, without https://, such as llm-openrouter.example.com"
	valid REGISTRY_URL '[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)*' "Without https://, nor / at the end"
	valid IDIG_VERSION '[A-Za-z0-9_][A-Za-z0-9_.-]*' "Such as 12.1.1.4-latest"
	valid IMAGE_PULL_POLICY 'IfNotPresent|Always|Never' "IfNotPresent, Always or Never"
	valid NODE_ARCH 'amd64|arm64' "amd64 or arm64"
	valid MIN_REPLICAS '[1-9][0-9]*' "At least 1"
	valid MAX_REPLICAS '[1-9][0-9]*' "At least 2"
	valid COST_LIMIT_USD_PER_DAY "$amount" "An amount in dollars, such as 5"
	valid COST_LIMIT_USD_PER_PROJECT_PER_DAY "$amount" "An amount in dollars, such as 2"
	for v in PII_ADAPTER_URL GUARDRAIL_ADAPTER_URL; do valid $v 'https://[^ ]+[^/ ]' "It starts with https://, without / at the end"; done
	valid OTLP_ENDPOINT 'https?://[^ ]+' "Such as http://tempo.observability.svc:4317"
	valid TLS_ISSUER_KIND 'ClusterIssuer|Issuer' "ClusterIssuer or Issuer"
	valid SECRETS_MODE 'local|vault' "local or vault"
	if [ "$SECRETS_MODE" = vault ]; then
		valid VAULT_STORE_NAME "$label" "Lowercase letters, digits and dashes"
		valid VAULT_LLM_PATH '[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*' "Without the KV mount, nor / at either end, such as llm-openrouter/proxy"
	fi
	if [ "$bad" -eq 0 ] && [ "$MAX_REPLICAS" -le "$MIN_REPLICAS" ]; then fail "MAX_REPLICAS must be greater than MIN_REPLICAS"; bad=1; fi
	[ "$bad" -eq 1 ] || ok "The values are valid"
	if [ -n "${VAULT_TOKEN:-}" ] && [ -n "$(find project.env \( -perm -040 -o -perm -004 \))" ]; then
		warn "Other users of this machine can read project.env, which holds VAULT_TOKEN" "chmod 600 project.env"
	fi
	if out=$(bash -o pipefail -c "$RENDER && $RENDER_VAULT_SECRETS" 2>&1 >/dev/null); then
		ok "The manifests can be rendered"
	else
		fail "The manifests cannot be rendered: $(tail -n1 <<<"$out")" "make build"
	fi
}

check_models() {
	local list name model input output now
	section Models
	if ! list=$(curl -sSf --max-time 20 https://openrouter.ai/api/v1/models 2>/dev/null); then
		skip "The models and their prices" "This machine cannot reach https://openrouter.ai"
		return
	fi
	while IFS=$'\t' read -r name model input output; do
		now=$(jq -r --arg m "$model" --argjson i "$input" --argjson o "$output" '
			def near($a; $b): ($a - $b | fabs) <= 0.001 * $b;
			[.data[] | select(.id == $m) | .pricing | (.prompt | tonumber * 1000) as $pi | (.completion | tonumber * 1000) as $po
			| if near($pi; $i) and near($po; $o) then "same" else "\($pi * 1e7 | round / 1e7) and \($po * 1e7 | round / 1e7)" end][0] // "absent"' <<<"$list")
		case $now in
		same) ok "$name exists, at the price of k8s/api.yaml" ;;
		absent) fail "$name: OpenRouter does not have $model" "Fix it in k8s/api.yaml: https://openrouter.ai/models" ;;
		*) warn "$name: the price has changed, it is now $now dollars per 1,000 tokens" "Fix pricing in k8s/api.yaml: the spend limits use it" ;;
		esac
	done < <(models)
}

# Takes the address of an adapter: checks that its service answers
check_adapter() {
	local name=$1 host=${2#https://} service namespace
	host=${host%%[:/]*}
	if ! [[ $host =~ ^([a-z0-9-]+)\.([a-z0-9-]+)\.svc(\..*)?$ ]]; then
		skip "The $name adapter" "It is not a service of this cluster: $host"
		return
	fi
	service=${BASH_REMATCH[1]} namespace=${BASH_REMATCH[2]}
	if k -n "$namespace" get endpointslices -l "kubernetes.io/service-name=$service" -o json 2>/dev/null \
		| jq -e 'any(.items[].endpoints[]?; .conditions.ready)' >/dev/null; then
		ok "The $name adapter is available"
	else
		fail "The $name adapter $namespace/$service is not available" "kubectl -n $namespace get service,pod"
	fi
}

check_needs() {
	local out
	section "Needs of the proxy"
	if [ "$(k auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ]; then
		ok "You are an administrator of the cluster"
	else
		fail "You are not an administrator of the cluster" "Needed to create the namespace and the rights of its pods"
	fi
	if [[ $(k -n "$IDIG_NAMESPACE" get deployment idig-gw-operator -o jsonpath='{.status.readyReplicas}' 2>/dev/null) == [1-9]* ]]; then
		ok "The operator of Interact Gateway Lite is available"
	else
		fail "The operator of Interact Gateway Lite is not available in $IDIG_NAMESPACE" "Install the platform, or fix IDIG_NAMESPACE"
	fi
	if [[ $(k -n "$IDIG_NAMESPACE" get deployment valkey -o jsonpath='{.status.readyReplicas}' 2>/dev/null) == [1-9]* ]]; then
		ok "Valkey is available"
	else
		fail "Valkey is not available in $IDIG_NAMESPACE" "Without it, the gateway refuses every call"
	fi
	if [[ $(k -n "$IDIG_NAMESPACE" get deployment idig-embedding -o jsonpath='{.status.readyReplicas}' 2>/dev/null) == [1-9]* ]]; then
		ok "The embedding service is available"
	else
		warn "The embedding service is not available" "The cache will only answer the exact repeats"
	fi
	if k -n "$IDIG_NAMESPACE" get secret idig-registry >/dev/null 2>&1; then
		ok "The platform has the credentials of the registry: make deploy copies them"
	else
		skip "The credentials of the registry" "The platform has none: fine if the cluster can already get the images"
	fi
	check_adapter "personal data" "$PII_ADAPTER_URL"
	check_adapter guardrail "$GUARDRAIL_ADAPTER_URL"
	if [ "$TLS_ISSUER_KIND" = ClusterIssuer ]; then
		out=$(condition "clusterissuer.cert-manager.io/$TLS_ISSUER_NAME" Ready)
		if [[ $out == True* ]]; then ok "The issuer $TLS_ISSUER_NAME is ready"; else fail "The issuer $TLS_ISSUER_NAME is not ready: ${out#False }" "kubectl get clusterissuer"; fi
	else
		skip "The issuer $TLS_ISSUER_NAME" "It must be in the namespace $LLM_NAMESPACE"
	fi
	if k get --raw /apis/metrics.k8s.io/v1beta1 >/dev/null 2>&1; then
		ok "The cluster measures the CPU of the pods, for the autoscaler"
	else
		warn "The cluster does not measure the CPU of the pods: the autoscaler will do nothing" "Install metrics-server"
	fi
	out=$(condition "gateway.gateway.networking.k8s.io/$GATEWAY_NAME" Programmed -n "$GATEWAY_NAMESPACE")
	if [[ $out == True* ]]; then
		ok "The Gateway $GATEWAY_NAMESPACE/$GATEWAY_NAME is ready"
	elif k get crd httproutes.gateway.networking.k8s.io >/dev/null 2>&1; then
		warn "The Gateway $GATEWAY_NAMESPACE/$GATEWAY_NAME is not ready: only the pods of the cluster will reach the proxy" "kubectl get gateway -A"
	else
		fail "The cluster does not have the Gateway API"
	fi
}

check_secrets() {
	local out
	section Secrets
	if [ -f secrets.env ] && [ -n "$(find secrets.env \( -perm -040 -o -perm -004 \))" ]; then
		warn "Other users of this machine can read secrets.env" "chmod 600 secrets.env"
	fi
	if [ "$SECRETS_MODE" = local ]; then
		if [ ! -f secrets.env ]; then
			fail "secrets.env is missing" "cp secrets.env.example secrets.env && chmod 600 secrets.env, then fill it in"
		elif ! bash -o pipefail -c "$RENDER_LOCAL_SECRETS" >/dev/null 2>"$dir/error"; then
			fail "secrets.env is not valid: $(sed -E 's/^jq: error \(at [^)]*\): //' "$dir/error" | tail -n1)" "Compare it with secrets.env.example"
		else
			ok "secrets.env has the key of OpenRouter"
		fi
		return
	fi
	out=$(condition "clustersecretstore.external-secrets.io/$VAULT_STORE_NAME" Ready)
	if [[ $out != True* ]]; then
		fail "The ClusterSecretStore $VAULT_STORE_NAME is not ready: ${out#False }" "Without Vault and External Secrets, set SECRETS_MODE=local"
		return
	fi
	ok "The ClusterSecretStore $VAULT_STORE_NAME is ready"
	if [[ $(condition externalsecret.external-secrets.io/openrouter Ready -n "$LLM_NAMESPACE") == True* ]]; then
		ok "Vault has the key of OpenRouter"
	elif [ -n "${VAULT_TOKEN:-}" ] && [ -f secrets.env ] && secret_values | jq -e 'has("OPENROUTER_API_KEY")' >/dev/null 2>&1; then
		ok "make deploy will write the key of OpenRouter to Vault"
	else
		skip "Vault has the key of OpenRouter" "make deploy will tell. It must be at $VAULT_LLM_PATH, in OPENROUTER_API_KEY"
	fi
}

check_existing() {
	local phase out
	section "Proxy already in the cluster"
	phase=$(k get namespace "$LLM_NAMESPACE" --ignore-not-found -o jsonpath='{.status.phase}' 2>/dev/null)
	case $phase in
	'') ok "None: the namespace $LLM_NAMESPACE will be created" ;;
	Terminating) fail "The namespace $LLM_NAMESPACE is being deleted" "Wait until it is gone" ;;
	*)
		if out=$(bash -o pipefail -c "$RENDER | $APPLY --dry-run=server -f -" 2>&1 >/dev/null); then
			ok "The cluster accepts the manifests"
		else
			fail "The cluster refuses the manifests: $(grep -v '^Warning' <<<"$out" | head -n1)" "Compare project.env with what is installed"
		fi
		;;
	esac
}

if ! check_tools; then
	section "project.env, cluster"
	skip "They cannot be checked without these tools"
	summary READY "NOT READY"
fi
check_values
check_models
if check_cluster; then
	check_needs
	check_secrets
	check_existing
fi
summary READY "NOT READY"
