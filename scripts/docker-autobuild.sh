#!/usr/bin/env bash
# ============================================================
# 每日自动构建本地 Docker 镜像（docs/DOCKER_GUIDE.md 方式 A）
#
# 只在有新版本时才重建。源码模式（BUILD_MODE=source）的同步顺序：
#   步骤1  先同步上游汉化仓库（ZH_REMOTE）的最新 -zh 标签，以其版本为准；
#   步骤2  再由该中文版本倒推 openclaw 源码标签（剔掉 -zh.N 后缀）并检出。
#         例：v2026.11.3-zh.1 → openclaw 源码 v2026.11.3
# npm 模式仍按 npm dist-tag 判断。
#
# 可覆盖项：
#   NPM_REGISTRY          npm registry（默认 https://registry.npmjs.org）
#   DIST_TAG              发行通道：latest（默认）或 nightly
#   OPENCLAW_ZH_IMAGE_DIR 镜像 tar 输出目录（默认 <repo>/docker-image）
#   NPM_MIRROR            给镜像内 npm install 换源（默认空＝用官方 registry）
#   APT_MIRROR            给镜像内 apt 换源，如 http://mirrors.tuna.tsinghua.edu.cn
#   SKIP_SMOKE=1          跳过 smoke 验证（本机没有 node 时会自动跳过）
#   KEEP_IMAGES           保留最近几个 tar（默认 3，0 表示不清理）
#   BUILD_MODE            npm（默认，从 npm 包构建）或 source（从 openclaw/ 源码构建，Node 26）
#   ZH_REMOTE             汉化上游 remote 名（默认 upstream）
#   OPENCLAW_REMOTE       openclaw 源码 remote 名（默认 origin）
#   ZH_CHECKOUT=0         只读中文标签、不动汉化工作区（默认 1＝检出该标签）
#   DRY_RUN=1             只解析版本并打印将构建什么，不动 git、不构建
# ============================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="@qingchencloud/openclaw-zh"
REGISTRY="${NPM_REGISTRY:-https://registry.npmjs.org}"
DIST_TAG="${DIST_TAG:-latest}"
PKG_ENC="$(printf '%s' "$PKG" | sed 's#/#%2F#')"
OUT_DIR="${OPENCLAW_ZH_IMAGE_DIR:-$REPO_ROOT/docker-image}"
CTX_DIR="$REPO_ROOT/docker-context"
STATE_FILE="$OUT_DIR/.built-version"
STATE_BUILT_DATE="$OUT_DIR/.built-date"
DEPLOY_SCRIPT="$REPO_ROOT/scripts/docker-deploy-compose.sh"
KEEP_IMAGES="${KEEP_IMAGES:-3}"
NPM_MIRROR="${NPM_MIRROR:-}"
APT_MIRROR="${APT_MIRROR:-}"
ZH_REMOTE="${ZH_REMOTE:-upstream}"
OPENCLAW_REMOTE="${OPENCLAW_REMOTE:-origin}"
ZH_CHECKOUT="${ZH_CHECKOUT:-1}"
DRY_RUN="${DRY_RUN:-0}"
ZH_TAG_RE='^v[0-9]+\.[0-9]+\.[0-9]+-zh\.[0-9]+$'
SRC_CLONE="$REPO_ROOT/openclaw"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }

# 06:00 到 GitHub 的 TLS 通道不稳（12-16 curl 56 GnuTLS recv error、12-17/12-18
# handshake failed / unexpected disconnect while reading sideband packet），而
# `fetch --tags --force` 要把上游全部标签和缺失对象一次传完，传输量最大、最容易
# 中途断，断一次就留一个孤儿 tmp_pack（12-18 已堆到 30 个 30G）。改成：需要的标签
# 按 refspec 精确 fetch + 最多 GIT_FETCH_RETRIES 次重试（HTTP/1.1，避开 HTTP/2 分帧
# 在代理链路上被截的问题）。撤销：恢复 docker-autobuild.sh.bak-20261218。
GIT_FETCH_RETRIES="${GIT_FETCH_RETRIES:-3}"
git_fetch_retry() {
  local attempt=1 out
  while :; do
    if out="$(git "$@" 2>&1)"; then
      printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | while IFS= read -r l; do log "$l"; done
      return 0
    fi
    log "git fetch 第 $attempt/$GIT_FETCH_RETRIES 次失败：$(printf '%s' "$out" | tr '\n' ' ' | tail -c 300)"
    [ "$attempt" -ge "$GIT_FETCH_RETRIES" ] && return 1
    attempt=$((attempt + 1))
    sleep $((attempt * 40))
  done
}

