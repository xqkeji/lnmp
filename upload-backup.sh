#!/usr/bin/env bash
# ============================================================================
# upload-backup.sh - 站点上传目录备份（自动扫描 www 下所有项目，不写死项目名）
#
# 用法：
#   sudo ./upload-backup.sh backup
#   sudo ./upload-backup.sh list [项目名过滤]
#   sudo ./upload-backup.sh restore <归档文件> [--force] [目标目录]
#
# 扫描规则：从站点根目录（config.ini 的 www_dir，默认 <仓库根>/www）下动态找出
#   所有名为 upload / asset（可用 upload_backup_dirs 调整）的目录，排除 vendor /
#   node_modules / .git / .upgrade-backup。典型结构 www/<项目>/www/upload。
#
# 备份落点：/usr/local/lnmp/backup/<年-月>/<时间戳>-upload-<项目>_<目录>.tar.gz
#   归档内部保留相对站点根的路径（如 crm/www/upload），恢复时 -C 站点根直接解包。
#
# 恢复语义：默认只解到 backup/.upload-restore/ 供预览，不改动站点；加 --force
#   才解到站点根（或指定目标目录），tar 解包只覆盖归档内同名文件，不删额外文件。
#
# 与异地备份的关系：backup-push 会连同本脚本产出的归档一并加密推送；从远端取回后
#   用本脚本 restore 恢复，remote-backup.sh restore 只负责数据库。
# ============================================================================

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/lib" && pwd)/common.sh"
source "$LIB_DIR/config.sh"

usage() {
  cat <<EOF
用法：sudo ./upload-backup.sh backup
      sudo ./upload-backup.sh list [项目名过滤]
      sudo ./upload-backup.sh restore <归档文件> [--force] [目标目录]

  backup                     扫描并打包所有项目的上传目录
  list                       列出本地上传目录归档（可按项目名过滤）
  restore <file> [--force]   恢复；默认仅解到临时目录预览，--force 才覆盖站点

站点根：\${CFG_www_dir:-\$ROOT_DIR/www}（config.ini 的 www_dir）
扫描目录名：upload_backup_dirs，留空沿用 upload_dirs（默认 upload asset）
EOF
  exit 1
}

# 以下两个取值函数必须在 load_config 之后调用
cfg_www_dir() {
  printf '%s' "${CFG_www_dir:-$ROOT_DIR/www}"
}

cfg_upload_dirs() {
  local d="${CFG_upload_backup_dirs:-${CFG_upload_dirs:-$UPLOAD_DIRS_DEFAULT}}"
  printf '%s' "$d"
}

# 构造 find 表达式并输出 NUL 分隔的目录列表
find_upload_dirs() {
  local root="$1"; shift
  local -a expr=()
  local first=1 d
  for d in "$@"; do
    if [[ $first -eq 1 ]]; then expr+=(-name "$d"); first=0
    else expr+=(-o -name "$d"); fi
  done
  [[ $first -eq 0 ]] || return 0
  find "$root" -type d \( "${expr[@]}" \) \
    -not -path '*/vendor/*' -not -path '*/node_modules/*' \
    -not -path '*/.git/*' -not -path '*/.upgrade-backup/*' \
    -print0 2>/dev/null
}

# 由归档内相对路径推导项目标识：crm/www/upload -> crm_upload
slug_of() {
  local rel="$1" proj
  if [[ $rel == */www/* ]]; then
    proj="${rel%%/www/*}"
  else
    proj="$(dirname "$rel")"
  fi
  [[ $proj == . || $proj == / ]] && proj=root
  proj="${proj//\//_}"
  printf '%s_%s' "$proj" "$(basename "$rel")"
}

do_backup() {
  local root
  root="$(cfg_www_dir)"
  [[ -d $root ]] || die "找不到站点根目录：$root（可用 config.ini 的 www_dir 指定）"

  local -a names=() dirs=()
  read -ra names <<< "$(cfg_upload_dirs)"
  [[ ${#names[@]} -gt 0 ]] || die "upload_backup_dirs / upload_dirs 都为空，没有可扫描的目录名"
  mapfile -d '' -t dirs < <(find_upload_dirs "$root" "${names[@]}")
  if [[ ${#dirs[@]} -eq 0 ]]; then
    warn "未在 $root 下找到目录：${names[*]}（无需备份）"
    return 0
  fi

  local dest="$BACKUP_DIR/$(date +%Y-%m)" ts failed=0 n=0
  mkdir -p "$dest"
  ts="$(date +%Y-%m-%d-%H%M%S)"
  local errlog="$dest/.upload-tar-$$.err"

  local d rel slug f firstline
  for d in "${dirs[@]}"; do
    rel="${d#"$root"/}"
    # 跳过完全空的目录（只有目录本身没意义）
    if [[ -z $(find "$d" -mindepth 1 -print -quit 2>/dev/null) ]]; then
      warn "跳过空目录：$rel"
      continue
    fi
    slug="$(slug_of "$rel")"
    f="$dest/${ts}-upload-${slug}.tar.gz"
    step "打包 $rel -> $(basename "$f")"
    if ! tar -czf "$f" -C "$root" "$rel" 2>"$errlog"; then
      firstline="$(head -1 "$errlog" 2>/dev/null || true)"
      if [[ -s $f ]]; then
        warn "打包 $rel 时部分文件变化或读取失败（归档已保留）：${firstline:-详见 tar 输出}"
      else
        rm -f "$f"
        warn "打包 $rel 失败，已跳过：${firstline:-详见 tar 输出}"
        failed=$((failed + 1))
        continue
      fi
    fi
    [[ -s $f ]] || { rm -f "$f"; warn "归档为空：$rel"; failed=$((failed + 1)); continue; }
    n=$((n + 1))
    info "  完成：$f（$(du -h "$f" | cut -f1)）"
  done

  rm -f "$errlog"
  info "上传目录备份完成：成功 $n 个归档，失败 $failed 个；落点 $dest"
  [[ $failed -eq 0 ]] || warn "有 $failed 个目录打包失败，详见上方输出"
}

do_list() {
  local filter="${1:-}" f
  info "本地上传目录归档（$BACKUP_DIR）："
  local found=0
  while IFS= read -r f; do
    [[ -n $filter && $f != *"$filter"* ]] && continue
    printf '%s\n' "$f"
    found=$((found + 1))
  done < <(find "$BACKUP_DIR" -maxdepth 2 -type f -name '*-upload-*.tar.gz' -print 2>/dev/null | sort)
  [[ $found -gt 0 ]] || info "（暂无归档）"
}

do_restore() {
  local file="${1:-}"
  [[ -n $file ]] || usage
  [[ -s $file ]] || die "找不到归档（或为空）：$file"
  shift || true

  local force=0 target=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --force) force=1 ;;
      *)       target="$1" ;;
    esac
    shift
  done

  # 安全：拒绝归档内的绝对路径与 .. 穿越
  local bad
  bad="$(tar -tzf "$file" 2>/dev/null | grep -E '(^/|(^|/)\.\.(/|$))' | head -1 || true)"
  [[ -z $bad ]] || die "归档包含不安全路径（$bad），拒绝恢复"

  local root out cnt
  root="$(cfg_www_dir)"
  if [[ $force -eq 1 ]]; then
    out="${target:-$root}"
    mkdir -p "$out"
  else
    out="$BACKUP_DIR/.upload-restore/$(basename "$file" .tar.gz)"
    mkdir -p "$out"
  fi

  step "解包 -> $out"
  tar -xzf "$file" -C "$out" || die "解包失败（归档保留：$file）"
  cnt="$(find "$out" -mindepth 1 -print 2>/dev/null | wc -l)"
  info "解包完成：$out（$cnt 个条目）"

  if [[ $force -eq 1 ]]; then
    info "已覆盖到目标目录；归档中不存在的现有文件不会被删除。"
  else
    info "仅预览，未改动站点目录。确认无误后执行："
    info "  sudo ./upload-backup.sh restore $file --force"
    info "如需恢复到别处：sudo ./upload-backup.sh restore $file --force <目标目录>"
  fi
}

main() {
  local act="${1:-}"
  [[ $act == backup || $act == list || $act == restore ]] || usage
  init_log
  load_config
  [[ $EUID -eq 0 ]] || die "请以 root 执行：sudo $0 $*"
  case "$act" in
    backup)  do_backup ;;
    list)    do_list "${2:-}" ;;
    restore) do_restore "${2:-}" "${@:3}" ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
