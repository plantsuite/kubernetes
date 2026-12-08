#!/bin/sh
# =============================================================================
# redis-healer.sh — Sidecar de saúde do Redis Cluster com eleição de líder via Lease K8s
# =============================================================================
# Executa ao lado do container redis em cada pod da StatefulSet.
# Todos os sidecars executam verificações de saúde locais e heals não-destrutivos
# (address refresh, MEET mesh, replicate local). Apenas o líder executa FORGET.
#
# Política de auto-reparo (CONSERVATIVA):
#   TIER 1  — todos sidecars: exporta métricas, emite eventos K8s
#   TIER 1b — todos sidecars (redis alive): address refresh, mesh MEET por IP,
#               role inversion TAKEOVER (primaries), replicate local (replicas),
#               mesh em direção a peer com slots completos
#   TIER 2  — somente líder, cluster_state=ok, sem falha multi-pod:
#               CLUSTER FORGET nós stale (>5min offline) com denylist de IDs vivos
#   NUNCA   — CLUSTER RESET, cluster create, add-node, del-node, reshard,
#              ADDSLOTS, pod delete, nenhuma escrita em nodes.conf
#   PERMITIDO — CLUSTER FAILOVER TAKEOVER quando ordinal primary está slave da
#               sua pair-replica (inversão pós-failover legítima)
#
# Ordem de heal por loop:
#   address_refresh → mesh (IP/myid) → role_inversion (primaries) →
#   replicate (replicas only) → stale FORGET (líder, guarded) → slot-coverage mesh
# =============================================================================

set -e

# ---------------------------------------------------------------------------
# Ambiente
# ---------------------------------------------------------------------------
. /shared/replicas.env 2>/dev/null || REPLICAS=6

# Standalone (REPLICAS<=1): no cluster ops — stay alive, do nothing.
# Matches init-cluster early-exit; avoids noisy MEET/FORGET/TAKEOVER on single node.
if [ "${REPLICAS}" -le 1 ]; then
  echo "[healer] Single-node deployment (replicas=${REPLICAS}) — idle, no cluster ops."
  while true; do sleep 3600; done
fi

SERVICENAME=$(echo "${HOSTNAME}" | rev | cut -d'-' -f2- | rev)
ORDINAL=$(echo "${HOSTNAME}" | rev | cut -d'-' -f1 | rev)
PRIMARIES=$(( (REPLICAS + 1) / 2 ))
LEASE_NAME="redis-cluster-healer"
LEASE_DURATION=30
RENEW_INTERVAL=10
# kubectl copiado pelo init container get-replicas — imagem redis:alpine não inclui kubectl
KUBECTL_BIN="/shared/kubectl"

# Arquivos de estado em memoria (tmpfs — sem PVC)
STALE_FIRST_SEEN="/tmp/stale_first_seen"
LAST_FORGET_TIME="/tmp/last_forget_time"
LAST_REPLICATE_TIME="/tmp/last_replicate_time"
LAST_MEET_TIME="/tmp/last_meet_time"
LAST_ADDR_REFRESH_TIME="/tmp/last_addr_refresh_time"
LAST_SLOTS_MESH_TIME="/tmp/last_slots_mesh_time"
LAST_TAKEOVER_TIME="/tmp/last_takeover_time"
ROLE_INVERSION_SINCE="/tmp/role_inversion_since"
REPL_LINK_DOWN_SINCE="/tmp/repl_link_down_since"
METRICS_FILE="/tmp/metrics.prom"
# Mapa ordinal→myid / ordinal→ip (reescrito a cada coleta de peers vivos)
LIVE_IDS_FILE="/tmp/live_peer_ids"
LIVE_IPS_FILE="/tmp/live_peer_ips"

IS_LEADER="false"
LOOP_COUNT=0

# Contadores de métricas (cumulativos no lifetime do processo)
METRIC_FORGET_BLOCKED_LIVE=0
METRIC_MEET_FAIL=0
SLOTS_ASSIGNED=0

echo "[healer] Starting redis-healer for ${HOSTNAME} (ordinal=${ORDINAL}, replicas=${REPLICAS}, primaries=${PRIMARIES})"

# ---------------------------------------------------------------------------
# Auxiliares
# ---------------------------------------------------------------------------

node_fqdn() { echo "${SERVICENAME}-${1}.${SERVICENAME}-nodes.${NAMESPACE}.svc.cluster.local"; }

node_pod_name() { echo "${SERVICENAME}-${1}"; }

redis_local() { redis-cli -h localhost -p 6379 "$@" 2>/dev/null; }

now_ts() { date -u +%s 2>/dev/null || echo 0; }

elapsed_since() {
  # elapsed_since <arquivo> <padrao_se_ausente>
  _file="${1}"; _default="${2:-9999}"
  [ -f "${_file}" ] || { echo "${_default}"; return; }
  _then=$(cat "${_file}" 2>/dev/null || echo 0)
  _now=$(now_ts)
  echo $(( _now - _then ))
}

touch_file() { echo "$(now_ts)" > "${1}" 2>/dev/null || true; }

kubectl_safe() {
  # Executa kubectl; suprime erros para o sidecar nunca cair em falhas da API K8s
  "${KUBECTL_BIN}" "$@" 2>/dev/null || true
}

emit_k8s_event() {
  # emit_k8s_event <motivo> <mensagem> [warning|normal]
  _reason="${1}"; _msg="${2}"; _type="${3:-Warning}"
  kubectl_safe create event "${HOSTNAME}-$(now_ts)" \
    --namespace="${NAMESPACE}" \
    --field-selector="" \
    --type="${_type}" \
    --reason="${_reason}" \
    --message="${_msg}" \
    --for="pod/${HOSTNAME}" >/dev/null 2>&1 || true
  echo "[healer] EVENT ${_type}/${_reason}: ${_msg}"
}