latest_version() {
  curl -fsSL --connect-timeout 20 "$REGISTRY/-/package/$PKG_ENC/dist-tags" |
    tr ',' '\n' | grep -o "\"$DIST_TAG\":\"[^\"]*\"" | head -1 | cut -d'"' -f4
}

download_tarball() {
  local version="$1" dest="$2" meta tarball integrity attempt ok=0
  meta="$(curl -fsSL --connect-timeout 20 "$REGISTRY/$PKG_ENC/$version")"
  tarball="$(printf '%s' "$meta" | tr ',' '\n' | grep -o '"tarball":"[^"]*"' | cut -d'"' -f4)"
  integrity="$(printf '%s' "$meta" | tr ',' '\n' | grep -o '"integrity":"[^"]*"' | cut -d'"' -f4)"
  [ -n "$tarball" ] || { log "拿不到 tarball 地址"; return 1; }

  # 上下文里已有完整性正确的包就不再重复下载（官方 registry 限速时很重要）
  if [ -s "$dest" ] && verify_integrity "$dest" "$integrity"; then
    log "运行时包已存在且校验通过：$(basename "$dest")"
    return 0
  fi
  rm -f "$dest"

  for attempt in 1 2 3 4 5 6 7 8; do
    # registry 可能限速，用断点续传补齐
    curl -fSL -C - --connect-timeout 20 -o "$dest" "$tarball" 2>/dev/null || true
    if verify_integrity "$dest" "$integrity"; then ok=1; break; fi
    log "tarball 校验未通过或下载不完整，续传 ($attempt/8)"
    sleep 5
  done
  [ "$ok" = 1 ] || { log "tarball 下载失败：$tarball"; return 1; }
}

verify_integrity() {
  local file="$1" integrity="$2"
  if [ ! -f "$file" ] || [ ! -s "$file" ]; then return 1; fi
  if ! command -v python3 >/dev/null 2>&1; then
    log "警告：缺少 python3，跳过完整性校验"
    return 0
  fi
  if [ -z "$integrity" ]; then return 0; fi
  python3 - "$file" "$integrity" <<'PY'
import base64, hashlib, sys

path, integrity = sys.argv[1], sys.argv[2]
algo, _, want = integrity.partition("-")
data = open(path, "rb").read()
got = base64.b64encode(getattr(hashlib, algo)(data).digest()).decode()
sys.exit(0 if got == want else 1)
PY
}

prune_old_archives() {
  [ "$KEEP_IMAGES" -gt 0 ] 2>/dev/null || return 0
  local -a files
  mapfile -t files < <(ls -1t "$OUT_DIR"/openclaw-zh-*.tar.gz 2>/dev/null || true)
  [ "${#files[@]}" -gt "$KEEP_IMAGES" ] || return 0
  local stale
  for stale in "${files[@]:$KEEP_IMAGES}"; do
    log "清理旧镜像包：$(basename "$stale")"
    rm -f "$stale"
  done
}

# ------------------------------------------------------------------
# 源码模式：对齐 openclaw/ 源码到目标版本 → 重新生成渠道元数据 → 应用汉化
# → 调用 scripts/docker-build-from-source.sh（Node 26 源码构建）
# 说明：元数据必须在 apply 之前重新生成，否则 apply 内的旧逻辑会把
#       渠道默认配置回退成英文。
# ------------------------------------------------------------------
# ------------------------------------------------------------------
# 步骤1：同步上游中文版本。取汉化上游（ZH_REMOTE）最新的 *-zh.* 标签，
# 默认把汉化工作区检出到该标签（ZH_CHECKOUT=0 则只取标签不动工作区）。
# 结果写进全局 ZH_TAG / ZH_VERSION。
# 注意：本文件内所有逻辑都在函数里，只有末尾一行 main 调用，因此函数
#       定义在 checkout 改写本文件前已全部解析完毕，不会被截断执行。
# ------------------------------------------------------------------
latest_zh_tag() {
  git -C "$REPO_ROOT" for-each-ref --format='%(refname:short)' 'refs/tags/*-zh*';
}

sync_zh_repo() {
  git -C "$REPO_ROOT" remote get-url "$ZH_REMOTE" >/dev/null 2>&1 || {
    log "步骤1失败：本仓库没有 remote '$ZH_REMOTE'（汉化上游）；现有：$(git -C "$REPO_ROOT" remote | tr '\n' ' ')"
    return 1
  }
  log "步骤1 拉取汉化上游标签：$ZH_REMOTE"
  git_fetch_retry -C "$REPO_ROOT" -c http.version=HTTP/1.1 fetch --tags --force "$ZH_REMOTE" || { log "步骤1失败：$ZH_REMOTE fetch 失败（网络/代理？）"; return 1; }

  ZH_TAG="$(latest_zh_tag | grep -E "$ZH_TAG_RE" | sort -uV | tail -1 || true)"
  [ -n "${ZH_TAG:-}" ] || { log "步骤1失败：$ZH_REMOTE 上没有任何符合 $ZH_TAG_RE 的标签"; return 1; }
  ZH_VERSION="${ZH_TAG#v}"
  log "步骤1 版本本体（一致判断统一用它）：$(base_version "${ZH_TAG#v}")"
  log "步骤1 最新中文版本：$ZH_TAG（上一个：$(latest_zh_tag | grep -E "$ZH_TAG_RE" | sort -uV | tail -2 | head -1 || echo 无)）"

  if [ "$DRY_RUN" = "1" ] || [ "$ZH_CHECKOUT" != "1" ]; then
    log "步骤1 按配置不检出工作区（DRY_RUN=$DRY_RUN ZH_CHECKOUT=$ZH_CHECKOUT）"
    return 0
  fi
  if [ -n "$(git -C "$REPO_ROOT" status --porcelain --untracked-files=no)" ]; then
    log "步骤1 汉化工作区有未提交改动：保留现状，仅用标签 $ZH_TAG 决定源码版本（先提交或 stash 才会同步工作区）"
    return 0
  fi
  if [ "$(git -C "$REPO_ROOT" describe --tags --exact-match HEAD 2>/dev/null || true)" = "$ZH_TAG" ]; then
    log "步骤1 汉化工作区已在 $ZH_TAG"
    return 0
  fi
  branch="$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD)"
  if git -C "$REPO_ROOT" merge-base --is-ancestor "$ZH_TAG" HEAD; then
    log "步骤1 当前分支 $branch 已包含 $ZH_TAG，无需同步"
    return 0
  fi
  # 不能直接 checkout 标签：那样会进入 detached HEAD，丢掉本仓自有提交。
  # 先干跑合并，干净才合并进当前分支；有冲突就只报告，不改动工作区。
  conflicts="$(git -C "$REPO_ROOT" merge-tree --name-only "$branch" "$ZH_TAG" 2>/dev/null | sed -n '2,$p' || true)"
  if [ -n "$conflicts" ]; then
    log "步骤1 跳过工作区同步：合并 $ZH_TAG 到 $branch 会冲突于 $(printf '%s' "$conflicts" | tr '\n' ' ')（领先 $(git -C "$REPO_ROOT" rev-list --count "$ZH_TAG"..HEAD) / 落后 $(git -C "$REPO_ROOT" rev-list --count HEAD.."$ZH_TAG") 提交）。已仅用该标签确定源码版本。"
    return 0
  fi
  log "步骤1 合并汉化标签 $ZH_TAG 进分支 $branch（领先 $(git -C "$REPO_ROOT" rev-list --count "$ZH_TAG"..HEAD) 落后 $(git -C "$REPO_ROOT" rev-list --count HEAD.."$ZH_TAG")）"
  git -C "$REPO_ROOT" merge --no-edit -q "$ZH_TAG" || { log "步骤1失败：合并 $ZH_TAG 失败，工作区未变"; return 1; }
  log "步骤1 汉化工作区已同步到 $(git -C "$REPO_ROOT" describe --tags)"
}

# 步骤2：由中文版本倒推 openclaw 源码标签，并确认它存在。
# 版本一致判断统一取「版本本体」：v2026.12.16-zh.1 / 2026.12.16-zh.1 / 2026.12.16
# 一律归一为 2026.12.16（剥 v 前缀、-zh.N 后缀、+ 构建元数据）。2026-12-20 决定。
base_version() {
  local v="${1#v}"
  v="${v%%-zh*}"
  printf '%s' "${v%%+*}"
}

# 源码版本身份 = 版本本体，不带 v 前缀（2026-12-20 决定）：
#   v2026.12.16-zh.1 / 2026.12.16-zh.1 / 2026.12.16  ⇒  源码版本 2026.12.16
# 上游 git 标签名历史上带 v 前缀（现查 github.com/openclaw/openclaw：只有
# refs/tags/v2026.12.16，没有裸 refs/tags/2026.12.16 ⇒ package.json 里 version 才是
# 2026.12.16），所以先按裸本体找标签，找不到才退回 v+本体，避免把不存在的
# refspec 喂给 fetch。
openclaw_tag_of() {
  local base="$1" cand
  for cand in "$base" "v$base"; do
    [ -n "$(git -C "${SRC_CLONE:-.}" ls-remote --tags "$OPENCLAW_REMOTE" "refs/tags/$cand" 2>/dev/null)" ] && { printf '%s\n' "$cand"; return 0; }
  done
  return 1
}

# 本体相同的任意归档都算已构建：openclaw-zh-<base>.tar.gz 或 openclaw-zh-<base>-zh.N.tar.gz
archive_for() {
  local base="$1" f
  for f in "$OUT_DIR/openclaw-zh-$base.tar.gz" "$OUT_DIR"/openclaw-zh-"$base"-zh.*.tar.gz; do
    [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

sync_openclaw_src() {
  local zhv="$1" tag base
  [ -d "$SRC_CLONE/.git" ] || { log "步骤2失败：$SRC_CLONE 不是 git 仓库"; return 1; }
  base="$(base_version "$zhv")"
  OPENCLAW_VERSION="$base"
  tag="$(openclaw_tag_of "$base")" || {
    log "步骤2失败：$OPENCLAW_REMOTE 上没有源码版本 $base 的标签（该版本含：$(git -C "$SRC_CLONE" ls-remote --tags "$OPENCLAW_REMOTE" "refs/tags/*$base*" 2>/dev/null | awk -F'\t' '{print $2}' | tr '\n' ' ')）"
    return 1
  }
  OPENCLAW_TAG="$tag"
  log "步骤2 中文版本 $zhv → 对应 openclaw 源码版本 $base（git 标签 $tag）"
  if ! git -C "$SRC_CLONE" rev-parse -q --verify "refs/tags/$tag^{commit}" >/dev/null; then
    # 只缺这一个标签 ⇒ 按 refspec 精确取，别把上游全部标签/对象重传一遍。
    # 必须带 --depth=1：$SRC_CLONE 本就是 shallow 仓库，实测非浅取会把「本地落后量」
    # 整段历史当大 pack 传（12-14 起连败 7 天，全部 curl 56 GnuTLS recv error /
    # fetch-pack unexpected disconnect），而 --depth=1 单标签实测 209 MB / 35 分钟一次成功。
    log "步骤2 精确 fetch $OPENCLAW_REMOTE 标签 $tag（浅取 depth=1）"
    git_fetch_retry -C "$SRC_CLONE" -c http.version=HTTP/1.1 fetch --depth=1 --no-tags --force "$OPENCLAW_REMOTE" "refs/tags/$tag:refs/tags/$tag" || {
      log "步骤2 精确 fetch 失败，回退到浅取整仓标签 fetch（仍限 depth=1）"
      git_fetch_retry -C "$SRC_CLONE" -c http.version=HTTP/1.1 fetch --depth=1 --tags --force "$OPENCLAW_REMOTE" || { log "步骤2失败：fetch 失败（$tag 未取到）"; return 1; }
    }
  fi
  git -C "$SRC_CLONE" rev-parse -q --verify "refs/tags/$tag^{commit}" >/dev/null || {
    log "步骤2失败：openclaw 源码里没有标签 $tag（最近可用：$(git -C "$SRC_CLONE" tag --list 'v2026.11*' | sort -uV | tail -4 | tr '\n' ' ')）"
    return 1
  }
  [ "$DRY_RUN" = "1" ] && { log "步骤2 [DRY-RUN] 将检出 $tag（工作区改动会被 reset 覆盖）"; return 0; }
  # 工作区里是上一轮 apply 过的汉化补丁，重新同步必须先丢掉
  dirty=$(git -C "$SRC_CLONE" status --porcelain --untracked-files=no | wc -l)
  [ "$dirty" -gt 0 ] && log "步骤2 源码工作区有 $dirty 个已改文件（上次汉化残留），checkout 会覆盖"
  git -C "$SRC_CLONE" checkout -f -q "$tag" || { log "步骤2失败：检出 $tag 失败"; return 1; }
  log "步骤2 源码已对齐 $(git -C "$SRC_CLONE" describe --tags)"
  coverage_gate "$tag" && sync_src_deps
}

# 依赖同步：源码标签换了，node_modules 就是上一版的（2026.11.3 新增
# @openclaw/proc-safe 时元数据生成直接 MODULE_NOT_FOUND）。
# 按 lockfile 哈判是否需要重装，Node 26 不带 pnpm/corepack，
# 所以用 npx 拉 openclaw/package.json 里声明的 packageManager 版本。
sync_src_deps() {
  local lock="$SRC_CLONE/pnpm-lock.yaml" marker="$SRC_CLONE/.deps-lock-sha" want have pm
  [ -f "$lock" ] || { log "依赖同步跳过：没有 pnpm-lock.yaml"; return 0; }
  want="$(sha256sum "$lock" | cut -c1-32)"
  have="$(cat "$marker" 2>/dev/null || echo '')"
  if [ "$want" = "$have" ]; then log "依赖同步：lockfile 未变，跳过"; return 0; fi
  pm="$(node -p "require('$SRC_CLONE/package.json').packageManager.split('+')[0]" 2>/dev/null || echo pnpm@12.15.0)"
  [ "$DRY_RUN" = "1" ] && { log "依赖同步 [DRY-RUN] 将执行 $pm install --frozen-lockfile"; return 0; }
  log "依赖同步：lockfile 已变，执行 npx -y $pm install --frozen-lockfile"
  ( cd "$SRC_CLONE" && npx -y "$pm" install --frozen-lockfile ) > "$OUT_DIR/deps-install.log" 2>&1 || {
    log "依赖同步失败（详见 $OUT_DIR/deps-install.log）"; return 1
  }
  printf '%s\n' "$want" > "$marker"
  log "依赖同步完成"
}

# 汉化覆盖率闸门：汉化层比源码旧时，源码新增/改写的文案不会命中翻译规则，
# 结果是部分界面回到英文（功能不受影响）。这里量化覆盖率：
#   >= MIN_COVERAGE% → 顺势构建，并在日志里报出缺口；
#   <  MIN_COVERAGE% → 停手，避免出一个几乎没汉化的镜像。
coverage_gate() {
  local tag="$1"
  [ "${COVERAGE_GATE:-1}" = "1" ] || { log "覆盖率闸门已关闭（COVERAGE_GATE=0）"; return 0; }
  local line ok stale pct
  line="$(node "$REPO_ROOT/scripts/validate-translations.mjs" --upstream "$SRC_CLONE" 2>/dev/null | grep -E '匹配: ' | tail -1 || true)"
  if [ -z "$line" ]; then
    log "覆盖率检查不可用（校验脚本无输出），不阻断构建"
    return 0
  fi
  ok="$(printf '%s' "$line" | grep -oE '匹配: [0-9]+' | grep -oE '[0-9]+')"
  stale="$(printf '%s' "$line" | grep -oE '失效: [0-9]+' | grep -oE '[0-9]+')"
  pct="$(awk -v o="${ok:-0}" -v s="${stale:-0}" 'BEGIN{t=o+s; printf (t?o*100/t:0), t}' 2>/dev/null || true)"
  log "汉化覆盖率：$ok/$(( ${ok:-0} + ${stale:-0} )) = ${pct:-0}%（源码 $tag，汉化层 $ZH_VERSION）"
  [ "${stale:-0}" -gt 0 ] && log "缺口：$stale 条翻译规则在 $tag 源码里已失效，对应界面会回落英文"
  awk -v p="${pct:-0}" -v m="${MIN_COVERAGE:-85}" 'BEGIN{exit !(p<m)}' && {
    log "覆盖率 ${pct}% 低于阈值 ${MIN_COVERAGE:-85}%：汉化层落后源码太多，停止构建（等上游发布对齐的 -zh 标签，或 MIN_COVERAGE=0 强制）"
    return 1
  }
  log "覆盖率达标，继续构建（汉化未完全对齐源码，属预期顺势支持）"
  return 0
}

# 构建成功后的记账 + 首次立即部署（规则：新镜像构建成功当场就 up -d，
# 以后由 openclaw-zh-deploy.timer 在次日 06:00 重启部署）
mark_built_and_deploy() {
  local version="$1"
  printf '%s\n' "$version" > "$STATE_FILE"
  date +%F > "$STATE_BUILT_DATE"
  if [ "${DEPLOY_ON_BUILD:-1}" != "1" ]; then
    log "已记录构建版本 $version（DEPLOY_ON_BUILD=0，不自动部署）"
    return 0
  fi
  [ -x "$DEPLOY_SCRIPT" ] || { log "缺可执行部署脚本 $DEPLOY_SCRIPT，跳过部署"; return 0; }
  log "构建成功，立即部署 docker compose"
  bash "$DEPLOY_SCRIPT" --first || log "警告：首次部署未完成（详见 $OUT_DIR/deploy.log），次日 06:00 timer 会重试"
}

build_from_source() {
  local version="$1" tag="$OPENCLAW_TAG"
  log "重新生成 bundled channel config 元数据"
  # 2026-12-23：改用上游自己的跑法（package.json 的 config:channels:gen）。
  # 裸 `node --import tsx`（npm tsx 包）会把整条 .ts 链按 CJS require 加载，
  # v2026.12.16 起新增依赖 agentprofiles@0.2.0 是 ESM-only（exports 只有
  # import 条件），直接 ERR_PACKAGE_PATH_NOT_EXPORTED（12-21/22 连续失败）。
  # 上游 scripts/tsx.mjs 注册 ESM 加载器，实测可正常生成。
  ( cd "$REPO_ROOT/openclaw" && node --import ./scripts/tsx.mjs scripts/generate-bundled-channel-config-metadata.ts --write ) \
    || { log "元数据生成失败"; return 1; }

  log "应用汉化补丁"
  ( cd "$REPO_ROOT" && node cli/index.mjs apply ) || { log "汉化应用失败"; return 1; }

  # 版本一致性补丁（节点↔网关按版本本体比较，忽略 -zh.N 后缀）。
  # 必须打在汉化 apply 之后、构建之前：烘进镜像层，容器重建后不会丢，
  # 不再依赖容器可写层里的 dist 改动。
  COHESION_PATCH="${COHESION_PATCH:-$HOME/.openclaw/tools/openclaw-zh-version-cohesion/patch-version-cohesion.mjs}"
  if [ -f "$COHESION_PATCH" ]; then
    log "应用版本一致性补丁"
    node "$COHESION_PATCH" apply "$REPO_ROOT/openclaw" || { log "版本一致性补丁失败"; return 1; }
  else
    log "警告：缺少 $COHESION_PATCH，镜像将不带版本一致性补丁"
  fi

  log "源码构建镜像"
  VERSION="$version" OUT_DIR="$OUT_DIR" \
    bash "$REPO_ROOT/scripts/docker-build-from-source.sh" || return 1

  mark_built_and_deploy "$version"
  log "完成（源码模式）：$version"
}

# ------------------------------------------------------------------
# 源码模式主流程：先中文版本，再对应源码版本
# ------------------------------------------------------------------
source_flow() {
  local current
  sync_zh_repo || return 1
  sync_openclaw_src "$ZH_VERSION" || return 1

  mkdir -p "$OUT_DIR" "$CTX_DIR"
  current="$(cat "$STATE_FILE" 2>/dev/null || echo '')"
  WANT_BASE="$(base_version "$ZH_VERSION")"
  if [ "$(base_version "$current")" = "$WANT_BASE" ] && archive_for "$WANT_BASE" >/dev/null; then
    log "上游无更新（版本本体 $WANT_BASE 已构建，state=${current:-无}），跳过"
    return 0
  fi
  if [ "$DRY_RUN" = "1" ]; then
    log "[DRY-RUN] 将构建 openclaw-zh:$ZH_VERSION（源码 $OPENCLAW_TAG，当前已构建=${current:-无}）"
    return 0
  fi
  log "检测到新版本 ${current:-无} -> $ZH_VERSION（本体 $(base_version "${current:-}") -> $WANT_BASE），开始源码构建"
  build_from_source "$ZH_VERSION" || return 1
  prune_old_archives
}

npm_flow() {
  local version current
  version="$(latest_version || true)"
  if [ -z "$version" ]; then
    log "查询 $PKG 的 $DIST_TAG 版本失败，跳过本次构建"
    return 1
  fi

  mkdir -p "$OUT_DIR" "$CTX_DIR"
  current="$(cat "$STATE_FILE" 2>/dev/null || echo '')"
  WANT_BASE="$(base_version "$version")"
  if [ "$(base_version "$current")" = "$WANT_BASE" ] && archive_for "$WANT_BASE" >/dev/null; then
    log "上游无更新（版本本体 $WANT_BASE 已构建，state=${current:-无}），跳过"
    return 0
  fi

  log "检测到新版本 $current -> $version（本体 $(base_version "$current") -> $WANT_BASE），开始构建"

  download_tarball "$version" "$CTX_DIR/openclaw-runtime.tgz"

  # 构建上下文只允许 tgz + Dockerfile + .dockerignore（见 .dockerignore）
  cp "$REPO_ROOT/Dockerfile" "$REPO_ROOT/.dockerignore" "$CTX_DIR/"
  if [ -n "$NPM_MIRROR$APT_MIRROR" ]; then
    # 只对上下文里的副本生效：镜像内换源，官方 registry / deb.debian.org 限速时用
    awk -v npm_reg="$NPM_MIRROR" -v apt_mir="$APT_MIRROR" '
      { print }
      /^FROM / {
        if (apt_mir != "")
          print "RUN sed -i \"s#http://deb.debian.org#" apt_mir "#g\" /etc/apt/sources.list.d/debian.sources"
        if (npm_reg != "")
          print "RUN npm config set registry " npm_reg
      }' "$REPO_ROOT/Dockerfile" > "$CTX_DIR/Dockerfile"
    [ -z "$APT_MIRROR" ] || log "镜像内 apt 源 -> $APT_MIRROR"
    [ -z "$NPM_MIRROR" ] || log "镜像内 npm registry -> $NPM_MIRROR"
  fi

  log "docker build openclaw-zh:$version"
  docker build -t "openclaw-zh:$version" -t "openclaw-zh:local" "$CTX_DIR"

  if [ "${SKIP_SMOKE:-0}" != "1" ] && ! command -v node >/dev/null 2>&1; then
    log "本机没有 node，smoke 脚本无法运行，跳过（构建后用 docker run 自行验证）"
    SKIP_SMOKE=1
  fi
  if [ "${SKIP_SMOKE:-0}" != "1" ] && [ -f "$REPO_ROOT/scripts/smoke-docker.sh" ]; then
    log "smoke 验证"
    bash "$REPO_ROOT/scripts/smoke-docker.sh" "openclaw-zh:$version" "$version"
  fi

  log "导出镜像到 docker-image/openclaw-zh-$version.tar.gz"
  docker save "openclaw-zh:$version" | gzip > "$OUT_DIR/openclaw-zh-$version.tar.gz"

  mark_built_and_deploy "$version"
  prune_old_archives
  log "完成：$version（$(du -h "$OUT_DIR/openclaw-zh-$version.tar.gz" | cut -f1)）"
}

main() {
  if [ "${BUILD_MODE:-npm}" = "source" ]; then
    source_flow
  else
    npm_flow
  fi
}

main "$@"
