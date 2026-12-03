# Redis Cluster

A Redis 7.0 main node on port `6379` with a replica on port `6380` (Bitnami image)

## Environments

The main node's environment variables are in the `.env-main` file, while the replica's are in the `.env-replica` file.

## How to use

```bash
docker compose up -d
```
