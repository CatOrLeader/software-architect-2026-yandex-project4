# MongoDB sharding with replication

Если запущен проект из предыдущего задания, сначала остановите его:

```shell
docker compose -f mongo-sharding/compose.yaml down
```

## Запуск

```shell
cd mongo-sharding-repl
docker compose up -d --build
```

## Настройка MongoDB

```shell
./scripts/mongo-init.sh
```

Скрипт создаёт `configReplSet`, настраивает трёхузловые replica set'ы
`rs-shard1` и `rs-shard2`, добавляет их в `mongos`, включает шардирование
`somedb.helloDoc` по ключу `{ _id: "hashed" }` и создаёт 1000 документов.
Скрипт можно запускать повторно.
