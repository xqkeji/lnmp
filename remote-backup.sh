#!/usr/bin/env bash
# ============================================================================
# remote-backup.sh - 数据库 + 上传目录备份的异地推送（rclone + crypt 加密）
#
# 定位：db.sh / upload-backup.sh 只做本地备份，本脚本负责"加密 -> 校验 -> 传远端 -> 保留"。
# 不改动那两个脚本；全程非交互（除一次性 init 向导），可安全挂 cron。
# backup-push 会把本轮新产生的数据库归档与上传目录归档一并推送。
#
# 前置：
#   1. rclone 无需预装：优先用仓库 bin/rclone，否则找系统 PATH，都没有则按 config.ini
#      的固定版本从官网下载（SHA256SUMS 校验）到 bin/，cron 用绝对路径不受 PATH 影响；
#   2. 已用 rclone config 配好至少一个底层远端（SFTP/OSS/S3/WebDAV 等）；
#   3. 以 root 执行（与 db.sh 一致，要读 mongodb 凭据）。
#
# 用法：
#   sudo ./remote-backup.sh init                  一次性向导：选底层远端、生成 crypt、测试连通
#   sudo ./remote-backup.sh backup-push           数据库+上传目录本地备份 -> 加密上传 -> 校验 -> 保留
#   sudo ./remote-backup.sh push <file>           只推送一个已有的本地备份文件
#   sudo ./remote-backup.sh list                  列出远端备份（crypt 透明显示解密名）
#   sudo ./remote-backup.sh prune                 按保留策略清理远端与本地旧备份
#   sudo ./remote-backup.sh verify                校验配置、rclone 与 crypt 连通性
#   sudo ./remote-backup.sh restore <remote路径>  从远端取回数据库并导入（整库覆盖，谨慎）
#                                                上传目录归档请取回后用 upload-backup.sh restore
#
# 安全：
#   - crypt 密码随机生成并 rclone obscure，写进独立 rclone.conf（chmod 600）；
#   - 配置目录 /usr/local/lnmp/etc/remote-backup 不在 git 仓库内，凭据不入库；
#   - 文件名加密开启、目录名不加密（保留 YYYY-MM 目录便于人工核对/保留）。
# ============================================================================

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/lib" && pwd)/common.sh"
source "$LIB_DIR/config.sh"

readonly RB_CONF_DIR="/usr/local/lnmp/etc/remote-backup"   # 配置与凭据目录（运行期，非仓库）
readonly RB_CONF="$RB_CONF_DIR/remote-backup.conf"          # 本脚本配置（key=value）
readonly RCLONE_CONF="$RB_CONF_DIR/rclone.conf"             # rclone 配置（含 crypt 密码）
readonly CRYPT_REMOTE="backup-crypt"                        # crypt 包装层名称（固定）
readonly LOCAL_BACKUP_DIR="$BACKUP_DIR"                     # db.sh 的本地备份根目录
readonly RB_TMP="${TMPDIR:-/tmp}/lnmp-remote-backup"

# ---------- rclone 自举（免预装） -------------------------------------------
# 版本取 config.ini 的 rclone 项（可用环境变量 RCLONE_VERSION 覆盖），固定便于复现。
# 查找顺序：仓库 bin/rclone（绝对路径，规避 cron PATH）-> 系统 PATH -> 官网下载校验。
# 版本延迟到 require_rclone 才确定（此时 main 已 load_config）
RCLONE_VERSION="${RCLONE_VERSION:-}"
RCLONE_BIN=""

# 用函数转发，下面所有 rclone 调用无需改动；查系统二进制用 type -P（不受本函数影响）。
rclone() { "$RCLONE_BIN" "$@"; }

rclone_platform() {
  local os arch
  os="$(uname -s)"; arch="$(uname -m)"
  case "$os" in
    Linux*)   os=linux ;;
    Darwin*)  os=osx ;;
    MINGW*|MSYS*|CYGWIN*) os=windows ;;
    *)        os=linux ;;
  esac
  case "$arch" in
    x86_64|amd64)  arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    i?86)          arch=386 ;;
    armv7*)        arch=arm-v7 ;;
    armv6*)        arch=arm-v6 ;;
    arm*)          arch=arm ;;
    *)             arch=amd64 ;;
  esac
  printf '%s-%s' "$os" "$arch"
}

