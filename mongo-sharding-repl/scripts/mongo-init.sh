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

wait_for_replica_members() {
  local service="$1"
  local expected_members="$2"

  for attempt in {1..60}; do
    if "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet --eval "
      const status = rs.status();
      const readyMembers = status.members.filter(
        (member) => member.health === 1 &&
          (member.stateStr === 'PRIMARY' || member.stateStr === 'SECONDARY')
      );
      quit(readyMembers.length === ${expected_members} ? 0 : 1);
    " >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done

  printf 'В replica set сервиса %s готовы не все %s узла.\n' \
    "${service}" "${expected_members}" >&2
  "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet --eval \
    'printjson(rs.status())' >&2 || true
  return 1
}

init_replica_set() {
  local service="$1"
  local replica_set="$2"
  local config_server="$3"
  shift 3

  local config_line=""
  local members_js=""
  local member_host
  local member_id=0
  local priority

  if [[ "${config_server}" == "true" ]]; then
    config_line="configsvr: true,"
  fi

  for member_host in "$@"; do
    if ((member_id == 0)); then
      priority=2
    else
      priority=1
    fi
    members_js+="{ _id: ${member_id}, host: '${member_host}:27017', priority: ${priority} },"
    member_id=$((member_id + 1))
  done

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
        members: [${members_js}]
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

router_count() {
  "${COMPOSE[@]}" exec -T mongos mongosh --quiet --eval \
    'print(db.getSiblingDB("somedb").helloDoc.countDocuments({}))' | tr -d '\r' | tail -n 1
}

member_count() {
  local service="$1"

  "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet \
    'mongodb://localhost:27017/?directConnection=true&readPreference=secondaryPreferred' \
    --eval 'print(db.getSiblingDB("somedb").helloDoc.countDocuments({}))' |
    tr -d '\r' | tail -n 1
}

wait_for_document_count() {
  local service="$1"
  local expected_count="$2"
  local actual_count

  for attempt in {1..60}; do
    actual_count="$(member_count "${service}" 2>/dev/null || true)"
    if [[ "${actual_count}" == "${expected_count}" ]]; then
      return 0
    fi
    sleep 2
  done

  printf 'На реплике %s ожидалось %s документов, получено %s.\n' \
    "${service}" "${expected_count}" "${actual_count:-неизвестно}" >&2
  return 1
}

replica_member_count() {
  local service="$1"

  "${COMPOSE[@]}" exec -T "${service}" mongosh --quiet --eval \
    'print(rs.status().members.filter((member) => member.health === 1).length)' |
    tr -d '\r' | tail -n 1
}

mongo_services=(
  configSrv
  shard1-1
  shard1-2
  shard1-3
  shard2-1
  shard2-2
  shard2-3
)

log "Запускаем config server и шесть узлов шардов"
"${COMPOSE[@]}" up -d "${mongo_services[@]}"
for service in "${mongo_services[@]}"; do
  wait_for_ping "${service}"
done

log "Инициализируем replica set служебного сервера"
init_replica_set configSrv configReplSet true configSrv

log "Инициализируем трёхузловый replica set rs-shard1"
init_replica_set shard1-1 rs-shard1 false shard1-1 shard1-2 shard1-3
wait_for_replica_members shard1-1 3

log "Инициализируем трёхузловый replica set rs-shard2"
init_replica_set shard2-1 rs-shard2 false shard2-1 shard2-2 shard2-3
wait_for_replica_members shard2-1 3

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

ensureShard(
  "shard1",
  "rs-shard1/shard1-1:27017,shard1-2:27017,shard1-3:27017"
);
ensureShard(
  "shard2",
  "rs-shard2/shard2-1:27017,shard2-2:27017,shard2-3:27017"
);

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

log "Ждём синхронизацию данных на SECONDARY"
total_count="$(router_count)"
shard1_count="$(member_count shard1-1)"
shard2_count="$(member_count shard2-1)"

wait_for_document_count shard1-2 "${shard1_count}"
wait_for_document_count shard1-3 "${shard1_count}"
wait_for_document_count shard2-2 "${shard2_count}"
wait_for_document_count shard2-3 "${shard2_count}"

shard1_replicas="$(replica_member_count shard1-1)"
shard2_replicas="$(replica_member_count shard2-1)"

log "Проверяем итоговую топологию"
printf 'Всего в somedb.helloDoc: %s\n' "${total_count}"
printf 'На shard1: %s документов на каждой из %s реплик\n' \
  "${shard1_count}" "${shard1_replicas}"
printf 'На shard2: %s документов на каждой из %s реплик\n' \
  "${shard2_count}" "${shard2_replicas}"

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

if ((shard1_replicas != 3 || shard2_replicas != 3)); then
  printf 'В каждом shard replica set должно быть по три здоровых узла.\n' >&2
  exit 1
fi

printf '\nШардирование и репликация успешно инициализированы.\n'
