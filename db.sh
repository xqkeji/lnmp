#!/usr/bin/env bash
# ============================================================================
# db.sh - MongoDB 备份与导入（lnmp 只含 MongoDB，没有 MySQL 组件）
#
# 用法：
#   sudo ./db.sh backup            备份整实例（压缩单文件）
#   sudo ./db.sh import <file>     导入一个备份文件（整库还原，同名集合先删）
#
# 备份落点：/usr/local/lnmp/backup/<年-月>/<年-月-日-时分秒>-mongo.archive.gz
# 文件名带时分秒，同一天多次备份不互相覆盖。
#
# mongodump/mongorestore 属独立的 database-tools 包（服务器 tarball 与 mongosh
# 都不含），首次使用自动按 config.ini 的 mongodb_tools 版本下载安装到
# /usr/local/mongodb/bin；已装过直接复用。压缩由 mongodump --gzip 内部完成，
# 不依赖系统 gzip。Windows 容器环境请用 dnmmp 的 db.sh / win.bat backup。
# ============================================================================

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/lib" && pwd)/common.sh"
source "$LIB_DIR/config.sh"

readonly MONGO_BIN="$PREFIX_MONGODB/bin"
readonly TOOLS_VER_DEFAULT="100.13.0"

usage() {
  cat <<EOF
用法：sudo ./db.sh backup            备份 MongoDB 整实例（压缩单文件）
      sudo ./db.sh import <file>     导入一个备份文件

备份落点：$BACKUP_DIR/<年-月>/<年-月-日-时分秒>-mongo.archive.gz
导入按文件名识别：*-mongo.archive.gz（也认未压缩的 .archive）。
整库还原带 --drop：先删备份中涉及的同名集合，导入前请确认文件。
EOF
  exit 1
}

# 认证参数以 mongod.conf 是否真开了 authorization 为准（与 20-mongodb.sh 同判据）：
# 开了才带账号密码；没开时带凭据反而连不上（实例里没有可认证的用户）。
AUTH_ARGS=()
mongo_auth_args() {
  local conf="$PREFIX_MONGODB/mongod.conf"
  if grep -qE '^[[:space:]]*authorization:[[:space:]]*enabled' "$conf" 2>/dev/null; then
    [[ -n ${CFG_mongodb_root_user:-} && -n ${CFG_mongodb_root_pass:-} ]] \
      || die "mongod 已开认证，但 config.ini 未配置 mongodb_root_user / mongodb_root_pass，无法备份/导入"
    AUTH_ARGS=(--username "$CFG_mongodb_root_user" --password "$CFG_mongodb_root_pass" --authenticationDatabase admin)
  fi
}