# Resolve IP do pod peer (kubectl preferido; fallback getent/dns).
resolve_peer_ip() {
  _ord="${1}"
  _pod=$(node_pod_name "${_ord}")
  _ip=$("${KUBECTL_BIN}" get pod "${_pod}" -n "${NAMESPACE}" \
    -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
  if [ -z "${_ip}" ]; then
    _fqdn=$(node_fqdn "${_ord}")
    # BusyBox getent / nslookup — pega o primeiro IPv4
    _ip=$(getent hosts "${_fqdn}" 2>/dev/null | awk '{print $1; exit}')
    if [ -z "${_ip}" ]; then
      _ip=$(nslookup "${_fqdn}" 2>/dev/null | awk '/^Address: / && !/#/{print $2; exit}')
    fi
  fi
  echo "${_ip}"
}

# redis-cli remoto por IP (preferido) ou FQDN.
redis_peer() {
  _host="${1}"; shift
  redis-cli -h "${_host}" -p 6379 "$@" 2>/dev/null
}

# Verifica se peer está na topologia local por IP e/ou myid (não só FQDN).
# peer_in_topology <ip> <myid>
peer_in_topology() {
  _pip="${1}"; _pmid="${2}"
  _nodes=$(redis_local cluster nodes) || return 1
  if [ -n "${_pmid}" ]; then
    echo "${_nodes}" | awk -v id="${_pmid}" '$1 == id { found=1 } END { exit !found }' && return 0
  fi
  if [ -n "${_pip}" ]; then
    # Coluna addr é ip:port@busport — casa IP no início do token de endereço
    echo "${_nodes}" | awk -v ip="${_pip}" '$2 ~ ("^" ip ":") { found=1 } END { exit !found }' && return 0
  fi
  return 1
}

# Após MEET, confere se o peer entrou na topologia (IP ou myid).
# verify_meet_membership <ip> <myid>
verify_meet_membership() {
  _pip="${1}"; _pmid="${2}"
  _try=0
  while [ "${_try}" -lt 3 ]; do
    if peer_in_topology "${_pip}" "${_pmid}"; then
      return 0
    fi
    _try=$(( _try + 1 ))
    sleep 1
  done
  return 1
}

# Coleta myid+IP de todos os pods pingáveis; grava LIVE_IDS_FILE / LIVE_IPS_FILE
# (formato: uma linha "ordinal id" / "ordinal ip").
collect_live_peers() {
  : > "${LIVE_IDS_FILE}"
  : > "${LIVE_IPS_FILE}"
  _i=0
  while [ "${_i}" -lt "${REPLICAS}" ]; do
    _ip=$(resolve_peer_ip "${_i}")
    _host="${_ip}"
    [ -z "${_host}" ] && _host=$(node_fqdn "${_i}")
    if redis_peer "${_host}" ping >/dev/null 2>&1; then
      _mid=$(redis_peer "${_host}" cluster myid 2>/dev/null | tr -d '[:space:]\r')
      [ -n "${_ip}" ] && echo "${_i} ${_ip}" >> "${LIVE_IPS_FILE}"
      [ -n "${_mid}" ] && echo "${_i} ${_mid}" >> "${LIVE_IDS_FILE}"
    fi
    _i=$(( _i + 1 ))
  done
}

# Garante myid local na denylist (collect via rede pode falhar no self).
seed_self_live_id() {
  _self_mid=$(redis_local cluster myid 2>/dev/null | tr -d '[:space:]\r')
  [ -n "${_self_mid}" ] || return 0
  if [ -f "${LIVE_IDS_FILE}" ] && is_live_node_id "${_self_mid}"; then
    return 0
  fi
  echo "${ORDINAL} ${_self_mid}" >> "${LIVE_IDS_FILE}"
}

# Contagem de IDs na denylist viva.
live_ids_count() {
  [ -f "${LIVE_IDS_FILE}" ] || { echo 0; return; }
  wc -l < "${LIVE_IDS_FILE}" | tr -d '[:space:]'
}

# IDs com hard fail|noaddr (não PFAIL fail?) — coluna de flags tokenizada por vírgula.
# hard_fail_or_noaddr_ids — imprime um myid por linha
hard_fail_or_noaddr_ids() {
  redis_local cluster nodes | awk '{
    n = split($3, f, ",")
    hard = 0
    for (i = 1; i <= n; i++) {
      if (f[i] == "fail" || f[i] == "noaddr") hard = 1
    }
    if (hard) print $1
  }'
}

# Retorna IP vivo para um myid, se conhecido (vazio se ausente).
live_ip_for_id() {
  _want="${1}"
  [ -f "${LIVE_IDS_FILE}" ] || return 0
  _ord=$(awk -v id="${_want}" '$2 == id { print $1; exit }' "${LIVE_IDS_FILE}")
  [ -z "${_ord}" ] && return 0
  [ -f "${LIVE_IPS_FILE}" ] || return 0
  awk -v o="${_ord}" '$1 == o { print $2; exit }' "${LIVE_IPS_FILE}"
}

# true se myid pertence a algum pod vivo atual.
is_live_node_id() {
  _want="${1}"
  [ -f "${LIVE_IDS_FILE}" ] || return 1
  awk -v id="${_want}" '$2 == id { found=1 } END { exit !found }' "${LIVE_IDS_FILE}"
}

