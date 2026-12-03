# PostgreSQL Cluster

A PostgreSQL 13 main node on port `5432` with a streaming replica on port `5433` (Bitnami image)

## Environments

The main node's environment variables are in the `.env-main` file, while the replica's are in the `.env-replica` file.

## How to use

```bash
docker compose up -d
```