rclone_local_path() {
  local suffix=""
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) suffix=".exe" ;;
  esac
  printf '%s/bin/rclone%s' "$ROOT_DIR" "$suffix"
}

# 下载固定版本到 bin/：复用 common.sh 的 fetch（断点续传 + 归档校验），再对 SHA256SUMS 校验
rclone_bootstrap() {
  local plat zip dest tmp src want
  plat="$(rclone_platform)"
  zip="rclone-v${RCLONE_VERSION}-${plat}.zip"
  dest="$(rclone_local_path)"
  command -v unzip >/dev/null 2>&1 || die "解压 rclone 需要 unzip（apt install unzip / dnf install unzip）；或手动把 rclone 放到 $dest"
  tmp="$RB_TMP/rclone-bootstrap"
  rm -rf "$tmp"; mkdir -p "$tmp"
  step "未找到 rclone，自动下载 v${RCLONE_VERSION}（${plat}）到 $(dirname "$dest")/"
  fetch "https://downloads.rclone.org/v${RCLONE_VERSION}/SHA256SUMS" "$tmp/SHA256SUMS"
  fetch "https://downloads.rclone.org/v${RCLONE_VERSION}/$zip" "$tmp/$zip"
  want=$(awk -v z="$zip" '$2 == z { print $1; exit }' "$tmp/SHA256SUMS")
  [[ -n $want ]] || die "SHA256SUMS 中未找到 $zip，拒绝安装"
  verify_file "$tmp/$zip" "$want" || die "rclone 包 sha256 校验失败，拒绝安装"
  mkdir -p "$tmp/x"
  unzip -q -o "$tmp/$zip" -d "$tmp/x" || die "解压 rclone 失败"
  src="$(find "$tmp/x" -type f \( -name rclone -o -name rclone.exe \) | head -1)"
  [[ -n $src && -s $src ]] || die "解压包中未找到 rclone 可执行文件"
  mkdir -p "$(dirname "$dest")"
  cp "$src" "$dest" && chmod 0755 "$dest" || die "安装 rclone 到 $dest 失败"
  rm -rf "$tmp"
  info "rclone 已就绪：$dest（v${RCLONE_VERSION}，sha256 校验通过）"
}

usage() {
  cat <<'EOF'
用法：sudo ./remote-backup.sh <命令> [参数]

  init                       一次性向导：选底层远端、设置目录、生成 crypt、测试连通
  backup-push                数据库 + 上传目录本地备份 -> 加密上传 -> 校验 -> 保留（供 cron 调用）
  push <file>                只推送一个已有的本地备份文件
  list                       列出远端备份
  prune                      按保留策略清理远端与本地旧备份
  verify                     校验配置与连通性
  restore <remote路径>       从远端取回数据库并导入（整库覆盖，谨慎）
                             上传目录归档请用 upload-backup.sh restore 恢复

首次使用请先执行 init；除 init 外全部非交互，可安全用于定时任务。
EOF
  exit 1
}

# ---------- 环境检查 -------------------------------------------------------
require_root() {
  [[ $EUID -eq 0 ]] || die "请以 root 执行：sudo $0 $*"
}

require_rclone() {
  [[ -n $RCLONE_VERSION ]] || RCLONE_VERSION="${CFG_rclone:-1.76.0}"
  if [[ -z $RCLONE_BIN ]]; then
    local localbin
    localbin="$(rclone_local_path)"
    if [[ -x $localbin ]]; then
      RCLONE_BIN="$localbin"
    elif type -P rclone >/dev/null 2>&1; then
      RCLONE_BIN="$(type -P rclone)"
    else
      rclone_bootstrap
      RCLONE_BIN="$(rclone_local_path)"
    fi
  fi
  export RCLONE_CONFIG="$RCLONE_CONF"
}

require_conf() {
  [[ -r $RB_CONF ]] || die "尚未配置，请先执行：sudo $0 init"
  read_conf
  [[ -r $RCLONE_CONF ]] || die "rclone 配置缺失：$RCLONE_CONF，请重新执行 init"
}

