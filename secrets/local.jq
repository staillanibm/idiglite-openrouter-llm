# With SECRETS_MODE=local: turns the values of secrets.env into a Secret, the same as the one of secrets/vault
{
  apiVersion: "v1", kind: "Secret", type: "Opaque",
  metadata: {name: "openrouter", namespace: env.LLM_NAMESPACE, labels: {"app.kubernetes.io/part-of": "llm-openrouter"}},
  stringData: {"api-key": (.OPENROUTER_API_KEY // error("OPENROUTER_API_KEY is empty in secrets.env"))}
}
