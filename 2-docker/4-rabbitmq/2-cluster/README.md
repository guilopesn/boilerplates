# RabbitMQ Cluster

A RabbitMQ 3 main node and a replica that joins its cluster, behind HAProxy, with AMQP on port `5672` and the management UI on port `15672`

## Environments

The main node's environment variables are in the `.env-main` file, while the replica's are in the `.env-replica` file. Both nodes share the `.erlang.cookie` file, which must be the same for them to form a cluster.

## How to use

```bash
docker compose up -d
```