# 读取本脚本配置（key=value，白名单键名，不 eval）
read_conf() {
  local line key value
  CONF=()
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%%#*}"
    [[ $line =~ ^[[:space:]]*$ ]] && continue
    [[ $line == *=* ]] || die "配置行不是 key=value 格式：$line"
    key="$(trim "${line%%=*}")"
    value="$(trim "${line#*=}")"
    [[ $key =~ ^[a-z_][a-z0-9_]*$ ]] || die "非法配置键名：$key"
    CONF["$key"]="$value"
  done < "$RB_CONF"
  : "${CONF[remote]:=$CRYPT_REMOTE}"
  : "${CONF[keep_days]:=90}"
  : "${CONF[keep_count]:=0}"
  : "${CONF[banner]:=lnmp-mongo}"
}

conf() { printf '%s' "${CONF[$1]:-}"; }

# 随机口令（openssl 优先，回退 /dev/urandom）
random_pass() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 32 | tr -d '\n'
  else
    tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 48
  fi
}

# ---------- 一次性向导 -----------------------------------------------------
do_init() {
  require_root
  require_rclone
  command -v openssl >/dev/null 2>&1 || warn "未找到 openssl，将用 /dev/urandom 生成口令"

  # 默认 rclone 配置里的底层远端列表（向导阶段用默认配置，之后复制到独立配置）
  local default_conf="${RCLONE_CONFIG_DIR:-$HOME/.config/rclone}/rclone.conf"
  [[ -r $default_conf ]] || die "未找到 rclone 默认配置：$default_conf，请先执行 rclone config 添加底层远端"
  step "已有远端："
  rclone --config "$default_conf" listremotes 2>/dev/null | sed 's/^/    /'
  echo

  local base_remote=""
  read -rp "请输入底层远端名称（上面列表之一，含或不含冒号均可）: " base_remote
  base_remote="${base_remote%:}"
  [[ -n $base_remote ]] || die "底层远端名称不能为空"
  rclone --config "$default_conf" listremotes 2>/dev/null | tr -d ':' | grep -qx "$base_remote" \
    || die "远端 '$base_remote' 不在列表中，请先 rclone config 配置"

  local base_path=""
  read -rp "远端备份目录（相对该远端的路径，直接回车用 backups/lnmp）: " base_path
  base_path="${base_path:-backups/lnmp}"
  base_path="${base_path#/}"

  local keep_days keep_count banner
  read -rp "远端保留天数（默认 90）: " keep_days
  keep_days="${keep_days:-90}"
  [[ $keep_days =~ ^[0-9]+$ ]] || die "保留天数必须为数字"
  read -rp "额外保留最近几个备份，0 表示仅按天数（默认 0）: " keep_count
  keep_count="${keep_count:-0}"
  [[ $keep_count =~ ^[0-9]+$ ]] || die "保留个数必须为数字"
  read -rp "远端文件的可读标记前缀（默认 lnmp-mongo）: " banner
  banner="${banner:-lnmp-mongo}"

  # 生成 crypt 口令（内容口令 + 文件名口令）
  local p1 p2 o1 o2
  p1="$(random_pass)"; p2="$(random_pass)"
  o1="$(rclone obscure "$p1")"; o2="$(rclone obscure "$p2")"
  unset p1 p2

  # 独立配置目录：复制默认配置（含底层远端），再追加 crypt 段
  install -d -m 0700 "$RB_CONF_DIR"
  install -m 0600 "$default_conf" "$RCLONE_CONF"
  cat >> "$RCLONE_CONF" <<EOF

[$CRYPT_REMOTE]
type = crypt
remote = ${base_remote}:${base_path}
filename_encryption = standard
directory_name_encryption = false
password = ${o1}
password2 = ${o2}
EOF
  unset o1 o2
  chmod 600 "$RCLONE_CONF"

  cat > "$RB_CONF" <<EOF
# remote-backup.sh 配置（由 init 生成，请勿手工改 crypt 相关项）
base_remote=${base_remote}
base_path=${base_path}
remote=${CRYPT_REMOTE}
keep_days=${keep_days}
keep_count=${keep_count}
banner=${banner}
EOF
  chmod 600 "$RB_CONF"

  export RCLONE_CONFIG="$RCLONE_CONF"
  step "测试 crypt 远端连通：${CRYPT_REMOTE}:"
  rclone mkdir "${CRYPT_REMOTE}:" || die "crypt 远端不可写，请检查底层远端配置与权限"
  rclone lsjson "${CRYPT_REMOTE}:" >/dev/null 2>&1 || die "crypt 远端不可读，请检查配置"

  info "初始化完成。"
  info "  配置：$RB_CONF（权限 600）"
  info "  rclone 配置：$RCLONE_CONF（权限 600，含 crypt 密码）"
  info "  底层远端：${base_remote}:${base_path}"
  info "  远端保留：${keep_days} 天，额外保留最近 ${keep_count} 个"
  info "注意：crypt 密码仅存于本机 $RCLONE_CONF，丢失将无法解密远端备份，请另行备份该文件。"
}

