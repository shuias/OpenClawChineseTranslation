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
  # 重要：本函数的 stdout 会被 compose_up 读回当成 docker 参数，
  # 因此日志一律走 stderr。否则日志行会变成 docker 的子命令，
  # 实测 2026-11-24/25 连续两天 --daily 失败：
  #   unknown docker command: "compose [时间] 使用 compose 文件：docker-compose.yml + docker-compose.switch.yml"
  local args=(-f "$COMPOSE_FILE")
  if [ -f "$COMPOSE_SWITCH_FILE" ]; then
    args+=(-f "$COMPOSE_SWITCH_FILE")
    log "使用 compose 文件：$(basename "$COMPOSE_FILE") + $(basename "$COMPOSE_SWITCH_FILE")" >&2
  else
    log "使用 compose 文件：$(basename "$COMPOSE_FILE")（未发现 switch 覆盖文件）" >&2
  fi
  printf '%s\n' "${args[@]}"
}

base_of() { printf '%s\n' "$1" | sed -E 's/^v?([0-9]+\.[0-9]+\.[0-9]+).*/\1/'; }

ver_cmp() {  # 返回 -1/0/1（仅 x.y.z 本体）
  local a b i d
  a=(${1//./ }); b=(${2//./ })
  for i in 0 1 2; do
    d=$(( ${a[i]:-0} - ${b[i]:-0} ))
    if [ "$d" -gt 0 ]; then echo 1; return; fi
    if [ "$d" -lt 0 ]; then echo -1; return; fi
  done
  echo 0
}

# 自建镜像没有 org.openclaw.build.version 标签，版本从容器内 package.json 取
running_base() {
  docker exec openclaw node -p "require('/app/package.json').version" 2>/dev/null
}

# 候选镜像的版本就是 tag 本身（如 2026.11.7-zh.1）
cand_base() { printf '%s\n' "${1:-}"; }

# 自动部署闸门：只允许「节点也支持」的版本升级，并且要求新镜像已烘入
# 版本一致性补丁。2026-11-25 定：上游升网关会静默踢掉旧节点、并丢掉写在
# 容器可写层里的汉化补丁，因此默认拦住跨版本部署，需要人工用
# ALLOW_CROSS_UPGRADE=1 显式放行。
deploy_guard() {
  local ver rb cb
  ver="${1:-}"
  [ -n "$ver" ] || return 0
  rb="$(running_base || true)"; rb="${rb:-unknown}"
  cb="$(cand_base "$ver" || true)"; cb="${cb:-unknown}"
  log "闸门：运行中网关=$(base_of "$rb") 候选镜像=$(base_of "$cb")（构建日 $(cat "$STATE_BUILT_DATE" 2>/dev/null || echo 无)）"
  if [ "$(ver_cmp "$(base_of "$cb")" "$(base_of "$rb")")" -gt 0 ]; then
    local nb; nb="$(nodes_version_spread)"
    log "闸门：节点版本分布 = ${nb:-未知}"
    if [ "${ALLOW_CROSS_UPGRADE:-0}" = "1" ]; then
      log "闸门：ALLOW_CROSS_UPGRADE=1，放行跨版本升级（请确认已升级全部节点）"
    else
      log "闸门：拦截跨版本升级。先升级所有节点到 $(base_of "$cb")，再 ALLOW_CROSS_UPGRADE=1 重跑"
      return 1
    fi
  fi
  # 补丁烘入检查：镜像里没有 zh-cohesion 时，部署后需补 dist 模式补丁
  if [ "$(image_has_cohesion "openclaw-zh:$ver")" = "0" ]; then
    log "闸门：镜像 ${ver} 未烘入版本一致性补丁 ⇒ 部署后执行 patch-in-container"
    APPLY_COHESION_AFTER=1
  fi
  return 0
}

nodes_version_spread() {
  docker exec openclaw openclaw nodes status --json 2>/dev/null     | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);const n=(j.nodes||[]).filter(x=>x&&x.version);console.log(n.map(x=>x.version).sort().join(" ")||"")}catch(e){console.log("")}})' 2>/dev/null
}

image_has_cohesion() {
  # 构建时 /*zh-cohesion*/ 注释会被剥掉，所以按补丁实际代码形状判断：
  # 网关侧 compareOpenClawReleaseVersions(a.split(/[-+]/,1)[0], b.split(/[-+]/,1)[0])
  # UI   侧 nodeVersion.split(/[-+]/,1)[0] !== gatewayVersion.split(/[-+]/,1)[0]
  docker run --rm --entrypoint sh "$1" -c 'n=0; for f in /app/dist/message-handler-*.mjs /app/dist/control-ui/assets/view-*.js; do [ -f "$f" ] || continue; if grep -qF -- "[-+]/,1)[0]" "$f" || grep -qF -- "[-+]/, 1)[0]" "$f"; then n=$((n+1)); fi; done; [ "$n" -ge 2 ] && echo 1 || echo 0' 2>/dev/null | tail -1
}

patch_in_container() {
  local tool=/home/node/.openclaw/tools/openclaw-zh-version-cohesion/patch-version-cohesion.mjs
  docker exec openclaw test -f "$tool" 2>/dev/null || { log "补丁：容器内找不到 $tool（需 bind mount ~/.openclaw）"; return 1; }
  docker exec openclaw node "$tool" apply /app/dist 2>&1 | tail -4 | tee -a "$LOG"
  log "补丁：已对容器 /app/dist 应用；需网关重启才加载（宿主 docker restart openclaw 或网关内 restart）"
}

compose_up() {
  local map; map="$(compose_files_args)"
  local fargs=(); while IFS= read -r line; do fargs+=("$line"); done <<<"$map"
  ( cd "$REPO_ROOT" && docker compose "${fargs[@]}" up -d 2>&1 ) | tail -6 | tee -a "$LOG"
}

# 部署后收尾：让新 dist 真正被加载。
#   - 镜像换了（compose 重建了容器）⇒ 容器已是新进程，无需再 restart；
#   - 只对容器可写层打过补丁（patch_in_container）⇒ 必须 restart 才加载。
# 用户 2026-11-25 批准：--first/--daily 成功后自动 docker restart openclaw。
# 撤销：给 timer 加 Environment=NO_AUTO_RESTART=1。
restart_gateway_after_deploy() {
  if [ "${NO_AUTO_RESTART:-0}" = "1" ]; then log "收尾：NO_AUTO_RESTART=1，跳过自动重启"; return 0; fi
  if [ "${APPLY_COHESION_AFTER:-0}" != "1" ] && [ "${FORCE_RESTART_AFTER:-0}" != "1" ]; then
    log "收尾：镜像自带补丁且容器已更新，无需 docker restart"
    return 0
  fi
  log "收尾：docker restart openclaw（让新 dist 生效，约 5-15 秒中断）"
  docker restart openclaw 2>&1 | tail -2 | tee -a "$LOG"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 "http://127.0.0.1:${PORT:-18789}/health" 2>/dev/null || echo 000)"
    [ "$code" = "200" ] && { log "收尾：/health 200（第 $i 次探测）"; return 0; }
    sleep 5
  done
  log "收尾警告：12 次探测内 /health 未回到 200，请人工确认网关状态"
  return 1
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
  local rb cb; rb="$(running_base || true)"; cb="$(cand_base "$ver" || true)"
  log "版本本体：运行中=${rb:-未知} 候选镜像=${cb:-未知}（跨版本需 ALLOW_CROSS_UPGRADE=1）"
  log "镜像补丁烘入：${ver} => $(image_has_cohesion "openclaw-zh:$ver" 2>/dev/null || echo 未知)"
  log "节点版本：$(nodes_version_spread || echo 未知)"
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
      deploy_guard "$ver" || { log "--first 被闸门拦截，未部署"; return 1; }
      compose_up || { log "--first 部署失败"; return 1; }
      [ "${APPLY_COHESION_AFTER:-0}" = "1" ] && patch_in_container
      # --first 是新建容器，进程本来就是新的；只有补过可写层补丁才需要 restart
      restart_gateway_after_deploy || true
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
      # 2026-11-25 改为补部署窗口：旧写法要求 built-date 恰好等于昨天，一旦某天
      # 部署失败（11-25 就是日志 bug 把 --daily 打挂），此后的 timer 会永远跳过，
      # 已构建的镜像再也不会上线。现在只排除「今天刚构建」（由 --first 处理），
      # 其余未部署的构建都在本窗口内补做。
      if [ "$bdate" = "$today" ]; then
        log "--daily 跳过：$ver 今天才构建（当日由 --first 处理，明日本 timer 部署）"
        return 0
      fi
      if [ -z "$bdate" ]; then
        log "--daily 跳过：没有构建日期记录"
        return 0
      fi
      if [ "$bdate" != "$yesterday" ]; then
        local age; age=$(( ( $(date -d "$today" +%s) - $(date -d "$bdate" +%s) ) / 86400 ))
        log "--daily 补部署窗口：构建日 $bdate（${age} 天前，非昨天 $yesterday），仍未部署 ⇒ 继续"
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
      deploy_guard "$ver" || { log "--daily 被闸门拦截，未部署"; return 1; }
      compose_up || { log "--daily 部署失败"; return 1; }
      [ "${APPLY_COHESION_AFTER:-0}" = "1" ] && patch_in_container
      FORCE_RESTART_AFTER=1
      restart_gateway_after_deploy || true
      printf '%s\n' "$ver" > "$STATE_DEPLOYED"
      log "--daily 完成：已部署 $ver"
      ;;

    *) log "未知参数 $mode（支持 --first/--daily/--status）"; return 2 ;;
  esac
}

main "$@"