# ---------------------------------------------------------------------------
# Gerenciamento do Lease — adquire ou renova a cada RENEW_INTERVAL segundos
# ---------------------------------------------------------------------------
manage_lease() {
  # Apenas nos saudaveis competem pela lideranca
  if [ "${CLUSTER_STATE}" != "ok" ]; then
    IS_LEADER="false"
    return
  fi

  _now=$(now_ts)
  # Lease API espera timestamp com fração de segundos (RFC3339 microseconds)
  _ts="$(date -u +%Y-%m-%dT%H:%M:%S 2>/dev/null || echo "")".000000Z

  # Le os campos atuais do Lease (jsonpath evita parser fragil com regex)
  _holder=$("${KUBECTL_BIN}" get lease "${LEASE_NAME}" -n "${NAMESPACE}" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || echo "")
  _renew=$("${KUBECTL_BIN}" get lease "${LEASE_NAME}" -n "${NAMESPACE}" -o jsonpath='{.spec.renewTime}' 2>/dev/null || echo "")

  # Cria o Lease se ele nao existir
  if [ -z "${_holder}" ] && [ -z "${_renew}" ]; then
    # Usa ${KUBECTL_BIN} diretamente (não kubectl_safe) para detectar 409 Conflict race
    if "${KUBECTL_BIN}" create -f - <<EOF >/dev/null 2>&1
apiVersion: coordination.k8s.io/v1
kind: Lease
metadata:
  name: ${LEASE_NAME}
  namespace: ${NAMESPACE}
spec:
  holderIdentity: ${HOSTNAME}
  leaseDurationSeconds: ${LEASE_DURATION}
  acquireTime: "${_ts}"
  renewTime: "${_ts}"
  leaseTransitions: 0
EOF
    then
      IS_LEADER="true"
      echo "[healer] Created Lease and acquired leadership."
    else
      IS_LEADER="false"
      echo "[healer] Lease creation lost to race with another pod."
    fi
    return
  fi

  # Calcula a idade do Lease
  if [ -n "${_renew}" ]; then
    # BusyBox date: usa -D para o formato de entrada (RFC3339 sem nanossegundos)
    _renew_clean=$(echo "${_renew}" | sed -E 's/\.[0-9]+Z$/Z/')
    _renew_s=$(date -D '%Y-%m-%dT%H:%M:%SZ' -d "${_renew_clean}" +%s 2>/dev/null || echo "0")
    [ "${_renew_s}" -eq 0 ] && _renew_s=${_now}  # fallback: trata como atual (nao expira)
    _age=$(( _now - _renew_s ))
  else
    _age=$(( LEASE_DURATION + 1 ))  # trata como expirado
  fi

  if [ "${_holder}" = "${HOSTNAME}" ]; then
    # Este pod detem o lease — renova
    kubectl_safe patch lease "${LEASE_NAME}" -n "${NAMESPACE}" \
      --type=merge \
      -p "{\"spec\":{\"renewTime\":\"${_ts}\"}}" >/dev/null && IS_LEADER="true" || IS_LEADER="false"
  elif [ "${_age}" -gt "${LEASE_DURATION}" ]; then
    # Lease expirado — tenta adquirir
    kubectl_safe patch lease "${LEASE_NAME}" -n "${NAMESPACE}" \
      --type=merge \
      -p "{\"spec\":{\"holderIdentity\":\"${HOSTNAME}\",\"acquireTime\":\"${_ts}\",\"renewTime\":\"${_ts}\"}}" \
      >/dev/null && IS_LEADER="true" || IS_LEADER="false"
    [ "${IS_LEADER}" = "true" ] && echo "[healer] Acquired expired lease."
  else
    IS_LEADER="false"
  fi
}

# ---------------------------------------------------------------------------
# Coleta de saude local — a cada 15 s, todos os sidecars
# ---------------------------------------------------------------------------
collect_local_health() {
  REDIS_ALIVE="false"
  CLUSTER_STATE="unknown"
  SELF_ROLE="unknown"
  SELF_HAS_SLOTS=0
  KNOWN_NODES=0
  STALE_NODES=0
  REPL_LINK="unknown"
  SLOTS_ASSIGNED=0

  redis_local ping >/dev/null && REDIS_ALIVE="true" || return

  CLUSTER_INFO=$(redis_local cluster info)
  CLUSTER_STATE=$(echo "${CLUSTER_INFO}" | awk -F: '/^cluster_state:/{gsub(/\r/,"",$2); print $2}')
  KNOWN_NODES=$(echo "${CLUSTER_INFO}" | awk -F: '/^cluster_known_nodes:/{gsub(/\r/,"",$2); print $2}')
  SLOTS_ASSIGNED=$(echo "${CLUSTER_INFO}" | awk -F: '/^cluster_slots_assigned:/{gsub(/\r/,"",$2); print $2}')
  [ -z "${SLOTS_ASSIGNED}" ] && SLOTS_ASSIGNED=0

  CLUSTER_NODES_OUT=$(redis_local cluster nodes)
  MYSELF_LINE=$(echo "${CLUSTER_NODES_OUT}" | grep ' myself')
  # Extrai o papel real (master|slave) da coluna de flags. A coluna pode conter
  # multiplas flags separadas por virgula (ex: "myself,slave", "myself,master").
  # O `sed` troca virgulas por espacos e o `awk` seleciona o token que nao e
  # "myself" — assim obtemos "master" ou "slave" em vez de "myself".
  # BUG CORRIGIDO: antes `awk '{print $1}'` retornava sempre "myself", o que
  # fazia heal_replication() nunca disparar (ela so age quando SELF_ROLE=slave)
  # e impedia o auto-reparo de replicas com master_link_status=down.
  SELF_ROLE=$(echo "${MYSELF_LINE}" | awk '{print $3}' | sed 's/,/ /g' | awk '{for(i=1;i<=NF;i++) if($i!="myself"){print $i; exit}}')
  STALE_NODES=$(echo "${CLUSTER_NODES_OUT}" | grep -cE '(fail|noaddr)' 2>/dev/null) || STALE_NODES=0

  # master: verifica contagem de slots; replica: verifica link de replicacao
  case "${SELF_ROLE}" in
    master)
      _slots=$(echo "${MYSELF_LINE}" | awk '{print $9}')
      [ -n "${_slots}" ] && [ "${_slots}" != "-" ] && SELF_HAS_SLOTS=1 || SELF_HAS_SLOTS=0
      ;;
    slave)
      REPL_INFO=$(redis_local info replication)
      REPL_LINK=$(echo "${REPL_INFO}" | awk -F: '/^master_link_status:/{gsub(/\r/,"",$2); print $2}')
      SELF_HAS_SLOTS=0  # replicas nao possuem slots
      if [ "${REPL_LINK}" = "down" ]; then
        [ -f "${REPL_LINK_DOWN_SINCE}" ] || touch_file "${REPL_LINK_DOWN_SINCE}"
      else
        rm -f "${REPL_LINK_DOWN_SINCE}" 2>/dev/null || true
      fi
      ;;
  esac

  # Alerta: master sem slots (problema estrutural, apenas alerta)
  if [ "${SELF_ROLE}" = "master" ] && [ "${SELF_HAS_SLOTS}" -eq 0 ]; then
    emit_k8s_event "REDIS_MASTER_NO_SLOTS" \
      "Pod ${HOSTNAME}: master role but no slot ranges assigned — structural inversion detected" "Warning"
  fi

  # Alerta: cluster_state=fail
  if [ "${CLUSTER_STATE}" = "fail" ]; then
    emit_k8s_event "REDIS_CLUSTER_FAIL" \
      "Pod ${HOSTNAME}: cluster_state=fail" "Warning"
  fi
}

