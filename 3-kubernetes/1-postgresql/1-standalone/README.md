# PostgreSQL Standalone

A single PostgreSQL 13 node (Bitnami image) with a 10Gi volume, exposed by a service on port `5432`

## Environments

All environment variables are in the `configmap.yaml` file.

## How to use

```bash
kubectl apply -n ${NAMESPACE} -f .
```
