#!/usr/bin/env bash
# tools/lib/exec-log.sh
# Log técnico da execução real.
#
# O instalador redireciona o stdout/stderr de real_execute_step para
# REAL_EXEC_LOG_FILE, mas várias funções capturam a saída do kubectl em
# variáveis (ex.: real_apply_kustomize_path) e devolvem apenas
# REAL_LAST_ERROR/REAL_LAST_DETAIL. Sem estas escritas explícitas, uma falha
# nesses caminhos deixava o install-*.log vazio, mesmo com o detalhe do erro
# sendo exibido na tela.
#
# Sem REAL_EXEC_LOG_FILE definido (modo plain/testes) é um no-op.

real_exec_log() {
  [[ -n "${REAL_EXEC_LOG_FILE:-}" ]] || return 0
  printf '%s\n' "$*" >>"$REAL_EXEC_LOG_FILE" 2>/dev/null || true
  return 0
}