# ---------------------------------------------------------------------------
# Exporta metricas no formato Prometheus para arquivo e stdout
# ---------------------------------------------------------------------------
export_metrics() {
  _alive=0; [ "${REDIS_ALIVE}" = "true" ] && _alive=1
  _cs=0; [ "${CLUSTER_STATE}" = "ok" ] && _cs=1
  _lead=0; [ "${IS_LEADER}" = "true" ] && _lead=1
  _repl=0; [ "${REPL_LINK}" = "up" ] && _repl=1

  cat > "${METRICS_FILE}" <<METRICS
# HELP redis_healer_redis_alive 1=processo redis respondendo a ping
redis_healer_redis_alive{pod="${HOSTNAME}"} ${_alive}
# HELP redis_healer_cluster_state 1=ok 0=fail ou desconhecido
redis_healer_cluster_state{pod="${HOSTNAME}"} ${_cs}
# HELP redis_healer_is_leader 1=este sidecar detem o Lease de healing
redis_healer_is_leader{pod="${HOSTNAME}"} ${_lead}
# HELP redis_healer_known_nodes Total de nos conhecidos no cluster
redis_healer_known_nodes{pod="${HOSTNAME}"} ${KNOWN_NODES}
# HELP redis_healer_stale_nodes Nos em estado fail|noaddr
redis_healer_stale_nodes{pod="${HOSTNAME}"} ${STALE_NODES}
# HELP redis_healer_self_has_slots 1=este master possui >=1 faixa de slots
redis_healer_self_has_slots{pod="${HOSTNAME}"} ${SELF_HAS_SLOTS}
# HELP redis_healer_repl_link_up 1=link da replica esta ativo
redis_healer_repl_link_up{pod="${HOSTNAME}"} ${_repl}
# HELP redis_healer_slots_assigned Slots cobertos na visao local (0-16384)
redis_healer_slots_assigned{pod="${HOSTNAME}"} ${SLOTS_ASSIGNED:-0}
# HELP redis_healer_forget_blocked_live FORGETs bloqueados porque o ID e de um pod vivo
redis_healer_forget_blocked_live{pod="${HOSTNAME}"} ${METRIC_FORGET_BLOCKED_LIVE}
# HELP redis_healer_meet_fail MEETs que falharam na verificacao de membership
redis_healer_meet_fail{pod="${HOSTNAME}"} ${METRIC_MEET_FAIL}
# HELP redis_healer_loop_count Total de iteracoes do loop do healer
redis_healer_loop_count{pod="${HOSTNAME}"} ${LOOP_COUNT}
METRICS
  echo "[healer] metrics: state=${CLUSTER_STATE} role=${SELF_ROLE} leader=${IS_LEADER} stale=${STALE_NODES} nodes=${KNOWN_NODES} slots=${SLOTS_ASSIGNED:-0} forget_blocked=${METRIC_FORGET_BLOCKED_LIVE} meet_fail=${METRIC_MEET_FAIL}"
}

# ---------------------------------------------------------------------------
# check_multi_pod_failure — verdadeiro se >1 pod emitiu evento REDIS_CLUSTER_FAIL
# (suprime acoes de Tier 2 destrutivas durante falhas em multiplos pods)
# ---------------------------------------------------------------------------
check_multi_pod_failure() {
  IS_MULTI_FAILURE="false"
  _count=$("${KUBECTL_BIN}" get events -n "${NAMESPACE}" \
    --field-selector "reason=REDIS_CLUSTER_FAIL" \
    -o jsonpath='{range .items[*]}{.involvedObject.name}{"\n"}{end}' 2>/dev/null \
    | sort -u | wc -l | tr -d '[:space:]' || echo 0)
  [ "${_count:-0}" -gt 1 ] && IS_MULTI_FAILURE="true"
}

# ---------------------------------------------------------------------------
# TIER 1b: refresh_stale_addresses
# Se um ID em fail|noaddr coincide com o myid de um pod vivo, envia
# CLUSTER MEET <live-ip> 6379 para atualizar o endereço — NUNCA FORGET esse ID.
# Todos os sidecars; circuit breaker 60s.
# ---------------------------------------------------------------------------
refresh_stale_addresses() {
  [ "${REDIS_ALIVE}" = "true" ] || return

  _elapsed=$(elapsed_since "${LAST_ADDR_REFRESH_TIME}" 9999)
  [ "${_elapsed}" -lt 60 ] && return

  _stale_ids=$(redis_local cluster nodes | grep -E '(fail|noaddr)' | awk '{print $1}')
  [ -z "${_stale_ids}" ] && return

  collect_live_peers

  _did=0
  for _id in ${_stale_ids}; do
    if is_live_node_id "${_id}"; then
      _lip=$(live_ip_for_id "${_id}")
      if [ -n "${_lip}" ]; then
        echo "[healer] ADDR_REFRESH: live id ${_id} at stale addr — MEET ${_lip}:6379"
        redis_local cluster meet "${_lip}" 6379 >/dev/null 2>&1 || true
        # Não incrementa forget_blocked_live — isso é refresh, não bloqueio de FORGET
        emit_k8s_event "REDIS_HEALER_ADDR_REFRESH" \
          "Pod ${HOSTNAME}: refreshed address for live id ${_id} via MEET ${_lip}" "Normal"
        _did=1
      else
        echo "[healer] ADDR_REFRESH: live id ${_id} has no resolved IP — skip MEET (FORGET path has own denylist)"
      fi
    fi
  done

  [ "${_did}" -eq 1 ] && touch_file "${LAST_ADDR_REFRESH_TIME}"
  # Sempre toca leve se processamos denylist (evita spam de collect)
  [ -n "${_stale_ids}" ] && touch_file "${LAST_ADDR_REFRESH_TIME}"
}

