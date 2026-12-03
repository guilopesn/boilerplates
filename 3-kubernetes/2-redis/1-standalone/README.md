# Redis Standalone

A single Redis 7 node (Bitnami image) with a 10Gi volume, exposed by a service on port `6379`

## Environments

All environment variables are in the `configmap.yaml` file.

## How to use

```bash
kubectl apply -n ${NAMESPACE} -f .
```