# ---------- 本地备份 -------------------------------------------------------
# 生成本轮数据库 + 上传目录归档，把本轮新增文件路径（每行一个）写入 $1。
# 用"备份前清单 vs 备份后清单"识别本轮产物，避免按 mtime 误判跨批次文件。
local_backup() {
  local outfile="$1"
  mkdir -p "$RB_TMP"
  local before="$RB_TMP/.before-$$" after="$RB_TMP/.after-$$"
  # -o 两侧分组后再接 -print，否则只打印最后一类
  find "$LOCAL_BACKUP_DIR" -type f \( -name '*-mongo.archive.gz' -o -name '*-upload-*.tar.gz' \) \
    -print 2>/dev/null | sort > "$before"

  step "调用 db.sh 生成本地数据库备份"
  "$ROOT_DIR/db.sh" backup || die "db.sh backup 失败，未执行上传"

  if [[ -x "$ROOT_DIR/upload-backup.sh" ]]; then
    step "调用 upload-backup.sh 生成本地上传目录备份"
    "$ROOT_DIR/upload-backup.sh" backup \
      || warn "upload-backup.sh 失败，仍继续推送已生成的数据库备份"
  else
    warn "未找到 upload-backup.sh，跳过上传目录备份"
  fi

  find "$LOCAL_BACKUP_DIR" -type f \( -name '*-mongo.archive.gz' -o -name '*-upload-*.tar.gz' \) \
    -print 2>/dev/null | sort > "$after"

  comm -13 "$before" "$after" > "$outfile"
  rm -f "$before" "$after"
}