# ---------------------------------------------------------------------------
# TIER 2: heal_stale_nodes (LÍDER ONLY)
# FORGET em nos hard-fail|noaddr por > 5 min, EXCETO IDs que batem com pods vivos.
# Fail-closed: denylist incompleta (< majority) → não FORGET.
# Circuit breaker: maximo de 1 acao de forget por janela de 10 min
# ---------------------------------------------------------------------------
heal_stale_nodes() {
  # Verifica circuit breaker
  _elapsed=$(elapsed_since "${LAST_FORGET_TIME}" 9999)
  [ "${_elapsed}" -lt 600 ] && return

  collect_live_peers
  seed_self_live_id

  # Fail-closed: denylist deve cobrir majority dos nós esperados
  _majority=$(( (REPLICAS + 1) / 2 ))
  _live_count=$(live_ids_count)
  if [ "${_live_count:-0}" -lt "${_majority}" ]; then
    echo "[healer] TIER2: live denylist incomplete (${_live_count}<${_majority} majority) — skip FORGET (fail-closed)"
    return
  fi

  # Hard fail|noaddr only — PFAIL (fail?) não é candidato a FORGET
  _raw_stale=$(hard_fail_or_noaddr_ids)
  [ -z "${_raw_stale}" ] && { rm -f "${STALE_FIRST_SEEN}" 2>/dev/null; return; }

  # Filtra denylist: nunca FORGET ID de pod vivo (mesmo em fail|noaddr no IP fantasma)
  _stale_ids=""
  for _id in ${_raw_stale}; do
    if is_live_node_id "${_id}"; then
      echo "[healer] TIER2: FORGET blocked — ${_id} matches live pod myid"
      METRIC_FORGET_BLOCKED_LIVE=$(( METRIC_FORGET_BLOCKED_LIVE + 1 ))
      emit_k8s_event "REDIS_HEALER_FORGET_BLOCKED_LIVE" \
        "Pod ${HOSTNAME}: refused CLUSTER FORGET of live id ${_id}" "Warning"
      # Tenta refresh de endereço em vez de forget
      _lip=$(live_ip_for_id "${_id}")
      if [ -n "${_lip}" ]; then
        redis_local cluster meet "${_lip}" 6379 >/dev/null 2>&1 || true
      fi
    else
      _stale_ids="${_stale_ids} ${_id}"
    fi
  done
  _stale_ids=$(echo "${_stale_ids}" | sed 's/^ *//')

  [ -z "${_stale_ids}" ] && { rm -f "${STALE_FIRST_SEEN}" 2>/dev/null; return; }

  # Registra primeiro instante observado (somente para IDs realmente esquecíveis)
  [ -f "${STALE_FIRST_SEEN}" ] || touch_file "${STALE_FIRST_SEEN}"
  _stale_age=$(elapsed_since "${STALE_FIRST_SEEN}" 0)

  # So atua apos limiar de 5 minutos
  [ "${_stale_age}" -lt 300 ] && return

  # Re-coleta denylist imediatamente antes do loop de FORGET (após age gate)
  collect_live_peers
  seed_self_live_id
  _live_count=$(live_ids_count)
  if [ "${_live_count:-0}" -lt "${_majority}" ]; then
    echo "[healer] TIER2: live denylist incomplete before FORGET (${_live_count}<${_majority} majority) — skip FORGET (fail-closed)"
    return
  fi

  # Re-filtra candidatos contra denylist fresca
  _forget_ids=""
  for _id in ${_stale_ids}; do
    if is_live_node_id "${_id}"; then
      echo "[healer] TIER2: FORGET blocked (pre-loop) — ${_id} matches live pod myid"
      METRIC_FORGET_BLOCKED_LIVE=$(( METRIC_FORGET_BLOCKED_LIVE + 1 ))
      emit_k8s_event "REDIS_HEALER_FORGET_BLOCKED_LIVE" \
        "Pod ${HOSTNAME}: refused CLUSTER FORGET of live id ${_id}" "Warning"
    else
      _forget_ids="${_forget_ids} ${_id}"
    fi
  done
  _forget_ids=$(echo "${_forget_ids}" | sed 's/^ *//')
  [ -z "${_forget_ids}" ] && { rm -f "${STALE_FIRST_SEEN}" 2>/dev/null; return; }

  echo "[healer] TIER2: forgetting stale nodes (age=${_stale_age}s): ${_forget_ids}"
  _i=0
  while [ "${_i}" -lt "${REPLICAS}" ]; do
    _ip=$(resolve_peer_ip "${_i}")
    _host="${_ip}"
    [ -z "${_host}" ] && _host=$(node_fqdn "${_i}")
    if redis_peer "${_host}" ping >/dev/null 2>&1; then
      for _id in ${_forget_ids}; do
        # Re-check denylist no momento do forget (race com pod restart)
        if is_live_node_id "${_id}"; then
          METRIC_FORGET_BLOCKED_LIVE=$(( METRIC_FORGET_BLOCKED_LIVE + 1 ))
          continue
        fi
        redis_peer "${_host}" cluster forget "${_id}" >/dev/null 2>&1 || true
      done
    fi
    _i=$(( _i + 1 ))
  done

  touch_file "${LAST_FORGET_TIME}"
  rm -f "${STALE_FIRST_SEEN}" 2>/dev/null || true
  emit_k8s_event "REDIS_HEALER_FORGET" \
    "Pod ${HOSTNAME}: forgot stale nodes (${_forget_ids})" "Normal"
}

