# MongoDB sharding

## Запуск

```shell
cd mongo-sharding
docker compose up -d --build
```

## Настройка MongoDB

```shell
./scripts/mongo-init.sh
```

Скрипт инициализирует `configReplSet`, добавляет два шарда в `mongos`, включает
шардирование `somedb.helloDoc` по ключу `{ _id: "hashed" }` и создаёт 1000
документов. Скрипт можно запускать повторно.
