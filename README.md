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
cp project.env.example project.env && chmod 600 project.env      # then set this cluster's values and the key of OpenRouter
make deploy       # runs make precheck first
make postcheck
```

Git ignores `project.env`.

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
| `OPENROUTER_API_KEY` | The key of OpenRouter |
| `SECRETS_MODE` | Where the proxy reads this key: `local`, in the cluster, or `vault` |
| `VAULT_STORE_NAME`, `VAULT_LLM_PATH` | The `ClusterSecretStore`, and the path of the key in Vault |
| `VAULT_ADDR`, `VAULT_TOKEN`, `VAULT_CACERT` | For `make deploy` to write the key to Vault, and for `make client` |

With `SECRETS_MODE=local`, the key goes from `project.env` to the cluster.

With `SECRETS_MODE=vault`, External Secrets reads it in Vault, at `VAULT_LLM_PATH`, in the property `OPENROUTER_API_KEY`. With
`VAULT_TOKEN`, `make deploy` writes it there from `project.env`. Without a token, write it there yourself.

## Give an access

```bash
make client NAME=team-a             # displays the secret, once
make client-list
make client-delete NAME=team-a      # refused 10 seconds later at most
```

`make client` on an existing name replaces its secret: the former one stops working.

With `SECRETS_MODE=vault`, the clients are in Vault, and these commands need `VAULT_TOKEN`. A tool can write there too, one secret per client:

| | |
|---|---|
| Path | `<LLM_NAMESPACE>/provisioned/clients/<id of the client>`, such as `llm-openrouter/provisioned/clients/orders.assistant` |
| `project` | Who pays, such as `orders`: the clients of a project share its spend limit and its cache |
| `sha256` | The hash of `Bearer <secret>`, in hexadecimal. The proxy never has the secret |

External Secrets reads them every 30 seconds, into the Secret `llm-clients`. With `SECRETS_MODE=local`, the clients are only in this Secret.
Then `clients-sync` copies them to Valkey, the only place where the gateway looks for them.

The address to give to the client is in the `ConfigMap` `llm-proxy`.

## Commands

| Command | Action |
|---|---|
| `make precheck`, `make deploy`, `make postcheck` | Check, deploy, check the result |
| `make client`, `make client-list`, `make client-delete` | Manage the clients |
| `make secrets` | After a change of the key |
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
- A change of `SECRETS_MODE` does not move the clients: give them their access again.
- `make destroy` leaves in Vault the key and the clients.
- An access stops an hour after the Deployment `clients-sync`, which copies the clients to Valkey.
- Inside the cluster, the calls to the proxy are not encrypted.