# ---------- 推送 -----------------------------------------------------------
push_file() {
  local src="${1:-}"
  [[ -n $src && -s $src ]] || die "找不到备份文件（或为空）：$src"
  local bn ym
  bn="$(basename "$src")"
  ym="$(date +%Y-%m)"   # 按上传当月归档；如需按备份文件日期，可改从文件名解析

  # 远端可读名：标记前缀_原文件名（crypt 会再加密，远端实际不可见）
  local remote_name="$(conf banner)_${bn}"
  step "加密上传 -> ${CRYPT_REMOTE}:${ym}/${remote_name}"
  rclone copyto "$src" "${CRYPT_REMOTE}:${ym}/${remote_name}" \
    --create-empty-src-dirs || die "上传失败"

  # 校验：先比大小，再（可选）下载回来比 sha256
  local rsize lsize
  lsize=$(stat -c %s "$src" 2>/dev/null || echo 0)
  rsize=$(rclone size "${CRYPT_REMOTE}:${ym}/${remote_name}" --json 2>/dev/null \
          | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p')
  [[ -n $rsize && $rsize -gt 0 && $rsize -eq $lsize ]] \
    || die "上传校验失败：本地 $lsize 字节，远端 ${rsize:-未知} 字节"

  local lhash rhash
  lhash=$(sha256sum "$src" | cut -d' ' -f1)
  rhash=$(rclone cat "${CRYPT_REMOTE}:${ym}/${remote_name}" 2>/dev/null | sha256sum | cut -d' ' -f1)
  [[ $lhash == "$rhash" ]] || die "上传校验失败：sha256 不一致（本地 $lhash / 远端 $rhash）"

  info "推送完成：$remote_name（$lsize 字节，sha256 一致）"
  info "远端路径：${CRYPT_REMOTE}:${ym}/${remote_name}"
}

do_backup_push() {
  require_root; require_conf; require_rclone
  local list="$RB_TMP/.batch-$$"
  mkdir -p "$RB_TMP"
  local_backup "$list"
  local -a files=()
  mapfile -t files < "$list"
  rm -f "$list"
  [[ ${#files[@]} -gt 0 ]] || die "本轮未产生任何备份文件，未执行上传"
  step "本轮待推送 ${#files[@]} 个文件（数据库 + 上传目录）"
  local f
  for f in "${files[@]}"; do
    push_file "$f"
  done
  do_prune
  info "异地备份流程全部完成（本轮推送 ${#files[@]} 个文件）。"
}

do_push() {
  require_conf; require_rclone
  push_file "${1:-}"
}

# ---------- 列表 -----------------------------------------------------------
do_list() {
  require_conf; require_rclone
  step "远端备份列表（${CRYPT_REMOTE}:）"
  rclone ls "${CRYPT_REMOTE}:" || die "读取远端列表失败"
}

# ---------- 保留策略 -------------------------------------------------------
do_prune() {
  require_conf; require_rclone
  local days count
  days="$(conf keep_days)"; count="$(conf keep_count)"

  step "清理远端超过 ${days} 天的备份"
  rclone delete "${CRYPT_REMOTE}:" --min-age "${days}d" || warn "远端清理失败，请检查权限"

  if [[ ${count:-0} -gt 0 ]]; then
    step "额外保留最近 ${count} 个，删除更早的"
    local files=()
    mapfile -t files < <(rclone lsf "${CRYPT_REMOTE}:" -R --files-only 2>/dev/null | sort -r)
    if [[ ${#files[@]} -gt $count ]]; then
      local victim
      for victim in "${files[@]:$count}"; do
        rclone deletefile "${CRYPT_REMOTE}:${victim}" || warn "删除失败：$victim"
      done
    fi
  fi

  step "清理本地超过 ${days} 天的备份"
  find "$LOCAL_BACKUP_DIR" -type f \( -name '*-mongo.archive.gz' -o -name '*-upload-*.tar.gz' \) \
    -mtime "+${days}" -print -delete 2>/dev/null | sed 's/^/    删除 /'
  info "保留策略执行完毕。"
}

# ---------- 连通性校验 -----------------------------------------------------
do_verify() {
  require_root; require_conf; require_rclone
  step "校验 crypt 远端：${CRYPT_REMOTE}:"
  rclone mkdir "${CRYPT_REMOTE}:" || die "远端不可写"
  local j
  j=$(rclone about "${CRYPT_REMOTE}:" --json 2>/dev/null) \
    || warn "后端不支持 about（不影响备份），改用 lsjson 探测"
  if [[ -n $j ]]; then info "远端信息：$j"; fi
  info "校验通过：rclone 可用、配置可读、crypt 远端可访问。"
}

# ---------- 恢复 -----------------------------------------------------------
do_restore() {
  require_root; require_conf; require_rclone
  local rel="${1:-}"
  [[ -n $rel ]] || usage
  install -d -m 0700 "$RB_TMP"
  local dst="$RB_TMP/$(basename "$rel")"
  step "从远端取回并自动解密 -> $dst"
  rclone copyto "${CRYPT_REMOTE}:${rel}" "$dst" || die "取回失败：$rel"
  [[ -s $dst ]] || die "取回文件为空"
  info "已解密到：$dst"

  # 上传目录归档不进数据库导入流程，避免误把 tar.gz 交给 mongorestore
  case "$(basename "$dst")" in
    *-upload-*.tar.gz)
      info "识别为上传目录归档，跳过数据库导入。"
      info "预览恢复：sudo $ROOT_DIR/upload-backup.sh restore $dst"
      info "确认覆盖：sudo $ROOT_DIR/upload-backup.sh restore $dst --force"
      return 0 ;;
  esac

  step "调用 db.sh import 导入（整库覆盖，同名集合先删）"
  "$ROOT_DIR/db.sh" import "$dst" || die "导入失败，解密文件保留在 $dst 供排查"
  info "导入完成。临时文件：$dst（可手动删除）"
}

# ---------- 入口 -----------------------------------------------------------
main() {
  local act="${1:-}"
  init_log
  load_config
  case "$act" in
    init)        do_init ;;
    backup-push) do_backup_push ;;
    push)        do_push "${2:-}" ;;
    list)        do_list ;;
    prune)       do_prune ;;
    verify)      do_verify ;;
    restore)     do_restore "${2:-}" ;;
    "")          usage ;;
    *)           die "未知命令：$act（可用：init / backup-push / push / list / prune / verify / restore）" ;;
  esac
}

main "$@"
