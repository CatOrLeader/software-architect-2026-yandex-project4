# MongoDB sharding, replication and Redis cache

Если запущен проект из предыдущего задания, сначала остановите его:

```shell
docker compose -f mongo-sharding-repl/compose.yaml down
```

## Запуск

```shell
cd sharding-repl-cache
docker compose up -d --build
```

## Настройка MongoDB

```shell
./scripts/mongo-init.sh
```

Скрипт настраивает `configReplSet`, трёхузловые replica set'ы `rs-shard1` и
`rs-shard2`, шардирование `somedb.helloDoc` и создаёт 1000 документов. Сервис
`redis` запускается через Compose, а кеширование `/helloDoc/users` включается
переменной `REDIS_URL=redis://redis:6379`. Скрипт можно запускать повторно.
