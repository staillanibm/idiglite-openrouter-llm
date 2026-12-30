# llm-openrouter

A governed LLM proxy in front of [OpenRouter](https://openrouter.ai), for a Kubernetes cluster that runs Interact Gateway Lite.
The applications call it like OpenAI, each one with its own id and secret. The key of OpenRouter stays in the proxy.

It has its own gateway, in its own namespace, with an autoscaler.

## What happens to a call

| Step | Effect |
|---|---|
| Access | The id and the secret of the client are checked, `401` otherwise |
| Personal data | Names, addresses, emails, cards... are replaced by `[REDACTED:<type>]` before anything else reads the prompt |
| Cache | A prompt already asked by the same project to the same model, or one very close in meaning, gets the same answer for an hour. It costs nothing |
| Guardrail | A dangerous request gets `403` |
| Spend limits | Per day, for the whole proxy and for each project, `429` once a limit is reached |
| Model | The call goes to OpenRouter |

A trace of each call goes to `OTLP_ENDPOINT`: client, model, tokens, cost, cache. Never the prompt nor the answer.

`k8s/api.yaml` describes these steps, the models and their prices.

## Call it

| | OpenAI SDK | HTTP |
|---|---|---|
| Address | `base_url="https://<LLM_HOSTNAME>/v1"` | `POST /v1/chat/completions` |
| Id | `organization="team-a"` | `OpenAI-Organization: team-a` |
| Secret | `api_key="sk-idig-..."` | `Authorization: Bearer sk-idig-...` |

From a pod of the cluster, the address can also be `http://gateway.<LLM_NAMESPACE>.svc:8080/v1`.

| Model | At OpenRouter |
|---|---|
| `claude-opus-5.6` | `anthropic/claude-opus-5.6` |
| `claude-sonnet-5.6` | `anthropic/claude-sonnet-5.6` |
| `gemini-4-neon` | `google/gemini-4-neon` |
| `deepseek-v4.1-flash` | `deepseek/deepseek-v4.1-flash-1214` |

To change them, edit `models` in `k8s/api.yaml`, then run `make deploy`. `make precheck` compares the names and the prices with those of
OpenRouter.

## Prerequisites

- Cluster:
  - Interact Gateway Lite: its operator, Valkey, and its embedding service for the cache by meaning
  - An adapter that finds personal data, and one that finds dangerous requests, for the actions `pii` and `delegation` of the gateway
  - cert-manager, with the issuer of the certificates of these adapters
  - A Gateway with an HTTPS listener for `LLM_HOSTNAME`
  - metrics-server, for the autoscaler
  - With `SECRETS_MODE=vault` only: External Secrets, and a `ClusterSecretStore` on HashiCorp Vault
- Workstation: `kubectl`, `flux`, `jq`, `curl`, `make`

## Deploy

```bash
cp project.env.example project.env                                # then set this cluster's values
cp secrets.env.example secrets.env && chmod 600 secrets.env       # then set the key of OpenRouter
make deploy       # runs make precheck first
make postcheck
```

Git ignores both files.

| Variable | Meaning |
|---|---|
| `LLM_NAMESPACE` | The namespace of the proxy, created if it does not exist. Each proxy has its own |
| `LLM_HOSTNAME`, `GATEWAY_NAME`, `GATEWAY_NAMESPACE` | The address of the proxy, and the Gateway that serves it |
| `IDIG_NAMESPACE` | The namespace of the platform. `make deploy` copies its credentials of the registry, `idig-registry` |
| `REGISTRY_URL`, `IDIG_VERSION`, `IMAGE_PULL_POLICY`, `NODE_ARCH` | The images: the same values as the platform |
| `MIN_REPLICAS`, `MAX_REPLICAS` | The limits of the autoscaler. It adds a pod above 80% of the CPU requested |
| `COST_LIMIT_USD_PER_DAY`, `COST_LIMIT_USD_PER_PROJECT_PER_DAY` | The spend limits, until midnight UTC |
| `PII_ADAPTER_URL`, `GUARDRAIL_ADAPTER_URL` | The two adapters, over HTTPS |
| `TLS_ISSUER_KIND`, `TLS_ISSUER_NAME` | The issuer of their certificates |
| `OTLP_ENDPOINT` | Where the traces go, in OTLP over gRPC |
| `SECRETS_MODE` | Where the key of OpenRouter comes from: `local` or `vault` |
| `VAULT_STORE_NAME`, `VAULT_LLM_PATH` | The `ClusterSecretStore`, and the path of the key in Vault |
| `VAULT_ADDR`, `VAULT_TOKEN`, `VAULT_CACERT` | Only for `make` to write `secrets.env` to Vault |

With `SECRETS_MODE=local`, the key goes from `secrets.env` to the cluster.

With `SECRETS_MODE=vault`, External Secrets reads it in Vault, at `VAULT_LLM_PATH`, in the property `OPENROUTER_API_KEY`. Write it there
yourself, or set `VAULT_TOKEN` and let `make deploy` copy `secrets.env`.

## Give an access

```bash
make client NAME=team-a             # displays the secret, once
make client-list
make client-delete NAME=team-a      # refused 10 seconds later at most
```

`make client` on an existing name replaces its secret: the former one stops working.

A tool can do the same. A client is a `ConfigMap` of the namespace of the proxy, which only holds the hash of the secret:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: orders.assistant                # the id of the client
  labels: { llm-client: "true" }
data:
  project: orders                       # who pays: its clients share the spend limit and the cache
  sha256: 9f86d081884c7d65...           # of "Bearer <secret>", in hexadecimal
```

The address to give to the client is in the `ConfigMap` `llm-proxy`.

## Commands

| Command | Action |
|---|---|
| `make precheck`, `make deploy`, `make postcheck` | Check, deploy, check the result |
| `make client`, `make client-list`, `make client-delete` | Manage the clients |
| `make secrets` | After a change of `secrets.env` |
| `make build` | Print the manifests |
| `make destroy CONFIRM=yes` | Delete the proxy and the access of its clients |

`make postcheck` creates a test client, calls every model once, then deletes the client. It costs less than a cent.

## Limits

- Set a credit limit on the key of OpenRouter: it is the real ceiling. The proxy counts an estimate, and does not count an answer that the
  client stops before its end, although OpenRouter bills it.
- The call that crosses a limit is still served.
- If the personal data adapter does not answer, the gateway only applies its own rules, and the call goes on. If the guardrail does not
  answer, every call is refused. If Valkey does not answer, too.
- The cache keeps the redacted prompts and the answers in Valkey for an hour.
- The guardrail sometimes blocks a harmless request, mostly short orders such as "Answer with the word pong".
- An access stops an hour after the Deployment `clients-sync`, which copies the clients to Valkey.
- Inside the cluster, the calls to the proxy are not encrypted.