# database-tools 的构建名映射（fastdl 实测：官方只发 rhel93，没有 rhel80/rhel90；
# amazon2 构建 glibc 基线 2.26，el8/openEuler 都能跑，作 rhel 家族的回退）。
ensure_tools() {
  if [[ -x $MONGO_BIN/mongodump && -x $MONGO_BIN/mongorestore ]]; then
    return 0
  fi
  local ver="${CFG_mongodb_tools:-$TOOLS_VER_DEFAULT}"
  step "安装 MongoDB database-tools ${ver}（mongodump/mongorestore）"
  detect_os
  local -a cands=()
  case "${OS_ID:-}" in
    *ubuntu*)
      case "$OS_MAJOR" in
        20) cands=(ubuntu2004) ;;
        22) cands=(ubuntu2204) ;;
        *)  cands=(ubuntu2404 ubuntu2204) ;;
      esac
      cands+=(debian12) ;;
    *)
      case "${OS_FAMILY:-}" in
        rhel) cands=(rhel93 amazon2) ;;
        *)
          # debian12 构建要 glibc 2.36，Debian 11（2.31）跑不了，先用 debian11
          case "${OS_MAJOR:-}" in
            11) cands=(debian11 debian12) ;;
            *)  cands=(debian12 debian11) ;;
          esac ;;
      esac ;;
  esac
  local d ok="" name=""
  for d in "${cands[@]}"; do
    name="mongodb-database-tools-$d-x86_64-$ver"
    if fetch "https://fastdl.mongodb.org/tools/db/$name.tgz" "$SRC_DIR/$name.tgz" "" soft; then
      ok="$d"
      break
    fi
    rm -f "$SRC_DIR/$name.tgz"
  done
  [[ -n $ok ]] || die "database-tools 所有候选构建下载失败（已尝试：${cands[*]}）。可手动下载解压，把 mongodump/mongorestore 放进 $MONGO_BIN"
  rm -rf "$SRC_DIR/$name"
  tar -xzf "$SRC_DIR/$name.tgz" -C "$SRC_DIR"
  [[ -f "$SRC_DIR/$name/bin/mongodump" && -f "$SRC_DIR/$name/bin/mongorestore" ]] \
    || die "database-tools 包内结构异常：$SRC_DIR/$name/bin 下缺少 mongodump/mongorestore"
  install -m 0755 "$SRC_DIR/$name/bin/mongodump" "$MONGO_BIN/mongodump"
  install -m 0755 "$SRC_DIR/$name/bin/mongorestore" "$MONGO_BIN/mongorestore"
  mark_installed mongodb_tools "$ver"
  info "  database-tools ${ver} 安装完成（${ok} 构建）"
}

require_mongod() {
  port_busy "$PORT_MONGODB" \
    || die "mongod 未在运行（端口 $PORT_MONGODB 无监听），请先执行 sudo ./ctrl.sh start mongodb"
}

do_backup() {
  require_mongod
  ensure_tools
  local f="$BACKUP_DIR/$(date +%Y-%m)/$(date +%Y-%m-%d-%H%M%S)-mongo.archive.gz"
  mkdir -p "$(dirname "$f")"
  step "备份 MongoDB -> $f"
  "$MONGO_BIN/mongodump" --host 127.0.0.1 --port "$PORT_MONGODB" \
    ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} --archive="$f" --gzip \
    || { rm -f "$f"; die "备份失败（详见上方输出与 $PREFIX_MONGODB/log/mongod.log）"; }
  [[ -s $f ]] || { rm -f "$f"; die "备份产出为空，已删除半成品"; }
  info "备份完成：$f（$(du -h "$f" | cut -f1)）"
  info "导入：sudo ./db.sh import $f"
}

do_import() {
  local file="${1:-}"
  [[ -n $file ]] || usage
  [[ -s $file ]] || die "找不到备份文件（或为空）：$file"

  local bn
  bn="$(basename "$file")"
  case "$bn" in
    *mysql* | *.sql | *.sql.gz)
      die "lnmp 只安装了 MongoDB，没有 MySQL 组件，无法导入 MySQL 备份：$bn" ;;
    *mongo* | *.archive | *.archive.gz) ;;
    *) die "无法识别备份类型：$bn（应为 *-mongo.archive.gz，或未压缩的 *.archive）" ;;
  esac

  require_mongod
  ensure_tools
  local -a opts=(--archive="$file" --drop)
  if [[ $bn == *.gz ]]; then opts+=(--gzip); fi
  step "导入 MongoDB <- $file（--drop：先删备份中涉及的同名集合）"
  "$MONGO_BIN/mongorestore" --host 127.0.0.1 --port "$PORT_MONGODB" \
    ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} "${opts[@]}" \
    || die "导入失败（详见上方输出与 $PREFIX_MONGODB/log/mongod.log）"
  info "导入完成：$file"
}

main() {
  local act="${1:-}"
  [[ $act == backup || $act == import ]] || usage
  init_log
  load_config
  [[ $EUID -eq 0 ]] || die "请以 root 执行：sudo $0 $*"
  mongo_auth_args
  if [[ $act == backup ]]; then
    do_backup
  else
    do_import "${2:-}"
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi