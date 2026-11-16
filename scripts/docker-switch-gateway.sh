#!/usr/bin/env bash
# 把 openclaw 网关从「宿主机 systemd 服务」切到「docker compose 容器」，或切回。
# 复用同一份 ~/.openclaw（配置、凭据、会话状态），不新建配置。
#
#   check     只读体检：端口/镜像/卷/令牌一致性/需要改的 baseUrl
#   up        停本地网关 → 备份并改写 baseUrl → compose up -d → 健康检查
#   back      停容器 → 还原 baseUrl → 启本地 openclaw-gateway.service
#
# 注意：up 会中断当前跑在本地网关上的会话（包括正在回答你的这个进程）。
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAIN="$REPO/docker-compose.yml"; SW="$REPO/docker-compose.switch.yml"
CFG=/home/shuias/.openclaw/openclaw.json
PORT="${OPENCLAW_HOST_PORT:-18789}"
UNIT=openclaw-gateway.service
log(){ printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
port_free(){ ! ss -ltn 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" && $1=="LISTEN"{f=1}END{exit f?0:1}'; }
in_container(){ [ -n "$(docker ps -q --filter publish=$PORT 2>/dev/null)" ]; }

check(){
  log "1) 宿主机 :$PORT -> $(ss -ltn 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" && $1=="LISTEN"{print "占用"; exit}'; echo "${_:-空闲}")"
  log "2) 镜像 openclaw-zh:local -> $(docker images -q openclaw-zh:local | head -1)"
  log "3) 本地服务 $UNIT -> $(systemctl --user is-active $UNIT 2>/dev/null) (pid $(systemctl --user show $UNIT -p MainPID --value))"
  log "4) 配置 baseUrl -> $(python3 -c "import json;print(json.load(open('$CFG'))['models']['providers']['new-api']['baseUrl'])" 2>/dev/null)"
  log "5) .env 令牌与运行中进程令牌是否一致 -> $([ "$(python3 -c "
import hashlib,os,subprocess
p=subprocess.check_output(['systemctl','--user','show',os.environ.get('UNIT','openclaw-gateway.service'),'-p','MainPID','--value']).decode().strip()
env=open('/proc/%s/environ'%p,'rb').read().split(b'\0')
tok=[e.split(b'=',1)[1] for e in env if e.startswith(b'OPENCLAW_GATEWAY_TOKEN=')]
want=[l.split(b'=',1)[1].strip(b'\"') for l in open('$REPO/.env','rb') if l.startswith(b'OPENCLAW_GATEWAY_TOKEN=')]
print(hashlib.sha256((tok[:1]+want[:1])[0]).hexdigest()[:12]==hashlib.sha256((want[:1]+tok[:1])[0]).hexdigest()[:12])" 2>/dev/null)" ] && echo 一致 || echo 需核对)"
  port_free && log "6) 端口检查：空闲，可以切换" || log "6) 端口检查：被占用；up 会先停 $UNIT"
}

restore_baseurl(){
  python3 - "$CFG" "http://127.0.0.1:3110/v1" <<'PY'
import json,sys
cfg,want=sys.argv[1],sys.argv[2]
d=json.load(open(cfg))
p=d.get('models',{}).get('providers',{}).get('new-api')
if p: p['baseUrl']=want; json.dump(d,open(cfg,'w'),indent=2,ensure_ascii=False); print('baseUrl ->',want)
PY
}

rewrite_baseurl(){
  local want="$1"
  [ -f "$CFG" ] || { log "找不到 $CFG"; return 1; }
  cp -f "$CFG" "$CFG.bak.switch-$(date +%F-%H%M%S)"
  python3 - "$CFG" "$want" <<'PY'
import json,sys
cfg,want=sys.argv[1],sys.argv[2]
d=json.load(open(cfg))
p=d.get('models',{}).get('providers',{}).get('new-api')
if p: p['baseUrl']=want; json.dump(d,open(cfg,'w'),indent=2,ensure_ascii=False); print('baseUrl ->',want)
else: print('没有 new-api provider，跳过')
PY
}

up(){
  check
  if in_container; then log "容器已在 :$PORT，先 docker compose down"; ( cd "$REPO" && docker compose -f "$MAIN" -f "$SW" down ) ; fi
  log "停止本地 $UNIT（当前会话可能中断）"
  systemctl --user stop "$UNIT"
  port_free || { log "端口仍被占用，放弃；手动查: ss -ltnp sport = :$PORT"; return 1; }
  rewrite_baseurl "http://host.docker.internal:3110/v1"
  log "compose up -d（override: docker-compose.switch.yml）"
  ( cd "$REPO" && docker compose -f "$MAIN" -f "$SW" up -d ) || { log "up 失败；回滚: systemctl --user start $UNIT"; return 1; }
  local healthy=0; cd "$REPO"
  for i in $(seq 1 18); do sleep 5; curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && { healthy=1; log "健康检查通过（$((i*5))s）"; break; }; done
  if [ "$healthy" != "1" ]; then
    log "healthz 90s 内未就绪 → 自动回滚到本地网关"
    docker compose -f "$MAIN" -f "$SW" logs --tail=40 openclaw 2>&1 | tail -20
    ( cd "$REPO" && docker compose -f "$MAIN" -f "$SW" down ) 2>&1 | tail -2
    restore_baseurl
    systemctl --user start "$UNIT"
    sleep 8
    curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && log "回滚完成：本地网关已恢复" || log "严重：回滚后 healthz 仍不通，需人工看 journalctl --user -u $UNIT"
    return 1
  fi
  printf '%s\n' "$(cat "$REPO/docker-image/.built-version" 2>/dev/null || true)" > "$REPO/docker-image/.deployed-version"
  systemctl --user disable "$UNIT" 2>/dev/null
  log "已 disable $UNIT（开机不再抢 $PORT；重新启用: systemctl --user enable --now $UNIT）"
  docker ps --filter publish=$PORT --format 'container {{.Names}} {{.Image}} {{.Status}}'
  log "完成。回滚: bash scripts/docker-switch-gateway.sh back"
}

back(){
  log "停容器"; ( cd "$REPO" && docker compose -f "$MAIN" -f "$SW" down ) 2>&1 | tail -3
  rewrite_baseurl "http://127.0.0.1:3110/v1"
  log "启本地 $UNIT"; systemctl --user start "$UNIT"
  sleep 5; curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && log "本地网关健康" || log "警告：healthz 不通，journalctl --user -u $UNIT -n 60"
}

case "${1:-check}" in
  check) check;; up) up;; back) back;; *) echo "用法: $0 check|up|back";; esac
