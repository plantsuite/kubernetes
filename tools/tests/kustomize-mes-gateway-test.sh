#!/usr/bin/env bash
set -euo pipefail

ONPREM="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ONPREM"

services=(wd mes production gateway workflows)
overlays=(base demo production)

expect_image_names_for() {
  local svc="$1"
  case "$svc" in
    wd) printf '%s\n' "plantsuite.azurecr.io/wd-api:" "plantsuite.azurecr.io/plantsuite-wd:" ;;
    mes) printf '%s\n' "plantsuite.azurecr.io/plantsuite-mes:" ;;
    production) printf '%s\n' "plantsuite.azurecr.io/production-api:" ;;
    gateway) printf '%s\n' "plantsuite.azurecr.io/gateway-api:" "plantsuite.azurecr.io/plantsuite-gateway:" ;;
    workflows) printf '%s\n' "plantsuite.azurecr.io/plantsuite-workflows:" ;;
  esac
}

path_for() {
  local overlay="$1" svc="$2"
  if [[ "$overlay" == "base" ]]; then
    printf 'k8s/base/plantsuite/%s' "$svc"
  else
    printf 'k8s/overlays/%s/plantsuite/%s' "$overlay" "$svc"
  fi
}

fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}

for svc in "${services[@]}"; do
  for overlay in "${overlays[@]}"; do
    path=$(path_for "$overlay" "$svc")
    rendered=$(kubectl kustomize "$path") || fail "kubectl kustomize $path"

    echo "$rendered" | grep -q 'plantsuite\.local' || fail "$path missing .plantsuite.local hosts"

    if [[ "$svc" == "mes" || "$svc" == "wd" ]]; then
      echo "$rendered" | grep -q 'appsettings_PortalUrl: https://portal.plantsuite.local' \
        || fail "$path missing appsettings_PortalUrl=https://portal.plantsuite.local"
    fi

    if [[ "$svc" == "mes" ]]; then
      for link in 'appsettings_WdUrl: https://wd-ui.plantsuite.local' \
        'appsettings_WorkflowsUrl: https://portal.plantsuite.local/fluxos' \
        'appsettings_GatewayUrl: https://gateway-ui.plantsuite.local'; do
        echo "$rendered" | grep -qF "$link" || fail "$path missing $link"
      done
    fi

    if [[ "$svc" == "gateway" ]]; then
      grep -q '^LocalAuth__Password=' k8s/base/plantsuite/gateway/appsettings.env \
        && fail "gateway appsettings.env still has LocalAuth__Password"
      grep -q '^LocalAuth__Password=' k8s/base/plantsuite/gateway/.env.secret \
        || fail "gateway .env.secret missing LocalAuth__Password"
      grep -qE '^[[:space:]]*-[[:space:]]*\.env\.secret$' k8s/base/plantsuite/gateway/kustomization.yaml \
        || fail "gateway kustomization.yaml missing .env.secret in secretGenerator"
      echo "$rendered" | grep -q 'name: plantsuite-gateway-env' \
        || fail "$path missing secret plantsuite-gateway-env"
      echo "$rendered" | grep -qE '^[[:space:]]+LocalAuth__Password:' \
        || fail "$path rendered Secret missing LocalAuth__Password"
    fi

    if [[ "$svc" == "gateway" || "$svc" == "wd" || "$svc" == "workflows" ]]; then
      echo "$rendered" | grep -q 'kind: PodDisruptionBudget' \
        || fail "$path missing PodDisruptionBudget"
      echo "$rendered" | grep -qE '^[[:space:]]+maxUnavailable: 1$' \
        || fail "$path PDB missing maxUnavailable: 1"
      echo "$rendered" | grep -qE '^[[:space:]]+minAvailable:' \
        && fail "$path PDB still has minAvailable"
    fi

    if echo "$rendered" | grep -Eq 'mes\.dev|\.dev\.plantsuite\.com|mqttdev\.plantsuite\.com'; then
      fail "$path contains legacy dev hosts"
    fi

    image_lines=$(echo "$rendered" | grep -E '^[[:space:]]*image:[[:space:]]')

    if echo "$image_lines" | grep -Eq 'plantsuite-wd-ui|plantsuite-production|plantsuite-gateway-ui'; then
      fail "$path contains legacy image names"
    fi

    while IFS= read -r img; do
      echo "$image_lines" | grep -F "$img" | grep -Eq ':v?[0-9]|:pr-' || fail "$path missing pinned image $img"
    done < <(expect_image_names_for "$svc")

    if echo "$image_lines" | grep -q ':latest'; then
      fail "$path still renders :latest image tags"
    fi

    if [[ "$svc" == "workflows" ]]; then
      echo "$rendered" | grep -qE '^[[:space:]]+- workflows\.plantsuite\.local$' \
        || fail "$path missing host workflows.plantsuite.local"
      echo "$rendered" | grep -qF '"CollectionPrefixTag": "wfl"' \
        || fail "$path missing Mongo CollectionPrefixTag wfl"
      # Só o demo tem Redis sem réplica; nos demais a confirmação por réplica fica ligada.
      if [[ "$overlay" == "demo" ]]; then
        echo "$rendered" | grep -A1 -F 'name: Runtime__ConfirmReplicas' | grep -qF 'value: "0"' \
          || fail "$path must set Runtime__ConfirmReplicas to 0"
      else
        echo "$rendered" | grep -qF 'Runtime__ConfirmReplicas' \
          && fail "$path must not set Runtime__ConfirmReplicas"
      fi
    fi
  done
done

for overlay in "${overlays[@]}"; do
  path=$(path_for "$overlay" portal)
  rendered=$(kubectl kustomize "$path") || fail "kubectl kustomize $path"
  echo "$rendered" | grep -qF 'appsettings_ApiUrl__Workflows: https://workflows.plantsuite.local/api/v1' \
    || fail "$path missing appsettings_ApiUrl__Workflows"
done

for overlay in "${overlays[@]}"; do
  [[ "$overlay" == "base" ]] && path=k8s/base/redis || path="k8s/overlays/$overlay/redis"
  rendered=$(kubectl kustomize "$path") || fail "kubectl kustomize $path"
  # o YAML quebra as linhas longas do script: junta antes de procurar
  grep -qF 'maxmemory-policy volatile-lru' <<<"$(tr -d '\\' <<<"$rendered" | tr -s ' \n' ' ')" \
    || fail "$path must evict only keys with a TTL"
done

rabbitmq_rendered=$(kubectl kustomize k8s/base/rabbitmq/plantsuite-rmq) || fail "kubectl kustomize rabbitmq"
echo "$rabbitmq_rendered" | grep -q 'default_user.conf:' || fail "rabbitmq render missing default_user.conf"

printf 'kustomize-mes-gateway tests passed\n'