# ---------------------------------------------------------------------------
# TIER 1b: heal_role_inversion — ordinals 0..PRIMARIES-1 only (self)
# Pós-failover: primary morre, pair-replica promove com slots; primary volta como
# slave da replica. Manual fix: CLUSTER FAILOVER TAKEOVER no primary invertido.
# Aguarda 60s como slave (evita race com eleição natural) + circuit breaker 5 min.
# ---------------------------------------------------------------------------
heal_role_inversion() {
  [ "${REDIS_ALIVE}" = "true" ] || return
  # Apenas ordinals deterministicamente masters
  case "${ORDINAL}" in
    ''|*[!0-9]*) return ;;
  esac
  [ "${ORDINAL}" -lt "${PRIMARIES}" ] || return

  if [ "${SELF_ROLE}" != "slave" ]; then
    rm -f "${ROLE_INVERSION_SINCE}" 2>/dev/null || true
    return
  fi

  # Já é master no papel pretendido — nada a fazer (SELF_ROLE=slave path only)
  [ -f "${ROLE_INVERSION_SINCE}" ] || touch_file "${ROLE_INVERSION_SINCE}"

  _elapsed_cb=$(elapsed_since "${LAST_TAKEOVER_TIME}" 9999)
  [ "${_elapsed_cb}" -lt 300 ] && return

  _inv_age=$(elapsed_since "${ROLE_INVERSION_SINCE}" 0)
  [ "${_inv_age}" -lt 60 ] && return

  # Confirma pair-replica (ordinal+PRIMARIES, …) é master com slots — inversão clássica
  _pair_has_slots=0
  _p=$(( ORDINAL + PRIMARIES ))
  while [ "${_p}" -lt "${REPLICAS}" ]; do
    _pip=$(resolve_peer_ip "${_p}")
    _phost="${_pip}"
    [ -z "${_phost}" ] && _phost=$(node_fqdn "${_p}")
    if redis_peer "${_phost}" ping >/dev/null 2>&1; then
      _prole=$(redis_peer "${_phost}" role 2>/dev/null | head -n 1 | tr -d '[:space:]\r')
      _pline=$(redis_peer "${_phost}" cluster nodes 2>/dev/null | grep ' myself' || true)
      _pslots=$(echo "${_pline}" | awk '{print $9}')
      if [ "${_prole}" = "master" ] && [ -n "${_pslots}" ] && [ "${_pslots}" != "-" ]; then
        _pair_has_slots=1
        break
      fi
    fi
    _p=$(( _p + PRIMARIES ))
  done

  # Sem pair com slots: ainda assim reclaim se somos primary ordinal slave por >60s
  # (pair pode estar down; TAKEOVER recupera quando temos cópia local dos slots via repl)
  if [ "${_pair_has_slots}" -eq 0 ]; then
    echo "[healer] ROLE_INVERSION: ordinal ${ORDINAL} slave ${_inv_age}s but no pair master+slots seen — TAKEOVER anyway"
  else
    echo "[healer] ROLE_INVERSION: ordinal ${ORDINAL} is slave of pair replica with slots (${_inv_age}s) — CLUSTER FAILOVER TAKEOVER"
  fi

  if redis_local cluster failover takeover >/dev/null 2>&1; then
    touch_file "${LAST_TAKEOVER_TIME}"
    rm -f "${ROLE_INVERSION_SINCE}" 2>/dev/null || true
    emit_k8s_event "REDIS_HEALER_TAKEOVER" \
      "Pod ${HOSTNAME}: CLUSTER FAILOVER TAKEOVER — reclaimed intended primary role after inversion" "Normal"
  else
    echo "[healer] ROLE_INVERSION: TAKEOVER command failed on ${HOSTNAME}"
    touch_file "${LAST_TAKEOVER_TIME}"
    emit_k8s_event "REDIS_HEALER_TAKEOVER_FAIL" \
      "Pod ${HOSTNAME}: CLUSTER FAILOVER TAKEOVER failed while role=slave (intended primary)" "Warning"
  fi
}

# ---------------------------------------------------------------------------
# TIER 1b: heal_replication — somente ordinals de replica (ORDINAL >= PRIMARIES)
# Cura replica com master_link_status=down por > 2 minutos.
# NÃO roda em primary ordinals (slave pós-failover → heal_role_inversion / TAKEOVER).
# Antes do REPLICATE: refresh de endereço do master alvo se estiver fail|noaddr.
# Circuit breaker: maximo de 1 replicate por janela de 10 min
# ---------------------------------------------------------------------------
heal_replication() {
  [ "${REDIS_ALIVE}" = "true" ] || return
  # Primary ordinals that are temporarily slave must TAKEOVER, not REPLICATE self
  case "${ORDINAL}" in
    ''|*[!0-9]*) return ;;
  esac
  [ "${ORDINAL}" -ge "${PRIMARIES}" ] || return
  [ "${SELF_ROLE}" = "slave" ] || return
  [ "${REPL_LINK}" = "up" ] && return

  # Verifica circuit breaker
  _elapsed=$(elapsed_since "${LAST_REPLICATE_TIME}" 9999)
  [ "${_elapsed}" -lt 600 ] && return

  # So atua apos limiar de 2 minutos
  _link_age=$(elapsed_since "${REPL_LINK_DOWN_SINCE}" 0)
  [ "${_link_age}" -lt 120 ] && return

  _mord=$(( ORDINAL % PRIMARIES ))
  _mip=$(resolve_peer_ip "${_mord}")
  _mhost="${_mip}"
  [ -z "${_mhost}" ] && _mhost=$(node_fqdn "${_mord}")
  _mfqdn=$(node_fqdn "${_mord}")

  # Verifica se o master esperado esta alcancavel antes de agir
  redis_peer "${_mhost}" ping >/dev/null 2>&1 || return

  # Master alvo deve ser master — se ainda é slave (inversão), não REPLICATE
  _mrole=$(redis_peer "${_mhost}" role 2>/dev/null | head -n 1 | tr -d '[:space:]\r')
  if [ "${_mrole}" != "master" ]; then
    echo "[healer] REPLICATE: intended master ${_mfqdn} role=${_mrole:-unknown} — skip (wait for TAKEOVER)"
    return
  fi

  _mid=$(redis_peer "${_mhost}" cluster myid 2>/dev/null | tr -d '[:space:]\r')
  [ -z "${_mid}" ] && return

  # Address refresh do master alvo se o ID local estiver fail|noaddr (IP fantasma)
  _stale_line=$(redis_local cluster nodes | grep -E "(fail|noaddr)" | awk -v id="${_mid}" '$1 == id { print; exit }')
  if [ -n "${_stale_line}" ] && [ -n "${_mip}" ]; then
    echo "[healer] REPLICATE: master id ${_mid} stale locally — MEET ${_mip} before replicate"
    redis_local cluster meet "${_mip}" 6379 >/dev/null 2>&1 || true
    sleep 1
  elif [ -n "${_mip}" ] && ! peer_in_topology "${_mip}" "${_mid}"; then
    echo "[healer] REPLICATE: master ${_mid} missing from topology — MEET ${_mip}"
    redis_local cluster meet "${_mip}" 6379 >/dev/null 2>&1 || true
    sleep 1
  fi

  echo "[healer] TIER1b: replica link down ${_link_age}s — replicating to ${_mhost} (${_mid})"
  redis_local cluster replicate "${_mid}" >/dev/null || true
  touch_file "${LAST_REPLICATE_TIME}"
  emit_k8s_event "REDIS_HEALER_REPLICATE" \
    "Pod ${HOSTNAME}: re-established replication to ${_mfqdn} (${_mid})" "Normal"
}

