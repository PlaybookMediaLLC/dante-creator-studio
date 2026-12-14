# dante-api Helm Chart

Production Kubernetes Helm chart for **Dante for Creators Cloud API** (`dante-api`).

## Highlights
- Runs the hardened distroless non-root `dante-api` image (`HTTP :9898` and `gRPC :9999`).
- Uses `/app/podcli check http http://127.0.0.1:9898/healthz`, `/app/podcli check http http://127.0.0.1:9898/readyz`, and `/app/podcli check grpc 127.0.0.1:9999` for probes and Helm tests.
- Cleanly injects PostgreSQL, Redis, Better Auth (`DANTE_AUTH_ORIGIN`, `DANTE_JWKS_URL`, `DANTE_AUTH_WEBHOOK_SECRET`, `DANTE_AUTH_SERVICE_SECRET`), Stripe, Apple StoreKit 2, Cloudflare R2, Gemini, and Resend configuration from Kubernetes Secrets and values.

## Install

```bash
helm upgrade --install dante-api ./charts/dante-api \
  --namespace dante-cloud --create-namespace \
  -f ./charts/dante-api/values-prod.yaml
```
