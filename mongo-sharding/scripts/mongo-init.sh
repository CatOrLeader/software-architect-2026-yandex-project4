#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
COMPOSE=(docker compose)

cd "${PROJECT_DIR}"

log() {
  printf '\n==> %s\n' "$1"
}

wait_for_ping() {
  local service="$1"

  for attempt in {1..60}; do
    if "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet --eval \
      'quit(db.adminCommand({ ping: 1 }).ok === 1 ? 0 : 1)' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done

  printf 'Сервис %s не начал принимать подключения.\n' "${service}" >&2
  "${COMPOSE[@]}" logs --tail=50 "${service}" >&2
  return 1
}

wait_for_primary() {
  local service="$1"

  for attempt in {1..60}; do
    if "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet --eval \
      'quit(db.hello().isWritablePrimary === true ? 0 : 1)' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done

  printf 'В replica set сервиса %s не появился PRIMARY.\n' "${service}" >&2
  "${COMPOSE[@]}" logs --tail=50 "${service}" >&2
  return 1
}

init_replica_set() {
  local service="$1"
  local replica_set="$2"
  local member_host="$3"
  local config_server="${4:-false}"
  local config_line=""

  if [[ "${config_server}" == "true" ]]; then
    config_line="configsvr: true,"
  fi

  "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet --eval "
    let initialized = false;
    try {
      initialized = db.adminCommand({ replSetGetStatus: 1 }).ok === 1;
    } catch (error) {
      if (error.codeName !== 'NotYetInitialized') {
        throw error;
      }
    }

    if (!initialized) {
      const result = rs.initiate({
        _id: '${replica_set}',
        ${config_line}
        members: [{ _id: 0, host: '${member_host}:27017' }]
      });

      if (result.ok !== 1 && result.codeName !== 'AlreadyInitialized') {
        printjson(result);
        quit(1);
      }
    }

    quit(0);
  "

  wait_for_primary "${service}"
}

mongo_count() {
  local service="$1"

  "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet --eval \
    'print(db.getSiblingDB("somedb").helloDoc.countDocuments({}))' | tr -d '\r' | tail -n 1
}

log "Запускаем config server и два shard server"
"${COMPOSE[@]}" up -d configSrv shard1-1 shard2-1
wait_for_ping configSrv
wait_for_ping shard1-1
wait_for_ping shard2-1

log "Инициализируем replica set служебного сервера"
init_replica_set configSrv configReplSet configSrv true

log "Инициализируем одноузловые replica set шардов"
init_replica_set shard1-1 shard1 shard1-1
init_replica_set shard2-1 shard2 shard2-1

log "Запускаем маршрутизатор mongos"
"${COMPOSE[@]}" up -d mongos
wait_for_ping mongos

log "Добавляем шарды и включаем шардирование somedb.helloDoc"
"${COMPOSE[@]}" exec -T mongos mongosh --quiet --file /dev/stdin <<'MONGOSH'
const adminDb = db.getSiblingDB("admin");

function commandWorked(result) {
  if (result === undefined || result.ok !== 1) {
    throw new Error(`Команда MongoDB завершилась ошибкой: ${EJSON.stringify(result)}`);
  }
  return result;
}

function ensureShard(name, connectionString) {
  const shards = adminDb.runCommand({ listShards: 1 });
  commandWorked(shards);

  if (!shards.shards.some((shard) => shard._id === name)) {
    commandWorked(
      adminDb.runCommand({ addShard: connectionString, name: name })
    );
  }
}

ensureShard("shard1", "shard1/shard1-1:27017");
ensureShard("shard2", "shard2/shard2-1:27017");

const enableShardingResult = adminDb.runCommand({ enableSharding: "somedb" });
if (
  enableShardingResult.ok !== 1 &&
  enableShardingResult.codeName !== "AlreadyInitialized"
) {
  commandWorked(enableShardingResult);
}

const dataDb = db.getSiblingDB("somedb");
if (!dataDb.getCollectionNames().includes("helloDoc")) {
  commandWorked(dataDb.createCollection("helloDoc"));
}

const configDb = db.getSiblingDB("config");
const namespace = "somedb.helloDoc";
const shardedCollection = configDb.collections.findOne({
  _id: namespace,
  dropped: { $ne: true }
});

if (shardedCollection === null) {
  commandWorked(
    adminDb.runCommand({
      shardCollection: namespace,
      key: { _id: "hashed" },
      numInitialChunks: 4
    })
  );
}

const operations = [];
for (let i = 0; i < 1000; i += 1) {
  operations.push({
    updateOne: {
      filter: { _id: i },
      update: { $set: { age: i, name: `ly${i}` } },
      upsert: true
    }
  });
}
dataDb.helloDoc.bulkWrite(operations, { ordered: false });
MONGOSH

log "Запускаем pymongo-api"
"${COMPOSE[@]}" up -d --build pymongo-api

log "Проверяем количество документов"
total_count="$(mongo_count mongos)"
shard1_count="$(mongo_count shard1-1)"
shard2_count="$(mongo_count shard2-1)"

printf 'Всего в somedb.helloDoc: %s\n' "${total_count}"
printf 'На shard1: %s\n' "${shard1_count}"
printf 'На shard2: %s\n' "${shard2_count}"

if [[ ! "${total_count}" =~ ^[0-9]+$ ]] ||
  [[ ! "${shard1_count}" =~ ^[0-9]+$ ]] ||
  [[ ! "${shard2_count}" =~ ^[0-9]+$ ]]; then
  printf 'Не удалось прочитать числовые счётчики документов.\n' >&2
  exit 1
fi

if ((total_count < 1000)); then
  printf 'Ожидалось не менее 1000 документов, получено %s.\n' "${total_count}" >&2
  exit 1
fi

if ((shard1_count == 0 || shard2_count == 0)); then
  printf 'Документы должны находиться на обоих шардах.\n' >&2
  exit 1
fi

if ((shard1_count + shard2_count != total_count)); then
  printf 'Сумма документов на шардах не совпадает с общим количеством.\n' >&2
  exit 1
fi

printf '\nШардирование успешно инициализировано.\n'