# ---------------------------------------------------------------------------
# TIER 1b: heal_mesh — todos sidecars (visão local)
# Detecta peers por IP e/ou myid (não só FQDN); MEET por IP; verifica membership.
# Circuit breaker: maximo de 1 meet por peer por janela de 5 min
# ---------------------------------------------------------------------------
heal_mesh() {
  [ "${REDIS_ALIVE}" = "true" ] || return

  _i=0
  while [ "${_i}" -lt "${REPLICAS}" ]; do
    [ "${_i}" = "${ORDINAL}" ] && { _i=$(( _i + 1 )); continue; }

    _meet_file="${LAST_MEET_TIME}_${_i}"
    _elapsed=$(elapsed_since "${_meet_file}" 9999)
    [ "${_elapsed}" -lt 300 ] && { _i=$(( _i + 1 )); continue; }

    _ip=$(resolve_peer_ip "${_i}")
    _host="${_ip}"
    [ -z "${_host}" ] && _host=$(node_fqdn "${_i}")
    _fqdn=$(node_fqdn "${_i}")

    # So atua se o peer estiver alcancavel
    if ! redis_peer "${_host}" ping >/dev/null 2>&1; then
      _i=$(( _i + 1 ))
      continue
    fi

    _pmid=$(redis_peer "${_host}" cluster myid 2>/dev/null | tr -d '[:space:]\r')

    if peer_in_topology "${_ip}" "${_pmid}"; then
      _i=$(( _i + 1 ))
      continue
    fi

    # Preferir MEET por IP (entradas IP-only não batem FQDN no cluster nodes)
    _meet_target="${_ip}"
    [ -z "${_meet_target}" ] && _meet_target="${_fqdn}"

    echo "[healer] TIER1b: peer ${_fqdn} (ip=${_ip:-?} id=${_pmid:-?}) missing — CLUSTER MEET ${_meet_target}"
    if redis_local cluster meet "${_meet_target}" 6379 >/dev/null 2>&1; then
      if verify_meet_membership "${_ip}" "${_pmid}"; then
        emit_k8s_event "REDIS_HEALER_MEET" \
          "Pod ${HOSTNAME}: re-introduced ${_fqdn} (${_meet_target}) via CLUSTER MEET" "Normal"
      else
        METRIC_MEET_FAIL=$(( METRIC_MEET_FAIL + 1 ))
        emit_k8s_event "REDIS_HEALER_MEET_FAIL" \
          "Pod ${HOSTNAME}: MEET ${_meet_target} sent but peer not in topology after verify" "Warning"
      fi
    else
      METRIC_MEET_FAIL=$(( METRIC_MEET_FAIL + 1 ))
      emit_k8s_event "REDIS_HEALER_MEET_FAIL" \
        "Pod ${HOSTNAME}: CLUSTER MEET ${_meet_target} command failed" "Warning"
    fi
    touch_file "${_meet_file}"
    _i=$(( _i + 1 ))
  done
}

# ---------------------------------------------------------------------------
# TIER 1b: heal_incomplete_slots
# Se slots locais < 16384 e um peer pingável tem 16384, dirige MEET mesh a esse peer.
# Sem ADDSLOTS / RESET. Alerta persistente + métrica.
# Circuit breaker: 5 min.
# ---------------------------------------------------------------------------
heal_incomplete_slots() {
  [ "${REDIS_ALIVE}" = "true" ] || return
  [ "${SLOTS_ASSIGNED:-0}" -ge 16384 ] 2>/dev/null && return
  # Se SLOTS_ASSIGNED não é numérico, aborta
  case "${SLOTS_ASSIGNED}" in
    ''|*[!0-9]*) return ;;
  esac
  [ "${SLOTS_ASSIGNED}" -ge 16384 ] && return

  _elapsed=$(elapsed_since "${LAST_SLOTS_MESH_TIME}" 9999)
  [ "${_elapsed}" -lt 300 ] && return

  emit_k8s_event "REDIS_INCOMPLETE_SLOTS" \
    "Pod ${HOSTNAME}: only ${SLOTS_ASSIGNED}/16384 slots assigned — attempting mesh toward full peer" "Warning"

  _full_ip=""
  _full_id=""
  _full_ord=""
  _i=0
  while [ "${_i}" -lt "${REPLICAS}" ]; do
    [ "${_i}" = "${ORDINAL}" ] && { _i=$(( _i + 1 )); continue; }
    _ip=$(resolve_peer_ip "${_i}")
    _host="${_ip}"
    [ -z "${_host}" ] && _host=$(node_fqdn "${_i}")
    if redis_peer "${_host}" ping >/dev/null 2>&1; then
      _pslots=$(redis_peer "${_host}" cluster info 2>/dev/null \
        | awk -F: '/^cluster_slots_assigned:/{gsub(/\r/,"",$2); print $2}')
      if [ "${_pslots}" = "16384" ]; then
        _full_ip="${_ip}"
        _full_id=$(redis_peer "${_host}" cluster myid 2>/dev/null | tr -d '[:space:]\r')
        _full_ord="${_i}"
        break
      fi
    fi
    _i=$(( _i + 1 ))
  done

  if [ -z "${_full_ord}" ] && [ -z "${_full_ip}" ]; then
    echo "[healer] SLOTS: incomplete (${SLOTS_ASSIGNED}/16384) and no peer with full coverage found"
    touch_file "${LAST_SLOTS_MESH_TIME}"
    return
  fi

  _meet_target="${_full_ip}"
  [ -z "${_meet_target}" ] && _meet_target=$(node_fqdn "${_full_ord}")

  echo "[healer] SLOTS: local ${SLOTS_ASSIGNED}/16384 — MEET full peer ord=${_full_ord} ${_meet_target}"
  if redis_local cluster meet "${_meet_target}" 6379 >/dev/null 2>&1; then
    if verify_meet_membership "${_full_ip}" "${_full_id}"; then
      emit_k8s_event "REDIS_HEALER_SLOTS_MESH" \
        "Pod ${HOSTNAME}: MEET toward full-slot peer ${_meet_target} (local slots=${SLOTS_ASSIGNED})" "Normal"
    else
      METRIC_MEET_FAIL=$(( METRIC_MEET_FAIL + 1 ))
      emit_k8s_event "REDIS_HEALER_MEET_FAIL" \
        "Pod ${HOSTNAME}: slots-mesh MEET ${_meet_target} not reflected in topology" "Warning"
    fi
  else
    METRIC_MEET_FAIL=$(( METRIC_MEET_FAIL + 1 ))
    emit_k8s_event "REDIS_HEALER_MEET_FAIL" \
      "Pod ${HOSTNAME}: slots-mesh CLUSTER MEET ${_meet_target} failed" "Warning"
  fi

  # Bidirecional leve: pede ao peer full que nos conheça (via IP local se possível)
  _self_ip=$(resolve_peer_ip "${ORDINAL}")
  if [ -n "${_self_ip}" ] && [ -n "${_meet_target}" ]; then
    redis_peer "${_meet_target}" cluster meet "${_self_ip}" 6379 >/dev/null 2>&1 || true
  fi

  touch_file "${LAST_SLOTS_MESH_TIME}"
}

