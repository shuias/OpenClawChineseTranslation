#!/usr/bin/env bash
# ============================================================
# 用 docker compose 部署本地构建好的 openclaw-zh 镜像。
#
# 规则（2026-11-16 定）：
#   1) 新镜像构建成功后，首次立即部署（--first，由 docker-autobuild.sh 调用）
#   2) 以后每次新镜像构建成功，次日的 06:00 由 systemd timer 用 --daily 重启部署
#
# 用法:
#   docker-deploy-compose.sh --first    构建立即部署：容器不在跑就 up -d
#   docker-deploy-compose.sh --daily    次日重启部署：昨天构建过且尚未部署则 up -d
#   docker-deploy-compose.sh --status   只读：打印当前部署状态，不动任何东西
#
# 前置条件（重要）：宿主机 18789 端口必须空闲。本地源码只是构建用，
# 不得同时运行 openclaw-gateway.service 之类的本地开发服务，否则端口冲突。
# ============================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_FILE="$REPO_ROOT/docker-compose.yml"
# 2026-11-23 修复：实际在跑的容器是用 docker-compose.yml + docker-compose.switch.yml
# 创建的（数据目录 bind 到宿主 ~/.openclaw，并带 host.docker.internal）。
# 只用主文件 up -d 会把卷换回 named volume openclaw-data（2026-11-05 的旧数据），
# 等于回滚掉现有配置/凭据/会话。因此存在 switch 文件时必须一起带上。
COMPOSE_SWITCH_FILE="$REPO_ROOT/docker-compose.switch.yml"
OUT_DIR="${OPENCLAW_ZH_IMAGE_DIR:-$REPO_ROOT/docker-image}"
STATE_VERSION="$OUT_DIR/.built-version"
STATE_BUILT_DATE="$OUT_DIR/.built-date"
STATE_DEPLOYED="$OUT_DIR/.deployed-version"
LOG="$OUT_DIR/deploy.log"
PORT="${OPENCLAW_HOST_PORT:-18789}"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }

port_holder() { ss -ltnH "sport = :$PORT" 2>/dev/null | head -1; }

compose_files_args() {
  local args=(-f "$COMPOSE_FILE")
  if [ -f "$COMPOSE_SWITCH_FILE" ]; then
    args+=(-f "$COMPOSE_SWITCH_FILE")
    log "使用 compose 文件：$(basename "$COMPOSE_FILE") + $(basename "$COMPOSE_SWITCH_FILE")"
  else
    log "使用 compose 文件：$(basename "$COMPOSE_FILE")（未发现 switch 覆盖文件）"
  fi
  printf '%s\n' "${args[@]}"
}

compose_up() {
  local map; map="$(compose_files_args)"
  local fargs=(); while IFS= read -r line; do fargs+=("$line"); done <<<"$map"
  ( cd "$REPO_ROOT" && docker compose "${fargs[@]}" up -d 2>&1 ) | tail -6 | tee -a "$LOG"
}

status() {
  local ver dver cur running
  ver="$(cat "$STATE_VERSION" 2>/dev/null || echo 未构建)"
  dver="$(cat "$STATE_DEPLOYED" 2>/dev/null || echo 未部署)"
  cur="$(cat "$STATE_BUILT_DATE" 2>/dev/null || echo 无日期)"
  running="$(docker ps --format '{{.Names}} {{.Image}} {{.Status}}' 2>/dev/null | awk '$1=="openclaw"' || true)"
  log "已构建=$ver（构建日 $cur）已部署=$dver"
  log "容器: ${running:-未在运行}"
  local holder; holder="$(port_holder)"
  log "宿主机 :$PORT ${holder:-空闲}"
}

main() {
  local mode="${1:---status}"
  [ -f "$COMPOSE_FILE" ] || { log "缺少 $COMPOSE_FILE"; return 1; }
  mkdir -p "$OUT_DIR"

  case "$mode" in
    --status) status; return 0 ;;

    --first)
      local ver; ver="$(cat "$STATE_VERSION" 2>/dev/null || true)"
      [ -n "$ver" ] || { log "--first 失败：没有已构建版本记录"; return 1; }
      if [ -n "$(docker ps --format '{{.Names}}' 2>/dev/null | grep -x openclaw || true)" ]; then
        log "--first 已有 openclaw 容器在跑，跳过（重建请用 docker compose up -d）"
        return 0
      fi
      if [ -n "$(port_holder)" ] && [ -z "$(docker ps -q --filter publish=$PORT 2>/dev/null)" ]; then
        log "--first 跳过：宿主机 :$PORT 已被非 Docker 进程占用（本地开发服务）；先停掉它再部署"
        return 0
      fi
      log "--first 立即部署 openclaw-zh:local（版本 $ver）"
      compose_up || { log "--first 部署失败"; return 1; }
      printf '%s\n' "$ver" > "$STATE_DEPLOYED"
      log "--first 完成：已部署 $ver"
      ;;

    --daily)
      local ver bdate dver today yesterday
      ver="$(cat "$STATE_VERSION" 2>/dev/null || true)"
      bdate="$(cat "$STATE_BUILT_DATE" 2>/dev/null || true)"
      dver="$(cat "$STATE_DEPLOYED" 2>/dev/null || true)"
      today="$(date +%F)"; yesterday="$(date -d yesterday +%F 2>/dev/null || date -v-1d +%F)"
      [ -n "$ver" ] || { log "--daily 无已构建版本，跳过"; return 0; }
      if [ "$bdate" != "$yesterday" ]; then
        log "--daily 跳过：镜像不是昨天构建的（构建日 $bdate，昨天 $yesterday）"
        return 0
      fi
      if [ "$dver" = "$ver" ]; then
        log "--daily 跳过：$ver 已在构建当日部署过"
        return 0
      fi
      if [ -n "$(port_holder)" ] && [ -z "$(docker ps -q --filter publish=$PORT 2>/dev/null)" ]; then
        log "--daily 跳过：宿主机 :$PORT 被非 Docker 进程占用"
        return 0
      fi
      log "--daily 昨日（$bdate）构建成功，现在重启部署 $ver"
      compose_up || { log "--daily 部署失败"; return 1; }
      printf '%s\n' "$ver" > "$STATE_DEPLOYED"
      log "--daily 完成：已部署 $ver"
      ;;

    *) log "未知参数 $mode（支持 --first/--daily/--status）"; return 2 ;;
  esac
}

main "$@"