# ---------------------------------------------------------------------------
# Checagens cluster-wide somente no lider (a cada 4 loops = ~60s)
# Somente alerta — sem remediacao automatica destrutiva para estes casos
# ---------------------------------------------------------------------------
run_cluster_wide_check() {
  echo "[healer] leader: running cluster-wide check..."

  _check_out=$(redis-cli --cluster check "localhost:6379" 2>/dev/null || true)

  # Open slots (migrating/importing — NAO confundir com linhas normais "-> N keys")
  OPEN_SLOTS=$(echo "${_check_out}" | grep -c 'migrating\|importing' 2>/dev/null) || OPEN_SLOTS=0
  if [ "${OPEN_SLOTS:-0}" -gt 0 ]; then
    emit_k8s_event "REDIS_OPEN_SLOTS" \
      "Pod ${HOSTNAME}: ${OPEN_SLOTS} open slot(s) detected — manual intervention required" "Warning"
  fi

  # Contagem de masters — parse flags comma-separated (myself,master / master / slave).
  # NÃO usar grep ' master': linhas myself,master não têm espaço antes de "master"
  # e geram falso positivo de mismatch (conta PRIMARIES-1 quando o self é master).
  ACTUAL_MASTERS=$(redis_local cluster nodes | awk '{
    n = split($3, f, ",")
    for (i = 1; i <= n; i++) if (f[i] == "master") c++
  } END { print c+0 }')
  if [ "${ACTUAL_MASTERS}" != "${PRIMARIES}" ]; then
    emit_k8s_event "REDIS_MASTER_COUNT_MISMATCH" \
      "Pod ${HOSTNAME}: expected ${PRIMARIES} masters but found ${ACTUAL_MASTERS}" "Warning"
  fi

  # Cobertura completa de slots (alerta; remedação via heal_incomplete_slots)
  _assigned=$(redis_local cluster info | awk -F: '/^cluster_slots_assigned:/{gsub(/\r/,"",$2); print $2}')
  if [ "${_assigned}" != "16384" ]; then
    emit_k8s_event "REDIS_INCOMPLETE_SLOTS" \
      "Pod ${HOSTNAME}: only ${_assigned}/16384 slots assigned" "Warning"
  fi

  echo "[healer] cluster-wide check complete: masters=${ACTUAL_MASTERS}/${PRIMARIES} slots=${_assigned}/16384 open=${OPEN_SLOTS}"
}

# =============================================================================
# LOOP PRINCIPAL
# =============================================================================

while true; do
  # 1. Saude local (a cada 15 s)
  collect_local_health || true

  # 2. Eleicao de lider
  manage_lease || true

  # 3. Heals não-destrutivos (todos sidecars com redis vivo) — ordem fixa:
  #    address_refresh → mesh (IP) → role_inversion (primaries) →
  #    replicate (replicas) → slot-coverage mesh
  #    Roda mesmo com cluster_state=fail para sair de CLUSTERDOWN.
  if [ "${REDIS_ALIVE}" = "true" ]; then
    refresh_stale_addresses || true
    heal_mesh              || true
    heal_role_inversion    || true
    heal_replication       || true
    heal_incomplete_slots  || true
  fi

  # 4. FORGET (líder only, cluster ok, sem multi-pod failure) — guarded + denylist
  if [ "${IS_LEADER}" = "true" ] && [ "${CLUSTER_STATE}" = "ok" ]; then
    check_multi_pod_failure || true
    if [ "${IS_MULTI_FAILURE}" != "true" ]; then
      heal_stale_nodes || true
    else
      echo "[healer] Multi-pod failure detected — suppressing Tier-2 FORGET"
    fi
  fi

  # 5. Exportacao de metricas (após heals para incluir contadores do ciclo)
  export_metrics || true

  # 6. Checagem cluster-wide (lider, a cada ~60 s)
  if [ "${IS_LEADER}" = "true" ] && [ $(( LOOP_COUNT % 4 )) -eq 0 ]; then
    run_cluster_wide_check || true
  fi

  LOOP_COUNT=$(( LOOP_COUNT + 1 ))
  sleep 15
done
