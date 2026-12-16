#!/usr/bin/env bash
# 阶段 2：在目标银河麒麟 V10 主机上，把 QGIS 3.34.12 缺失/过旧的依赖
# 全部构建到独立前缀 $DEPS_PREFIX（actionsrunner 用户，无 sudo、不写 /usr）。
# 每个依赖独立日志 + stamp 缓存；单项失败不中断，最后统一汇总并失败退出，
# 保证一次运行即可拿到全部真实错误用于下一轮修复。
#
# 2026-11-13 修订（依据真实 run 43358840843 的 dep-*.log）：
#   1. GCC11 的 libstdc++ 加入 LD_LIBRARY_PATH / rpath，修 qmake 的
#      `GLIBCXX_3.4.29 not found`（系统 /usr/lib64 那份来自 gcc-7.3.0）。
#   2. sysroot 中非 PIC 的 libz.a 删除、断链 .so 修好，修 libzip/exiv2
#      链接 .so 时的 R_X86_64_PC32 报错。
#   3. 下载后校验压缩流完整性，解压后校验归档必需文件；
#      GDAL 3.4.3 根本没有 CMakeLists.txt，已换 3.5.3。
#   4. 解压不再假定 `--strip-components=1`，改为自动展开单一顶层目录。
#   5. 所有产物校验同时看 lib/ 与 lib64/。
#   6. QScintilla 2.13.3 的库在 src/（不是 Qt4Qt5/）。
#   7. SIP/PyQt5 走 SIP6 + PyQt-builder + sip-install（SIP4 解析不了
#      PyQt5 5.15.6 的 .sip 语法）；qwt 的 make install 会写 /usr/local，
#      改为直接复制编译产物到私有前缀。
#
# 2026-11-14 修订（真机 GUI 启动失败：no Qt platform plugin "xcb"）：
#   8. Qt 5.15.2 的 xcb QPA 条件为
#        features.thread && libs.xcb && tests.xcb_syslibs && features.xkbcommon-x11
#      configure 实测只有 "XCB ICCCM >= 0.3.9" 与 "xkbcommon >= 0.5.0" 为 no
#      ——这两项的 .pc/头文件/库都在 $SYSROOT 里，但 Qt 的编译测试完全不读
#      CPPFLAGS/LDFLAGS，pkg-config 返回的仍是 /usr/include /usr/lib64，
#      于是连 #include <xkbcommon/xkbcommon.h> 都找不到，xcb 被静默禁用。
#      修复：把 xcb/xkbcommon/X11 头文件与库复制进私有前缀，用编译器自带的
#      CPATH / LIBRARY_PATH 注入到 configure 的每个编译测试（不依赖 configure
#      是否接受 -I/-L），并显式 -xcb 让缺依赖直接 ERROR 而不是静默降级。
#   9. 产物门禁：qt.ok 存在但没有 libqxcb.so 时，自动清 qt 及下游 stamp 重编；
#      同时把 xcb 运行库放进 $DEPS_PREFIX/lib，由 30-build-qgis.sh 带进 RPM。
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
load_build_env
source "${REPO_ROOT}/scripts/deps/versions.env"

require_exact_version() {
  local key="$1" expected="$2" actual=""
  case "$key" in
    QT_VERSION) actual="${QT_VERSION:-}" ;;
    GDAL_VERSION) actual="${GDAL_VERSION:-}" ;;
    *) die "硬性版本门禁未知变量：${key}" ;;
  esac
  if [[ "$actual" != "$expected" ]]; then
    die "硬性版本门禁失败：${key}=${actual:-<unset>}，要求 ${expected}"
  fi
  info "硬性版本门禁通过：${key}=${actual}"
}
require_exact_version QT_VERSION 5.15.13
require_exact_version GDAL_VERSION 3.9.3
detect_curl_bin

JOBS="${QGIS_BUILD_JOBS:-6}"
SRC="${CACHE_DIR}/src"
BUILD="${WORK_DIR}/deps-build"
STAMPS="${DEPS_PREFIX}/.stamps"
SYSROOT="${DEPS_PREFIX}/sysroot"
WHL_DIR="${CACHE_DIR}/wheels"
LOG="${REPORT_DIR}/logs"
STATUS_FILE="${REPORT_DIR}/deps-status.tsv"
PY_SITE="$DEPS_PREFIX/lib/python3.7/site-packages"
mkdir -p "$SRC" "$BUILD" "$STAMPS" "$SYSROOT" "$LOG" "$CACHE_DIR/rpms" "$WHL_DIR" "$PY_SITE"
: > "$STATUS_FILE"
declare -A STATUS
FAILURES=()
GCC_LIBDIR=""

info "== 阶段 2 / BUILD NATIVE DEPENDENCIES =="
log "prefix=$DEPS_PREFIX jobs=$JOBS sysroot=$SYSROOT"
log "缓存命中时跳过；FORCE_REBUILD_DEPS=${FORCE_REBUILD_DEPS:-false}"
if [[ "${FORCE_REBUILD_DEPS:-false}" == "true" ]]; then
  rm -f "$STAMPS"/*.ok
fi

DEPS_VERSION_SIG="v2-qt-${QT_VERSION}-gdal-${GDAL_VERSION}"
DEPS_VERSION_SIG_FILE="${STAMPS}/qgis-deps-version.sig"
OLD_DEPS_VERSION_SIG="unset"
[[ -f "$DEPS_VERSION_SIG_FILE" ]] && OLD_DEPS_VERSION_SIG="$(cat "$DEPS_VERSION_SIG_FILE")"
if [[ "$OLD_DEPS_VERSION_SIG" != "$DEPS_VERSION_SIG" ]]; then
  info "依赖版本签名变化：${OLD_DEPS_VERSION_SIG} -> ${DEPS_VERSION_SIG}，清理 stamp、源码缓存与旧版本入口后重建"
  rm -f "$STAMPS"/*.ok
  rm -rf "$SRC/qt" "$SRC/gdal" "$BUILD/qt" "$BUILD/gdal"
  rm -f "$DEPS_PREFIX/bin/qmake" "$DEPS_PREFIX/bin/gdalinfo" "$DEPS_PREFIX/bin/gdal-config"
  printf '%s\n' "$DEPS_VERSION_SIG" > "$DEPS_VERSION_SIG_FILE"
fi

# --- 通用函数 --------------------------------------------------------------
# GCC 11 (/usr/bin/g++ 11.5.0) 编出的程序需要带 GLIBCXX_3.4.29 的
# libstdc++.so.6；系统 gcc-7.3.0 RPM 提供的 /usr/lib64/libstdc++.so.6 没有，
# 动态加载器默认只会找到后者，导致 Qt bootstrap 出的 qmake 直接起不来。
detect_gcc_runtime() {
  local cand search root d
  cand="$(g++ -print-file-name=libstdc++.so.6 2>/dev/null || true)"
  if [[ "$cand" == /* && -e "$cand" ]] \
     && grep -aq 'GLIBCXX_3\.4\.29' "$cand" 2>/dev/null; then
    dirname "$(readlink -f "$cand")"
    return 0
  fi
  search="$(g++ -print-search-dirs 2>/dev/null \
            | sed -n 's/^install: //p' | tr -d ' ' | cut -d: -f1 || true)"
  if [[ -n "$search" ]]; then
    root="$(cd "$(dirname "$search")/../../.." 2>/dev/null && pwd || true)"
    for d in "$root/lib64" "$root/lib"; do
      if [[ -e "$d/libstdc++.so.6" ]] \
         && grep -aq 'GLIBCXX_3\.4\.29' "$d/libstdc++.so.6" 2>/dev/null; then
        echo "$d"; return 0
      fi
    done
  fi
  for d in /usr/local/gcc11/lib64 /usr/local/gcc11/lib /usr/local/lib64 /usr/local/lib; do
    if [[ -e "$d/libstdc++.so.6" ]] \
       && grep -aq 'GLIBCXX_3\.4\.29' "$d/libstdc++.so.6" 2>/dev/null; then
      echo "$d"; return 0
    fi
  done
  return 1
}

# devel RPM 里的静态库多为非 PIC（libz.a 就是），被 CMake 选中去链接
# shared library 时会报 "relocation R_X86_64_PC32 ... recompile with -fPIC"。
# 有同名 .so 时删掉 .a；再把解压后断链的 .so 指向系统真实运行时库。
fixup_sysroot_libs() {
  local libdir="$SYSROOT/usr/lib64" a so target base real fixed=0 deleted=0 h
  shopt -s nullglob
  for a in "$libdir"/lib*.a; do
    so="${a%.a}.so"
    if [[ -e "$so" || -L "$so" ]]; then
      rm -f "$a"
      deleted=$((deleted + 1))
    fi
  done
  for so in "$libdir"/lib*.so; do
    if [[ ! -L "$so" ]]; then continue; fi
    if [[ -e "$so" ]]; then continue; fi
    target="$(readlink "$so")"
    base="$(basename "$target")"
    # 链接目标可能是相对名（libprotobuf.so.25）或绝对路径
    # （/usr/lib64/libgsl.so.25），只取文件名；优先在 sysroot 里找运行时
    # RPM 解压出来的库，再退回系统目录。
    for real in "$libdir/$base" "/usr/lib64/$base" "/lib64/$base"; do
      if [[ -f "$real" ]]; then
        ln -sfn "$real" "$so"
        fixed=$((fixed + 1))
        break
      fi
    done
  done
  shopt -u nullglob
  log "D0: sysroot 删除有动态替代的 .a $deleted 个，修复断链 .so $fixed 个"
}

# Qt xcb QPA 平台插件（libqxcb.so）在 configure 阶段需要 sysroot 里的
# xcb / xkbcommon / X11 头文件与链接名，在运行期还需要对应的 .so.N。它们
# 全部只存在于 $SYSROOT，既不在系统默认搜索路径，也不会被打包。这里把
# configure 需要的头文件与链接名复制到私有前缀，并把运行库放进 lib/，
# 让 30-build-qgis.sh 的通用复制循环原样带进 RPM。
# 注意 fixup_sysroot_libs() 会把断链 .so 改成指向 sysroot 的绝对软链，
# 直接 cp -a 进 RPM 就会指向构建机路径；因此这里统一改成相对链接名。
install_xcb_runtime() {
  local sysinc="$SYSROOT/usr/include" syslib="$SYSROOT/usr/lib64"
  local dstinc="$DEPS_PREFIX/include" dstlib="$DEPS_PREFIX/lib"
  local d f base tgt _real copied=0 linked=0 dirs=0
  mkdir -p "$dstinc" "$dstlib"
  for d in xcb xkbcommon X11; do
    if [[ -d "$sysinc/$d" ]]; then
      mkdir -p "$dstinc/$d"
      cp -a "$sysinc/$d"/. "$dstinc/$d/" 2>/dev/null || true
      dirs=$((dirs + 1))
    fi
  done
  shopt -s nullglob
  for f in "$sysinc"/xcb*.h; do
    if [[ -f "$f" ]]; then cp -a "$f" "$dstinc/" 2>/dev/null || true; fi
  done
  for f in "$syslib"/libxcb*.so* "$syslib"/libxkbcommon*.so* \
           "$syslib"/libX11*.so* "$syslib"/libXext*.so* \
           "$syslib"/libXi.so* "$syslib"/libXrender.so* \
           "$syslib"/libSM.so* "$syslib"/libICE.so*; do
    base="$(basename "$f")"
    if [[ -L "$f" ]]; then
      # fixup_sysroot_libs() 可能把链接指向 sysroot 外的系统库，因此按
      # readlink -f 的真实文件复制，而不是假定目标就在 $syslib 里。
      _real="$(readlink -f "$f" 2>/dev/null || true)"
      tgt="$(basename "$_real")"
      if [[ -n "$_real" && -n "$tgt" && -e "$_real" ]]; then
        [[ -e "$dstlib/$tgt" ]] || cp -a "$_real" "$dstlib/$tgt" 2>/dev/null || true
        ln -sfn "$tgt" "$dstlib/$base"
        linked=$((linked + 1))
      fi
    else
      cp -a "$f" "$dstlib/$base" 2>/dev/null || true
      copied=$((copied + 1))
    fi
  done
  shopt -u nullglob
  log "D0: xcb/X11/xkbcommon 私有化：头文件目录 $dirs 个，库复制 $copied / 相对软链 $linked"
}

# 提前盘点 xcb 必需的 .pc / 头文件 / 库。Qt configure 失败要等到 2~4 小时
# 编译结束才看得见，缺件时在这里立刻 die，并留下可诊断的 JSON 清单。
# 关键件（xkbcommon / xkbcommon-x11 / xcb-icccm）缺失直接判 FAIL；其余扩展
# 只记录，Qt configure 自己会在 feature precondition 里给出确切原因。
check_xcb_sysroot() {
  python3 "${REPO_ROOT}/scripts/check-xcb-sysroot.py" \
    "$SYSROOT" "$REPORT_DIR" \
    || die "xcb sysroot 关键件缺失（见 ${REPORT_DIR}/xcb-sysroot.json），Qt 不可能编出 libqxcb.so"
}

setup_flags() {
  # $PY_SITE/bin 是 pip --target 生成 sip-* console scripts 的位置；
  # pyqtbuild 的 distinfo 目标会按 PATH 查找 sip-distinfo，必须同时可见。
  export PATH="$DEPS_PREFIX/bin:$PY_SITE/bin:$PATH"
  export PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}"
  export LD_LIBRARY_PATH="${GCC_LIBDIR:+${GCC_LIBDIR}:}$DEPS_PREFIX/lib:$DEPS_PREFIX/lib64:${SYSROOT}/usr/lib64:${LD_LIBRARY_PATH:-}"
  export PKG_CONFIG_PATH="$DEPS_PREFIX/lib/pkgconfig:$DEPS_PREFIX/lib64/pkgconfig:${SYSROOT}/usr/lib64/pkgconfig:${SYSROOT}/usr/lib/pkgconfig:${SYSROOT}/usr/share/pkgconfig:${PKG_CONFIG_PATH:-}"
  export CMAKE_PREFIX_PATH="$DEPS_PREFIX;${SYSROOT}/usr"
  export CPPFLAGS="-I$DEPS_PREFIX/include -I${SYSROOT}/usr/include ${CPPFLAGS:-}"
  export LDFLAGS="${GCC_LIBDIR:+-L$GCC_LIBDIR -Wl,-rpath,$GCC_LIBDIR }-L$DEPS_PREFIX/lib -L$DEPS_PREFIX/lib64 -L${SYSROOT}/usr/lib64 -Wl,-rpath,$DEPS_PREFIX/lib -Wl,-rpath,$DEPS_PREFIX/lib64 -Wl,-rpath,${SYSROOT}/usr/lib64 ${LDFLAGS:-}"
  export CMAKE_INSTALL_RPATH="$DEPS_PREFIX/lib;$DEPS_PREFIX/lib64;${GCC_LIBDIR};${SYSROOT}/usr/lib64"
}

# PyQt5 绑定必须和本次钉死的 Qt 版本一致。旧 PyQt5 若是对系统 Qt 5.15.2
# 编译的，即使 LD_LIBRARY_PATH 指到私有 Qt，QtCore.QT_VERSION_STR 仍是 5.15.2，
# 会让运行期 Qt 版本不满足硬性要求；这里按真实 import 结果判定，而不是只看 stamp。
pyqt5_qt_version() {
  PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" \
  LD_LIBRARY_PATH="${GCC_LIBDIR:+${GCC_LIBDIR}:}$DEPS_PREFIX/lib:$DEPS_PREFIX/lib64:${SYSROOT}/usr/lib64:${LD_LIBRARY_PATH:-}" \
    python3 -c 'from PyQt5 import QtCore; print(QtCore.QT_VERSION_STR)' 2>/dev/null
}
pyqt5_qt_version_ok() {
  local v
  v="$(pyqt5_qt_version)" || return 1
  [[ "$v" == "${QT_VERSION:-}" ]]
}

# 只靠 ">100000 bytes" 判断下载成功是不够的：连接提前关闭会留下半个归档，
# 解压出来没有 CMakeLists.txt。用压缩流自检，并留 .ok 标记避免每轮重检。
validate_archive() {
  local f="$1" ok=0
  if [[ ! -s "$f" ]]; then return 1; fi
  if [[ -f "$f.ok" && "$f.ok" -nt "$f" ]]; then return 0; fi
  case "$f" in
    *.tar.gz|*.tgz|*.gz)      gzip -t "$f" >/dev/null 2>&1 && ok=1 ;;
    *.tar.xz|*.txz|*.xz)      xz -t "$f" >/dev/null 2>&1 && ok=1 ;;
    *.tar.bz2|*.tbz2|*.bz2)   bzip2 -t "$f" >/dev/null 2>&1 && ok=1 ;;
    # Python wheel 是 zip，tar -tf 必然失败；用标准库 CRC 自检（兼容 3.7）。
    *.whl)                    python3 -c 'import sys, zipfile; sys.exit(0 if zipfile.ZipFile(sys.argv[1]).testzip() is None else 1)' "$f" >/dev/null 2>&1 && ok=1 ;;
    *)                        tar -tf "$f" >/dev/null 2>&1 && ok=1 ;;
  esac
  if (( ! ok )); then return 1; fi
  touch "$f.ok"
  return 0
}

fetch() {
  local dest="$1"; shift
  if [[ -s "$dest" ]]; then
    if validate_archive "$dest"; then
      log "  已缓存 $(basename "$dest")（归档自检通过）"
      return 0
    fi
    warn "  缓存归档损坏，删除: $dest"
    rm -f "$dest" "$dest.ok"
  fi
  local url err rc size
  for url in "$@"; do
    err="${dest}.curl.err"
    : > "$err"
    rc=0
    size=0
    log "  下载 $url"
    "$CURL_BIN" -fsSL --retry 3 --retry-delay 3 --connect-timeout 20 \
      --speed-limit 10240 --speed-time 180 --max-time 3600 \
      -A 'Mozilla/5.0 qgis-kylin-build' "$url" \
      -o "${dest}.part" 2>"$err" || rc=$?
    [[ -e "${dest}.part" ]] && size="$(stat -c %s "${dest}.part" 2>/dev/null || echo 0)"
    if (( rc == 0 )) && (( size > 10000 )); then
      rm -f "$err"
      mv -f "${dest}.part" "$dest"
      if ! validate_archive "$dest"; then
        warn "  归档不完整，丢弃并尝试下一个源: $url"
        rm -f "$dest" "$dest.ok"
        continue
      fi
      sha256sum "$dest" >> "$REPORT_DIR/deps-sources.sha256" 2>/dev/null || true
      return 0
    fi
    warn "  下载失败: $url (curl_rc=$rc, bytes=$size)"
    sed 's/^/    /' "$err" | tail -n 6 >&2 || true
    rm -f "$err" "${dest}.part"
  done
  return 1
}

# 不再用 --strip-components=1：它对带 ./ 前缀的归档会剥错，对没有顶层
# 目录的归档会把文件全部丢掉。改为原样解压，然后只展开单一顶层目录。
unpack() {
  local tarball="$1" dir="$2"
  if [[ -f "$dir/.unpack-ok" ]]; then
    log "  已解压 $dir"
    return 0
  fi
  rm -rf "$dir"
  mkdir -p "$dir"
  if ! tar -xf "$tarball" -C "$dir"; then
    warn "  解压失败: $tarball"
    return 1
  fi
  shopt -s dotglob nullglob
  local entries=("$dir"/*) inner hidden h
  shopt -u dotglob nullglob
  if (( ${#entries[@]} == 1 )) && [[ -d "${entries[0]}" ]]; then
    inner="${entries[0]}"
    mv "$inner"/* "$dir"/ 2>/dev/null || true
    shopt -s dotglob nullglob
    hidden=("$inner"/.[!.]*)
    shopt -u dotglob nullglob
    for h in "${hidden[@]}"; do
      if [[ -e "$h" ]]; then mv "$h" "$dir"/ 2>/dev/null || true; fi
    done
    rmdir "$inner" 2>/dev/null || true
  fi
  touch "$dir/.unpack-ok"
  log "  解压完成 $dir 顶层: $(ls -A "$dir" | head -n 10 | tr '\n' ' ')"
}

# fetch_source NAME TARBALL DIR REQUIRED_FILE...
# 逐个尝试上游地址：下载 -> 归档自检 -> 解压 -> 内容门禁。
# GDAL 3.4.3 这类"能下载、能解压、但根本没有 CMakeLists.txt"的包
# 会在这里被拒绝并自动换下一个源，而不是拖到 cmake 才失败。
fetch_source() {
  local key="$1" tarball="$2" dir="$3"; shift 3
  local dest="$SRC/$tarball" url f missing
  eval "local urls=(\"\${${key}_URLS[@]}\")"
  for url in "${urls[@]}"; do
    if ! fetch "$dest" "$url"; then continue; fi
    if ! unpack "$dest" "$dir"; then
      rm -f "$dest" "$dest.ok" "$dir/.unpack-ok"
      continue
    fi
    missing=0
    for f in "$@"; do
      if [[ ! -e "$dir/$f" ]]; then
        warn "  归档内容不符（缺 $f）: $url"
        missing=1
      fi
    done
    if (( missing )); then
      rm -f "$dest" "$dest.ok" "$dir/.unpack-ok"
      continue
    fi
    return 0
  done
  return 1
}

cmake_install() {
  local name="$1" srcdir="$2"; shift 2
  local b="$BUILD/$name"
  rm -rf "$b"; mkdir -p "$b"
  cmake -S "$srcdir" -B "$b" -G Ninja \
    -DCMAKE_BUILD_TYPE:STRING=Release \
    -DCMAKE_INSTALL_PREFIX:PATH="$DEPS_PREFIX" \
    -DCMAKE_INSTALL_LIBDIR:STRING=lib \
    -DCMAKE_PREFIX_PATH:PATH="$DEPS_PREFIX;${SYSROOT}/usr" \
    -DCMAKE_INSTALL_RPATH:STRING="$DEPS_PREFIX/lib;$DEPS_PREFIX/lib64;${GCC_LIBDIR};${SYSROOT}/usr/lib64" \
    -DCMAKE_INSTALL_RPATH_USE_LINK_PATH:BOOL=ON \
    -DBUILD_TESTING:BOOL=OFF -DBUILD_SHARED_LIBS:BOOL=ON "$@" || return 1
  ninja -C "$b" -j"$JOBS" || return 1
  ninja -C "$b" install || return 1
}

installed_lib() {
  local n="$1" d
  for d in "$DEPS_PREFIX/lib" "$DEPS_PREFIX/lib64"; do
    if [[ -e "$d/$n" || -L "$d/$n" ]]; then return 0; fi
  done
  return 1
}

qmake_ready() {
  if [[ -x "$DEPS_PREFIX/bin/qmake" ]]; then return 0; fi
  warn "Qt 未就绪：缺 $DEPS_PREFIX/bin/qmake（本依赖在 Qt 之后构建）"
  return 1
}

run_dep() {
  local name="$1" fn="$2"
  if [[ -f "$STAMPS/$name.ok" ]]; then
    STATUS[$name]=CACHED; printf '%s\tCACHED\n' "$name" >> "$STATUS_FILE"
    log "[$name] CACHED"; return 0
  fi
  info "---------- 构建依赖: $name ----------"
  # 子 shell 执行：依赖函数内部的 cd 不会污染后续依赖的工作目录
  if ( "$fn" ) > "$LOG/dep-$name.log" 2>&1; then
    touch "$STAMPS/$name.ok"
    STATUS[$name]=OK; printf '%s\tOK\n' "$name" >> "$STATUS_FILE"
    log "[$name] OK"
  else
    STATUS[$name]=FAIL; FAILURES+=("$name")
    printf '%s\tFAIL\n' "$name" >> "$STATUS_FILE"
    warn "[$name] FAIL —— 日志尾部:"
    tail -n 25 "$LOG/dep-$name.log" >&2 || true
  fi
}

# --- D0: 系统 DEVEL RPM 只下载解压到 sysroot --------------------------------
info "== D0 / 准备系统 devel 头文件（不安装、不 sudo）=="
PM="$(command -v dnf || command -v yum || true)"
dnf_ok=0
if [[ -n "$PM" ]]; then
  for pkg in "${SYSROOT_DEVEL_RPMS[@]}"; do
    if (cd "$CACHE_DIR/rpms" && "$PM" -q download --destdir . \
        --setopt=cachedir="$CACHE_DIR/dnf" "$pkg") >> "$LOG/dep-sysroot.log" 2>&1; then
      dnf_ok=$((dnf_ok + 1))
    else
      echo "FAIL dnf download $pkg" >> "$LOG/dep-sysroot.log"
    fi
    # devel 的 libXXX.so 只是指向运行时库 libXXX.so.N 的链接；麒麟主机
    # 常没装运行时包，链接就断了，CMake 的 find_library 会失败
    # （Protobuf / GSL 均实测）。自动把同名运行时包也拉进 sysroot，
    # 下载失败只记录、不阻断（很多运行时包本来就在系统里）。
    if [[ "$pkg" == *-devel ]]; then
      rt="${pkg%-devel}"
      (cd "$CACHE_DIR/rpms" && "$PM" -q download --destdir . \
          --setopt=cachedir="$CACHE_DIR/dnf" "$rt") >> "$LOG/dep-sysroot.log" 2>&1 \
        || echo "FAIL dnf download $rt (runtime, optional)" >> "$LOG/dep-sysroot.log"
    fi
  done
fi
sysroot_rpms=0
shopt -s nullglob
for rpmfile in "$CACHE_DIR/rpms"/*.rpm; do
  (cd "$SYSROOT" && rpm2cpio "$rpmfile" | cpio -idm --quiet) >> "$LOG/dep-sysroot.log" 2>&1 \
    && sysroot_rpms=$((sysroot_rpms + 1)) || true
done
shopt -u nullglob
log "D0: dnf download 成功 $dnf_ok 个包，解压 $sysroot_rpms 个 RPM"
log "D0: sysroot 头文件 $(find "$SYSROOT/usr/include" -type f 2>/dev/null | wc -l) 个"
log "D0: 详见 $LOG/dep-sysroot.log"
fixup_sysroot_libs
GCC_LIBDIR="$(detect_gcc_runtime || true)"
if [[ -n "$GCC_LIBDIR" ]]; then
  log "D0: GCC11 运行时库目录 $GCC_LIBDIR（含 GLIBCXX_3.4.29）"
else
  warn "D0: 未定位到 GCC11 libstdc++；Qt qmake 可能仍报 GLIBCXX_3.4.29 not found"
fi
printf '%s\n' "${GCC_LIBDIR:-NOT_FOUND}" > "$REPORT_DIR/gcc-runtime.txt"
setup_flags
install_xcb_runtime
check_xcb_sysroot

# --- Qt xcb 平台插件强制重编 ------------------------------------------------
# 旧产物是「无 xcb 的 Qt」：qt.ok 存在但 plugins/platforms/libqxcb.so 不存在，
# run_dep 会 CACHED 跳过，真机 GUI 永远起不来。这里按真实产物判断，自动清
# qt 及所有依赖 Qt 的下游 stamp（qmake / Qt 库 / PyQt5 绑定都要跟着重编）。
QT_DOWNSTREAM_STAMPS=(qt qwt qscintilla qca qtkeychain pyqt5 qsci_py)
_xcb_present="no"
if [[ -f "$DEPS_PREFIX/plugins/platforms/libqxcb.so" ]]; then _xcb_present="yes"; fi
if [[ "${FORCE_REBUILD_QT:-false}" == "true" ]] || \
   { [[ -f "$STAMPS/qt.ok" ]] && [[ "$_xcb_present" == "no" ]]; }; then
  log "D0: 需要重编 Qt（FORCE_REBUILD_QT=${FORCE_REBUILD_QT:-false}，xcb 插件存在=$_xcb_present），清除 qt 及下游 stamp"
  for s in "${QT_DOWNSTREAM_STAMPS[@]}"; do rm -f "$STAMPS/$s.ok"; done
  # 只清可能残留的半吊子 xcb 产物；minimal/offscreen/vnc/webgl 是旧 Qt
  # 已装的可用插件，不能删（重编万一没覆盖反而会破坏无头自测）。
  rm -f "$DEPS_PREFIX"/lib/libQt5XcbQpa.so* \
        "$DEPS_PREFIX"/plugins/platforms/libqxcb.so
fi

# --- SIP 版本门禁 -----------------------------------------------------------
# run_dep 只看 $STAMPS/sip.ok 就会 CACHED 跳过。SIP4 -> SIP6 的切换、
# 以及 sip 6.7.12 -> 6.7.5 的降级（Gentoo bug 904834 的 Q_PID 回归）
# 都必须让 dep_sip 真正重跑，所以按"能否 import 且版本等于 $SIP_VERSION"
# 判断真实状态，而不是只看 stamp 或只看 import 是否成功。
if [[ -f "$STAMPS/sip.ok" ]] && \
   ! SIP_EXPECTED="$SIP_VERSION" python3 -c \
     'import os, sipbuild, pyqtbuild; from sipbuild.version import SIP_VERSION_STR; assert SIP_VERSION_STR == os.environ["SIP_EXPECTED"]' >/dev/null 2>&1; then
  log "D0: SIP 版本不是 $SIP_VERSION，清理 stamp 与旧产物后重建"
  rm -f "$STAMPS/sip.ok" "$STAMPS/pyqt5.ok"
  rm -f "$DEPS_PREFIX/bin/sip" "$DEPS_PREFIX/bin/sip-build" \
        "$DEPS_PREFIX/include/sip.h" \
        "$PY_SITE/sip.so" "$PY_SITE/sipconfig.py" \
        "$PY_SITE/sipdistutils.py" "$PY_SITE/sip.pyi"
  rm -rf "$PY_SITE"/sip-*.dist-info "$PY_SITE/sipbuild" "$PY_SITE/pyqtbuild" \
         "$PY_SITE/PyQt5" "$DEPS_PREFIX/share/sip/PyQt5" "$SRC/pyqt5"
fi

# --- PyQt5 工具门禁 ---------------------------------------------------------
# QGIS cmake/PyQtMacros.cmake 会 FIND_PROGRAM(pyrcc5)，缺了直接 FATAL_ERROR。
# pyrcc5 必须从源码对系统 Qt 编译（与 PyQt5 绑定一致），不能用 PyQt5 wheel 里的
# 预编译 pyrcc.abi3.so —— 那个 .so 把 operator delete 等符号版本化成了 Qt_5，
# 在系统 libQt5Core.so.5 / libstdc++ 下加载即报
# “symbol _ZdlPvm version Qt_5 not defined”。这里只要 pyrcc5 能真正 import 即可。
_pyqt5_qt_now="$(pyqt5_qt_version || true)"
if [[ -f "$STAMPS/pyqt5.ok" ]] && \
   { [[ ! -x "$DEPS_PREFIX/bin/pyrcc5" ]] || \
     ! PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c 'import PyQt5.pyrcc_main' >/dev/null 2>&1 || \
     [[ "$_pyqt5_qt_now" != "$QT_VERSION" ]]; }; then
  log "D0: PyQt5 pyrcc5 不可用或 Qt 版本不匹配（${_pyqt5_qt_now:-<unset>} != ${QT_VERSION}），清理后从源码重建"
  rm -f "$STAMPS/pyqt5.ok" "$STAMPS/qsci_py.ok"
  rm -f "$DEPS_PREFIX/bin/pyrcc5" "$DEPS_PREFIX/bin/pyuic5"
  rm -rf "$PY_SITE/PyQt5" "$PY_SITE"/PyQt5-*.dist-info \
         "$DEPS_PREFIX/share/sip/PyQt5" "$DEPS_PREFIX/lib/pyqt5-qt5" \
         "$SRC/pyqt5" "$BUILD/pyqt5"
fi

# 上一轮因为 Python 3.7 关闭 GDAL Python 绑定写过禁用标记；现在 SWIG 已内置，
# 该标记就是“需要重建 osgeo”的信号，不能让 gdal_py stamp 继续 CACHED 跳过。
if [[ -f "${PY_SITE}/qgis-gdal-python-disabled.txt" ]]; then
  info "D0: 发现 GDAL Python 绑定禁用标记，清理 gdal_py stamp 后重建 osgeo"
  rm -f "$STAMPS/gdal_py.ok" "${PY_SITE}/qgis-gdal-python-disabled.txt"
  rm -rf "$BUILD/gdal"
fi

# 2026-12-16 真机反馈：QGIS“添加矢量图层 → 目录”类型下拉为空，根因是此前
# 为缩短构建把 OGR optional drivers 全关了，OpenFileGDB/UK_NTF2/TIGER 等
# 目录型驱动没有编进 libgdal。这里按真实 ogrinfo --formats 判定，缺则重建。
# 构建选项签名：只要下列 CMake 开关变化就强制重建 libgdal/osgeo；
# 只靠 stamp 会让上一轮“全量 optional drivers（含 XLS/FREEXL）”的产物被误缓存。
GDAL_BUILD_SIG_FILE="${STAMPS}/gdal-build.sig"
GDAL_BUILD_SIG="optional-dir-on-xls-off-freexl-off-v1"
if [[ -f "$STAMPS/gdal_py.ok" ]] && \
   [[ "$(cat "$GDAL_BUILD_SIG_FILE" 2>/dev/null || true)" != "$GDAL_BUILD_SIG" ]]; then
  info "D0: GDAL 构建选项签名变化，清理 gdal_py stamp 后重建 libgdal"
  rm -f "$STAMPS/gdal_py.ok" "$GDAL_BUILD_SIG_FILE"
  rm -rf "$BUILD/gdal"
fi

if [[ -f "$STAMPS/gdal_py.ok" ]] && \
   ! LD_LIBRARY_PATH="$DEPS_PREFIX/lib:$DEPS_PREFIX/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
       "$DEPS_PREFIX/bin/ogrinfo" --formats 2>/dev/null | grep -qi 'OpenFileGDB'; then
  info "D0: GDAL 缺少 OpenFileGDB 目录驱动，清理 gdal_py stamp 后重建可选驱动"
  rm -f "$STAMPS/gdal_py.ok" "$GDAL_BUILD_SIG_FILE"
  rm -rf "$BUILD/gdal"
fi

# --- D1..Dn: 各依赖 -------------------------------------------------------
dep_geos() {
  fetch_source GEOS "$GEOS_TARBALL" "$SRC/geos" CMakeLists.txt || return 1
  cmake_install geos "$SRC/geos" -DBUILD_GEOSOP:BOOL=OFF || return 1
  installed_lib libgeos_c.so || [[ -x "$DEPS_PREFIX/bin/geos-config" ]]
}
dep_proj() {
  fetch_source PROJ "$PROJ_TARBALL" "$SRC/proj" CMakeLists.txt || return 1
  cmake_install proj "$SRC/proj" \
    -DENABLE_TIFF:BOOL=OFF -DENABLE_CURL:BOOL=OFF \
    -DBUILD_PROJINFO:BOOL=ON -DBUILD_CCT:BOOL=ON -DBUILD_CS2CS:BOOL=ON \
    -DBUILD_PROJSYNC:BOOL=OFF || return 1
  [[ -f "$DEPS_PREFIX/include/proj.h" ]] && installed_lib libproj.so
}
dep_swig() {
  fetch_source SWIG "$SWIG_TARBALL" "$SRC/swig" configure.ac || return 1
  if [[ ! -f "$SRC/swig/configure" ]]; then
    # GitHub tag archive 不含 autotools 生成的 configure；官方 release 包含。
    (cd "$SRC/swig" && ./autogen.sh) || return 1
  fi
  mkdir -p "$BUILD/swig"
  (
    # build.env 会导出 TARGET_ARCH=x86_64；SWIG 4.0.2 的 CCache Makefile
    # 会把它当成裸 CFLAGS 拼进 gcc 命令行，导致 "x86_64: linker input file
    # not found"。这里显式覆盖 CFLAGS/CXXFLAGS，不重编 Qt。
    unset TARGET_ARCH
    export CFLAGS="-O2 -pipe"
    export CXXFLAGS="-O2 -pipe"
    cd "$BUILD/swig" || exit 1
    "$SRC/swig/configure" --prefix="$DEPS_PREFIX" --without-pcre || exit 1
    make -j"$JOBS" || exit 1
    make install || exit 1
  ) || return 1
  "$DEPS_PREFIX/bin/swig" -version | grep -q "${SWIG_VERSION}"
}
dep_gdal() {
  fetch_source GDAL "$GDAL_TARBALL" "$SRC/gdal" CMakeLists.txt || return 1
  [[ -x "$DEPS_PREFIX/bin/swig" ]] || { echo "ERROR: SWIG 未就绪"; return 1; }
  local numpy_inc
  numpy_inc="$(PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c \
    'import numpy; print(numpy.get_include())')" || return 1
  info "GDAL ${GDAL_VERSION} 使用 Python 3.7.9 + 私有 SWIG ${SWIG_VERSION} 构建 osgeo 绑定"
  cmake_install gdal "$SRC/gdal" \
    -DBUILD_PYTHON_BINDINGS:BOOL=ON -DBUILD_JAVA_BINDINGS:BOOL=OFF \
    -DBUILD_CSHARP_BINDINGS:BOOL=OFF \
    -DSWIG_EXECUTABLE:FILEPATH="$DEPS_PREFIX/bin/swig" \
    -DPython_LOOKUP_VERSION:STRING="3.7.9" \
    -DPython_EXECUTABLE:FILEPATH="$(command -v python3)" \
    -DPython_NumPy_INCLUDE_DIRS:PATH="$numpy_inc" \
    -DGDAL_BUILD_OPTIONAL_DRIVERS:BOOL=ON \
    -DOGR_BUILD_OPTIONAL_DRIVERS:BOOL=ON \
    -DOGR_ENABLE_DRIVER_AVC:BOOL=ON \
    -DOGR_ENABLE_DRIVER_NTF:BOOL=ON \
    -DOGR_ENABLE_DRIVER_TIGER:BOOL=ON \
    -DOGR_ENABLE_DRIVER_OPENFILEGDB:BOOL=ON \
    -DOGR_ENABLE_DRIVER_XLS:BOOL=OFF \
    -DGDAL_USE_FREEXL:BOOL=OFF \
    -DGDAL_USE_CURL:BOOL=OFF -DGDAL_USE_POSTGRESQL:BOOL=OFF \
    -DGDAL_USE_ZSTD:BOOL=OFF -DGDAL_USE_GEOTIFF:BOOL=OFF \
    -DPROJ_ROOT:PATH="$DEPS_PREFIX" || return 1
  # 只接受本次 DEPS_PREFIX 生成的 osgeo；绝不回退到系统旧绑定。
  mkdir -p "$PY_SITE"
  local marker="${PY_SITE}/qgis-gdal-python-disabled.txt"
  rm -f "$marker"
  rm -rf "$PY_SITE/osgeo"
  rm -f "$PY_SITE/gdal.py" "$PY_SITE/ogr.py" "$PY_SITE/osr.py" "$PY_SITE/gdalconst.py"
  local src=""
  for cand in "$DEPS_PREFIX/lib/python3.7/site-packages" \
              "$DEPS_PREFIX/lib64/python3.7/site-packages"; do
    if [[ -d "$cand/osgeo" ]]; then src="$cand"; break; fi
  done
  if [[ -z "$src" ]]; then
    echo "ERROR: 未找到本次构建的 GDAL Python 绑定(osgeo)，processing/grassprovider 会加载失败"
    return 1
  fi
  cp -a "$src/osgeo" "$PY_SITE/"
  for m in gdal.py ogr.py osr.py gdalconst.py; do
    [[ -f "$src/$m" ]] && cp -a "$src/$m" "$PY_SITE/"
  done
  LD_LIBRARY_PATH="$DEPS_PREFIX/lib:$DEPS_PREFIX/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    GDAL_EXPECTED_VERSION="$GDAL_VERSION" PYTHONPATH="$PY_SITE" python3 -c \
    'import os; from osgeo import gdal, ogr, osr; rel = gdal.VersionInfo("RELEASE_NAME"); assert os.environ["GDAL_EXPECTED_VERSION"] in rel or rel.startswith(os.environ["GDAL_EXPECTED_VERSION"]), rel; names = ("OpenFileGDB", "AVCBin", "UK .NTF", "TIGER"); assert all(ogr.GetDriverByName(n) for n in names), "directory driver missing"; print("osgeo ok", rel, "directory drivers ok")' \
    || { echo "ERROR: osgeo 导入失败、版本不匹配或目录型 OGR 驱动缺失（应为 ${GDAL_VERSION}）"; return 1; }
  printf '%s\n' "$GDAL_BUILD_SIG" > "$GDAL_BUILD_SIG_FILE"
  [[ -x "$DEPS_PREFIX/bin/gdalinfo" ]] || installed_lib libgdal.so
}
dep_spatialindex() {
  fetch_source SPATIALINDEX "spatialindex-src-${SPATIALINDEX_VERSION}.tar.gz" \
    "$SRC/spatialindex" CMakeLists.txt || return 1
  cmake_install spatialindex "$SRC/spatialindex" || return 1
  [[ -f "$DEPS_PREFIX/include/spatialindex/SpatialIndex.h" ]] || \
    installed_lib libspatialindex_c.so
}
dep_libzip() {
  fetch_source LIBZIP "libzip-${LIBZIP_VERSION}.tar.gz" \
    "$SRC/libzip" CMakeLists.txt || return 1
  cmake_install libzip "$SRC/libzip" -DENABLE_GNUTLS:BOOL=OFF \
    -DENABLE_OPENSSL:BOOL=OFF -DBUILD_DOC:BOOL=OFF -DBUILD_EXAMPLES:BOOL=OFF || return 1
  [[ -f "$DEPS_PREFIX/include/zip.h" ]] && installed_lib libzip.so
}
dep_exiv2() {
  fetch_source EXIV2 "exiv2-${EXIV2_VERSION}.tar.gz" \
    "$SRC/exiv2" CMakeLists.txt || return 1
  cmake_install exiv2 "$SRC/exiv2" \
    -DEXIV2_ENABLE_VIDEO:BOOL=OFF -DEXIV2_ENABLE_WEBREADY:BOOL=OFF \
    -DEXIV2_BUILD_SAMPLES:BOOL=OFF -DEXIV2_BUILD_EXIV2_COMMAND:BOOL=OFF || return 1
  [[ -f "$DEPS_PREFIX/include/exiv2/exiv2.hpp" ]] || installed_lib libexiv2.so
}

dep_qt() {
  fetch_source QT "$QT_TARBALL" "$SRC/qt" configure || return 1
  # Qt 5.15.2 在 GCC 11 下需要 <limits>（std::numeric_limits）。
  # 但 Qt 自带 zlib 的 .c 文件也会包含 qglobal.h，无条件插入会让 C 编译器
  # 报 "limits: No such file or directory"（本轮真实失败点 adler32.c）。
  # 只在 C++ 编译单元引入，并清理上一轮遗留的无条件插入。
  local qglobal="$SRC/qt/qtbase/src/corelib/global/qglobal.h"
  if [[ -f "$qglobal" ]]; then
    if [[ "$(sed -n '1p' "$qglobal")" == '#include <limits>' ]]; then
      tail -n +2 "$qglobal" > "$qglobal.tmp" && mv -f "$qglobal.tmp" "$qglobal"
    fi
    if ! grep -qF 'qgis-kylin-gcc11-limits' "$qglobal"; then
      {
        printf '%s\n' '/* qgis-kylin-gcc11-limits */' \
          '#if defined(__cplusplus)' '#include <limits>' '#endif'
        cat "$qglobal"
      } > "$qglobal.tmp"
      mv -f "$qglobal.tmp" "$qglobal"
    fi
  fi
  local b="$BUILD/qt"
  rm -rf "$b"; mkdir -p "$b"; cd "$b"
  # Qt configure 的编译测试完全不读 CPPFLAGS/LDFLAGS：pkg-config 返回的是
  # /usr/include /usr/lib64，而 xkbcommon / xcb-icccm 的头文件与库只在
  # sysroot 里，于是 "Checking for xkbcommon >= 0.5.0... no"、xcb 被禁用。
  # CPATH / LIBRARY_PATH 由编译器自身读取，会进入 configure 生成的每一个
  # try-compile，且不依赖 configure 是否接受 -I/-L 前缀参数。只指向已把
  # xcb/X11/xkbcommon 头文件与库私有化的 $DEPS_PREFIX，不引入系统头冲突。
  export CPATH="$DEPS_PREFIX/include${CPATH:+:$CPATH}"
  export LIBRARY_PATH="$DEPS_PREFIX/lib:$DEPS_PREFIX/lib64${LIBRARY_PATH:+:$LIBRARY_PATH}"
  log "  Qt configure 注入 CPATH=$CPATH"
  log "  Qt configure 注入 LIBRARY_PATH=$LIBRARY_PATH"
  # Qt 5.15.2 configure.json 实测：xcb 是 boolean（只有 -xcb / -no-xcb），
  # 不存在 -qt-xcb（上一轮报 "Invalid value given for boolean command line
  # option 'xcb'"）。-no-gtk / -no-glib / -no-cups / -no-pulseaudio / -no-alsa
  # 也不在 5.15.2 的合法选项表里，缺库的模块 configure 会自动禁用。
  # 保留经 configure.json 确认合法的 enum(-qt-*/system-*) 与 boolean 开关。
  if ! "$SRC/qt/configure" -opensource -confirm-license -release -shared \
    -prefix "$DEPS_PREFIX" \
    -nomake examples -nomake tests \
    -skip qtwebengine -skip qtdoc -skip qtwayland -skip qtconnectivity \
    -skip qtsensors -skip qtserialport -skip qtgamepad \
    -skip qtandroidextras -skip qtmacextras -skip qtwinextras \
    -skip qtpurchasing -skip qtcharts -skip qtdatavis3d \
    -skip qtnetworkauth -skip qtremoteobjects -skip qtscxml \
    -skip qtspeech -skip qtvirtualkeyboard \
    -qt-pcre -qt-doubleconversion -qt-harfbuzz \
    -qt-libpng -qt-libjpeg -qt-zlib \
    -system-freetype -fontconfig -openssl -no-icu \
    -xcb \
    -no-eglfs -no-directfb -no-linuxfb -no-kms \
    -no-compile-examples; then
    warn "  Qt configure 失败，config.log 尾部:"
    tail -n 80 "$b/config.log" 2>/dev/null || true
    return 1
  fi
  # -xcb 是显式 enable：若 xkbcommon / xcb-icccm 等 precondition 仍不满足，
  # configure 会直接 ERROR 而不是静默降级成「无 QPA 平台插件的 Qt」。
  # 把 QPA 段留档，便于确认 xcb 真的被启用。
  if [[ -f "$b/config.summary" ]]; then
    cp -f "$b/config.summary" "${REPORT_DIR}/qt-config.summary.txt"
    sed -n '/^QPA backends:/,/^Qt Sql:/p' "$b/config.summary" \
      | tee "${LOG}/qt-qpa-backends.log"
  fi
  make -j"$JOBS" || return 1
  make install || return 1
  # 产物门禁：configure 说 yes 不算数，必须真的编出 xcb 平台插件与 XcbQpa 库，
  # 且其运行库全部可解析。真机桌面 GUI 完全依赖这两个文件。
  local xcb_plugin="$DEPS_PREFIX/plugins/platforms/libqxcb.so" xcb_ldd
  if [[ ! -f "$xcb_plugin" ]]; then
    warn "  Qt 编完仍没有 libqxcb.so（xcb QPA 未启用），拒绝记为 OK"
    return 1
  fi
  if ! installed_lib libQt5XcbQpa.so; then
    warn "  Qt 缺 libQt5XcbQpa.so*（xcb 平台插件的运行库）"
    return 1
  fi
  xcb_ldd="$(ldd "$xcb_plugin" 2>&1 || true)"
  printf '%s\n' "$xcb_ldd" > "${LOG}/qt-xcb-plugin-ldd.txt"
  if grep -Eq '=>[[:space:]]+not found' <<<"$xcb_ldd"; then
    warn "  libqxcb.so 有未解析的运行库: $(grep -E '=>[[:space:]]+not found' <<<"$xcb_ldd" | tr '\n' ' ')"
    return 1
  fi
  log "  Qt xcb QPA 平台插件就绪: $xcb_plugin"
  [[ -x "$DEPS_PREFIX/bin/qmake" ]] && [[ -d "$DEPS_PREFIX/lib/cmake/Qt53DCore" ]]
}

dep_qwt() {
  fetch_source QWT "qwt-${QWT_VERSION}.tar.bz2" "$SRC/qwt" qwt.pro qwtconfig.pri || return 1
  qmake_ready || return 1
  cd "$SRC/qwt"
  "$DEPS_PREFIX/bin/qmake" qwt.pro -r CONFIG+=release || return 1
  make -j"$JOBS" || return 1
  # 实测 dep-qwt.log：qwtconfig.pri 的前缀行带空格且被注释，旧的
  # sed 's|^#\?QWT_INSTALL_PREFIX.*|...|' 没匹配上，qmake 仍用默认
  # /usr/local/qwt-$$QWT_VERSION，make install 报 "mkdir: 权限不够"。
  # QGIS cmake/FindQwt.cmake 只用 find_library(libqwt*) + find_path(qwt.h)，
  # 因此直接把编译产物复制到私有前缀，完全不调用 make install。
  mkdir -p "$DEPS_PREFIX/include/qwt" "$DEPS_PREFIX/lib"
  cp -f src/*.h "$DEPS_PREFIX/include/qwt/" || return 1
  cp -a lib/libqwt.so* "$DEPS_PREFIX/lib/" || return 1
  [[ -f "$DEPS_PREFIX/include/qwt/qwt.h" ]] && installed_lib libqwt.so
}

dep_qscintilla() {
  # 2.13.3 实测：顶层无 Qt4Qt5/，库工程是 src/qscintilla.pro
  fetch_source QSCINTILLA "QScintilla_src-${QSCINTILLA_VERSION}.tar.gz" \
    "$SRC/qscintilla" src/qscintilla.pro src/Qsci/qsciscintilla.h || return 1
  qmake_ready || return 1
  cd "$SRC/qscintilla/src"
  "$DEPS_PREFIX/bin/qmake" qscintilla.pro CONFIG+=release || return 1
  make -j"$JOBS" || return 1
  mkdir -p "$DEPS_PREFIX/include/Qsci" "$DEPS_PREFIX/lib" "$DEPS_PREFIX/share/sip/Qsci"
  cp -f Qsci/*.h "$DEPS_PREFIX/include/Qsci/" || return 1
  local so count=0
  while IFS= read -r -d '' so; do
    cp -a "$so" "$DEPS_PREFIX/lib/" || return 1
    count=$((count + 1))
  done < <(find "$SRC/qscintilla" -name 'libqscintilla2_qt5.so*' -print0)
  log "  QScintilla 复制共享库 $count 个"
  (( count > 0 )) || return 1
  # QGIS python bindings 需要 Qsci 的 .sip 文件
  cp -f "$SRC/qscintilla/Python/sip/"*.sip "$DEPS_PREFIX/share/sip/Qsci/" 2>/dev/null || true
  [[ -f "$DEPS_PREFIX/include/Qsci/qsciscintilla.h" ]]
}

dep_qca() {
  fetch_source QCA "qca-${QCA_VERSION}.tar.gz" "$SRC/qca" CMakeLists.txt || return 1
  qmake_ready || return 1
  cmake_install qca "$SRC/qca" \
    -DQt5_DIR:PATH="$DEPS_PREFIX/lib/cmake/Qt5" \
    -DQT4_BUILD:BOOL=OFF -DBUILD_TESTS:BOOL=OFF -DBUILD_TOOLS:BOOL=OFF \
    -DBUILD_PLUGINS:STRING=auto || return 1
  [[ -f "$DEPS_PREFIX/include/QtCrypto/QtCrypto" ]] || installed_lib libqca-qt5.so
}

dep_qtkeychain() {
  fetch_source QTKEYCHAIN "qtkeychain-${QTKEYCHAIN_VERSION}.tar.gz" \
    "$SRC/qtkeychain" CMakeLists.txt || return 1
  qmake_ready || return 1
  cmake_install qtkeychain "$SRC/qtkeychain" \
    -DQt5_DIR:PATH="$DEPS_PREFIX/lib/cmake/Qt5" \
    -DBUILD_WITH_QT6:BOOL=OFF -DBUILD_TESTING:BOOL=OFF \
    -DLIBSECRET_SUPPORT:BOOL=OFF -DBUILD_TRANSLATIONS:BOOL=OFF || return 1
  [[ -f "$DEPS_PREFIX/include/qt5keychain/keychain.h" ]] || \
    installed_lib libqt5keychain.so
}

dep_sip() {
  mkdir -p "$WHL_DIR" "$PY_SITE" "$DEPS_PREFIX/bin"
  fetch "$WHL_DIR/$SIP_WHEEL" "${SIP_URLS[@]}" || return 1
  fetch "$WHL_DIR/$PYQT_BUILDER_WHEEL" "${PYQT_BUILDER_URLS[@]}" || return 1
  # sip 6.7.5 / PyQt-builder 1.14.0 的 Requires-Dist（packaging / ply /
  # toml / setuptools）必须一并装进私有 PY_SITE：麒麟自带 packaging 没有
  # packaging/markers.py，第四轮就是这里让 `import sipbuild` 失败的。
  fetch "$WHL_DIR/$PACKAGING_WHEEL" "${PACKAGING_URLS[@]}" || return 1
  fetch "$WHL_DIR/$PLY_WHEEL" "${PLY_URLS[@]}" || return 1
  fetch "$WHL_DIR/$TOML_WHEEL" "${TOML_URLS[@]}" || return 1
  fetch "$WHL_DIR/$SETUPTOOLS_WHEEL" "${SETUPTOOLS_URLS[@]}" || return 1
  # pip --target 把 sipbuild / pyqtbuild 与 dist-info 装进私有 PY_SITE，
  # 不写 /usr、不需要 sudo。刻意不走 PEP517：sipbuild/api.py 没有
  # prepare_metadata_for_build_wheel，pip 20.2.2 会直接报错。
  python3 -m pip install --no-cache-dir --no-deps --upgrade --target "$PY_SITE" \
    "$WHL_DIR/$SIP_WHEEL" "$WHL_DIR/$PYQT_BUILDER_WHEEL" \
    "$WHL_DIR/$PACKAGING_WHEEL" "$WHL_DIR/$PLY_WHEEL" \
    "$WHL_DIR/$TOML_WHEEL" "$WHL_DIR/$SETUPTOOLS_WHEEL" || return 1
  # QGIS cmake/FindSIP.cmake 的 SIP>=5 分支 FIND_PROGRAM(sip-build)，
  # cmake/SIPMacros.cmake 也直接调 sip-build，必须在 $DEPS_PREFIX/bin 里。
  # 更关键的是 pyqtbuild.builder.QmakeBuilder：make install 的 distinfo
  # 目标会调用 sip-distinfo，且它按 "当前 sip-* 前端所在目录" 定位该命令。
  # 第六轮只生成了 sip-build / sip-install，$DEPS_PREFIX/bin 里没有
  # sip-distinfo -> make install 返回 2（日志被 sipbuild 吞掉，只留一行）。
  # 因此在这里把全套 sip-* 前端都生成到同一目录。
  python3 - "$DEPS_PREFIX/bin" <<'PY'
import os
import sys

out = sys.argv[1]
tools = {
    'sip-build': 'sipbuild.tools.build',
    'sip-install': 'sipbuild.tools.install',
    'sip-distinfo': 'sipbuild.distinfo.main',
    'sip-module': 'sipbuild.module.main',
    'sip-sdist': 'sipbuild.tools.sdist',
    'sip-wheel': 'sipbuild.tools.wheel',
}
for name, mod in tools.items():
    path = os.path.join(out, name)
    with open(path, 'w', encoding='utf-8') as f:
        f.write('#!/usr/bin/env bash\n')
        f.write("exec python3 -c 'import sys; from %s import main; sys.exit(main())' \"$@\"\n" % mod)
    os.chmod(path, 0o755)
    print('wrapper', name)
PY
  # 必须严格短路：run_dep 在 if 子 shell 里调用，set -e 不会中止函数体，
  # 上一轮这里 import 失败却仍返回 0，把不可用的 SIP 记成了 OK。
  PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" SIP_EXPECTED="$SIP_VERSION" python3 -c \
    'import os, sipbuild, pyqtbuild, packaging, ply, toml, setuptools; from sipbuild.version import SIP_VERSION_STR; assert SIP_VERSION_STR == os.environ["SIP_EXPECTED"], SIP_VERSION_STR; print("SIP", SIP_VERSION_STR)' || return 1
  [[ -x "$DEPS_PREFIX/bin/sip-build" ]] || return 1
}

# QGIS 3.34 桌面插件（MetaSearch / processing / grassprovider 等）运行期依赖的
# 纯 Python 第三方包。正常发行版里这些由系统 RPM（python3-pygments / python3-yaml
# / python3-owslib ...）提供，但本自包含构建把 Python 路径只指向私有
# site-packages（$DEPS_PREFIX/lib/python3.7/site-packages，见 30-build-qgis.sh 的
# /usr/bin wrapper 与 rpmbuild 阶段 cp -a python3.7），目标机系统 site-packages
# 并不在路径内。因此 pygments / PyYAML 这类插件依赖必须随依赖前缀一起打包，否则
# 真机打开 QGIS 时插件加载失败：
#   2026-11-15 真机反馈
#     ModuleNotFoundError: No module named 'pygments'  (MetaSearch)
#     ModuleNotFoundError: No module named 'yaml'     (processing / grassprovider)
# 版本全部钉死到仍支持 Python 3.7 的最后版本（requests 2.32+ / urllib3 2.2+ /
# pygments 2.18+ 已要求 3.8，故走低版本线），并显式钉住它们会拉取的传递依赖，
# 避免 pip 解析到不支持 3.7 的新版本。
# 把一组 requirements 装进私有 site-packages：先试清华 PyPI 镜像，失败回退官方。
pip_install_reqs() {
  local reqfile="$1"
  if python3 -m pip install --no-cache-dir --disable-pip-version-check \
        --target "$PY_SITE" -r "$reqfile" \
        -i https://pypi.tuna.tsinghua.edu.cn/simple >/dev/null 2>&1; then
    return 0
  fi
  log "  PyPI 镜像失败，回退官方 PyPI"
  python3 -m pip install --no-cache-dir --disable-pip-version-check \
        --target "$PY_SITE" -r "$reqfile"
}

dep_python_runtime() {
  log "== 安装运行期 Python 第三方包到私有 site-packages =="
  mkdir -p "$PY_SITE"

  # --- 必须项：QGIS 桌面插件（MetaSearch / processing / grassprovider 等）
  # 加载时的硬依赖。正常发行版由系统 RPM（python3-pygments / python3-yaml /
  # python3-owslib / python3-psycopg2 ...）提供，但本自包含构建只把 Python 路径
  # 指向私有 site-packages（$DEPS_PREFIX/lib/python3.7/site-packages），目标机
  # 系统 site-packages 不在路径内，因此这些包必须随依赖前缀一起打包，否则真机
  # 打开 QGIS 时插件加载失败（2026-11-15 真机逐个反馈补齐）：
  #   No module named 'pygments'  (MetaSearch)
  #   No module named 'yaml'      (processing / grassprovider)
  #   No module named 'osgeo'     (processing / grassprovider, 见 dep_gdal)
  #   No module named 'psycopg2'  (processing / grassprovider, GdalUtils.py)
  #   numpy / owslib / lxml        (processing 算法链 / MetaSearch CSW)
  # 均为带预编译 wheel 的包（numpy / psycopg2-binary / lxml / owslib），版本钉死到
  # 仍支持 Python 3.7 的最后版本。psycopg2-binary 自带 libpq，免运行期依赖系统 pg。
  local reqs
  reqs="$(mktemp -t qgis-pyrt-XXXXXX.txt)"
  cat > "$reqs" <<'REQ'
pygments==2.17.2
PyYAML==6.0.1
requests==2.31.0
urllib3==1.26.18
idna==3.4
charset-normalizer==3.1.0
certifi==2023.7.22
jinja2==3.1.2
MarkupSafe==2.1.5
six==1.16.0
pytz==2023.3.0
python-dateutil==2.8.2
numpy==1.21.6
psycopg2-binary==2.9.9
owslib==0.28.0
lxml==4.9.3
REQ
  pip_install_reqs "$reqs" || { rm -f "$reqs"; return 1; }
  rm -f "$reqs"
  # 严格门禁：任一缺失即视为依赖未完成，禁止进入打包阶段（与 dep_sip 同口径）。
  # 注入 deps lib 路径，确保 psycopg2-binary 自带 libpq 与 osgeo 的 libgdal 可解析。
  LD_LIBRARY_PATH="$DEPS_PREFIX/lib:$DEPS_PREFIX/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c \
    'import pygments, yaml, requests, jinja2, markupsafe, six, pytz, dateutil, urllib3, idna, certifi, numpy, psycopg2, owslib, lxml; print("py-runtime ok")' \
    || return 1
  log "  必须项就绪: pygments/PyYAML/requests/jinja2/numpy/psycopg2/owslib/lxml ..."
}

# PyQt5 5.15.6 sdist 只生成 bindings，不提供 PyQt5.sip 扩展模块
# （Requires-Dist: PyQt5-sip>=12.8,<13；PyQt-builder 1.14.0 设 abi=12.11）。
install_pyqt5_sip() {
  local whl="$WHL_DIR/$PYQT5_SIP_WHEEL"
  fetch "$whl" "${PYQT5_SIP_URLS[@]}" || return 1
  python3 - "$whl" "$PY_SITE" <<'PY' || return 1
import sys
import zipfile

whl, dest = sys.argv[1], sys.argv[2]
found = []
with zipfile.ZipFile(whl) as z:
    for name in z.namelist():
        if name.startswith('PyQt5/') and name.endswith('.so'):
            z.extract(name, dest)
            found.append(name)
print('PyQt5.sip:', ', '.join(found))
sys.exit(0 if found else 1)
PY
}

# QGIS cmake/PyQtMacros.cmake 需要 pyrcc5（把 .qrc 编成 .py）。
# pyrcc5 必须由 sip-install（去掉 --no-tools）从源码对系统 Qt 编译——这样生成的
# pyrcc.abi3.so 与系统 libQt5Core.so.5 / libstdc++ 符号版本匹配，可正常加载。
# 之前用过 PyQt5 wheel 里的预编译 pyrcc.abi3.so，但它把 operator delete 等符号
# 版本化成了 Qt_5，在系统 Qt 下报 “symbol _ZdlPvm version Qt_5 not defined”，
# 且靠 LD_LIBRARY_PATH 换 Qt 运行库无法修复（operator delete 本就不是 Qt 符号）。
# 本函数只做兜底：若源码构建未生成 wrapper，则手写一个调用 PyQt5.pyrcc_main 的脚本。
install_pyqt5_tools() {
  if [[ -x "$DEPS_PREFIX/bin/pyrcc5" ]] && \
     PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c 'import PyQt5.pyrcc_main' >/dev/null 2>&1; then
    return 0
  fi
  if [[ -f "$PY_SITE/PyQt5/pyrcc_main.py" ]]; then
    cat > "$DEPS_PREFIX/bin/pyrcc5" <<'EOF'
#!/usr/bin/env python3
from PyQt5.pyrcc_main import main
main()
EOF
    chmod 755 "$DEPS_PREFIX/bin/pyrcc5"
  fi
}

pyqt5_ready() {
  local m so
  for m in QtCore QtGui QtWidgets QtNetwork QtXml QtSql QtSvg QtPrintSupport QtTest; do
    so="$(find "$PY_SITE/PyQt5" -maxdepth 1 -name "${m}*.so" -print -quit)"
    [[ -n "$so" ]] || return 1
  done
  [[ -f "$PY_SITE/PyQt5/bindings/QtCore/QtCoremod.sip" ]] || return 1
  ls "$PY_SITE"/PyQt5-*.dist-info/METADATA >/dev/null 2>&1 || return 1
  [[ -x "$DEPS_PREFIX/bin/pyrcc5" ]] || return 1
  PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c \
    'import PyQt5.pyrcc_main' >/dev/null 2>&1 || return 1
  # 必须确认绑定实际链接的 Qt 就是钉死版本；否则运行期仍会报告系统 Qt 5.15.2。
  pyqt5_qt_version_ok || return 1
  PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c \
    'from PyQt5 import QtCore; print("PyQt5", QtCore.PYQT_VERSION_STR, "Qt", QtCore.QT_VERSION_STR)'
}

dep_pyqt5() {
  fetch_source PYQT5 "PyQt5-${PYQT5_VERSION}.tar.gz" "$SRC/pyqt5" \
    pyproject.toml project.py sip/QtCore/QtCoremod.sip || return 1
  qmake_ready || return 1
  if ! PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c \
       'import sipbuild, pyqtbuild; from sipbuild.version import SIP_VERSION_STR' >/dev/null 2>&1; then
    warn "  SIP6/PyQt-builder 未就绪（dep_sip 必须先成功）"
    return 1
  fi
  mkdir -p "$PY_SITE/PyQt5" "$DEPS_PREFIX/bin" "$BUILD/pyqt5"
  # 先补齐 PyQt5.sip。若上一轮 sip-install 已把 35 个绑定装好，就不必再
  # 花约 40 分钟重新生成/编译一遍（缓存目录在 runner 上是持久化的）。
  install_pyqt5_sip || return 1
  install_pyqt5_tools || return 1
  if pyqt5_ready; then
    log "  PyQt5 产物已完整（含 PyQt5.sip / pyrcc5），跳过重复编译"
    return 0
  fi
  cd "$SRC/pyqt5"
  # PyQt5 的复合模块 Qt 会 %Include 所有子模块 .sip，但 project.py 只给
  # QtCore 追加了 WS_X11 平台 tag。生成器在 Qt 模块里解析 qprocess.sip 的
  # %If (WS_X11 || WS_MACX) 时报 "'Q_PID' is undefined"（Gentoo bug 904834，
  # sip 6.7.7+ 尤其容易触发）。给所有 bindings 补上平台 tag，幂等且符合
  # Linux/X11 语义；上游结构变化时只告警、不阻断构建。
  python3 - "$SRC/pyqt5/project.py" <<'PY'
import sys
path = sys.argv[1]
with open(path, encoding='utf-8') as f:
    src = f.read()
needle = "        self.bindings['QtCore'].tags.append(plattag)\n"
marker = 'QGIS_KYLIN_PLATFORM_TAG'
if marker in src:
    print('平台 tag 补丁已存在')
elif needle not in src:
    print('WARN: project.py 注入点变化，跳过平台 tag 补丁')
else:
    extra = (
        "        # QGIS_KYLIN_PLATFORM_TAG: Qt 复合模块同样 %Include 了带\n"
        "        # WS_X11 条件的 .sip，需要平台 tag 才能定义 Q_PID 等类型。\n"
        "        for _b in self.bindings.values():\n"
        "            if plattag not in _b.tags:\n"
        "                _b.tags.append(plattag)\n")
    with open(path, 'w', encoding='utf-8') as f:
        f.write(src.replace(needle, needle + extra, 1))
    print('已给所有 bindings 注入平台 tag')
PY
  # PyQt5 5.15.6 的 .sip 是 SIP5/6 语法，configure.py 的 SIP4 分支会在
  # "Generating the C++ source for the QtCore module..." 静默中止。
  # 走 sdist 自带的 pyproject.toml（build-backend=sipbuild.api）对应的 CLI：
  #   --target-dir / --scripts-dir / --build-dir 来自 sipbuild/project.py
  #   --qmake / --jobs                          来自 pyqtbuild/builder.py
  #   --confirm-license / --qt-shared / --no-* 来自 sdist 的 project.py
  # 安装后 $PY_SITE 里会有 PyQt5/*.so、PyQt5/bindings/*.sip、
  # PyQt5-5.15.6.dist-info/METADATA —— 正是 QGIS FindPyQt5.cmake 需要的布局。
  PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" \
    "$DEPS_PREFIX/bin/sip-install" \
      --confirm-license --qt-shared \
      --qmake="$DEPS_PREFIX/bin/qmake" \
      --target-dir="$PY_SITE" \
      --scripts-dir="$DEPS_PREFIX/bin" \
      --build-dir="$BUILD/pyqt5" \
      --jobs="$JOBS" \
      --no-designer-plugin --no-qml-plugin \
      --no-dbus-python || return 1
  # QGIS cmake/FindPyQt5.cmake 的 SIP>=5 分支 FIND_PROGRAM(pyuic5)；
  # 现在 sip-install 会正常构建 tools，uic 包与 wrapper 只作兜底。
  if [[ ! -d "$PY_SITE/PyQt5/uic" && -d "$SRC/pyqt5/pyuic/uic" ]]; then
    cp -a "$SRC/pyqt5/pyuic/uic" "$PY_SITE/PyQt5/" || return 1
  fi
  if [[ ! -x "$DEPS_PREFIX/bin/pyuic5" ]]; then
    cat > "$DEPS_PREFIX/bin/pyuic5" <<'EOF'
#!/usr/bin/env python3
from PyQt5.uic.pyuic import main
main()
EOF
    chmod 755 "$DEPS_PREFIX/bin/pyuic5"
  fi
  install_pyqt5_sip && install_pyqt5_tools && pyqt5_ready
}

dep_qsci_py() {
  # QGIS 3.34 的 python/gui/gui.sip.in 里有一行无条件的
  #   %Import ${QSCI_SIP_MOD_NAME}      →  Qsci/qscimod5.sip
  # 而 SIP6 + sip-build 分支并不会把 QSCI_SIP_DIR 传给 sip-build
  # （cmake/SIPMacros.cmake 只在 SIP4/SIP5 分支用了 SIP_EXTRA_OPTIONS），
  # sip-build 只会传 --include-dir=${PYQT_SIP_DIR}（= PyQt5/bindings）。
  # 所以必须把 QScintilla 的 Python 绑定真的装进 PyQt5 包：
  #   $PY_SITE/PyQt5/Qsci*.so
  #   $PY_SITE/PyQt5/bindings/Qsci/qscimod5.sip
  # 实测 run 59：gui 绑定生成直接 'Qsci/qscimod5.sip' could not be found。
  # 只塞 .sip 文件不做模块，PyQGIS 运行期 import qgis.gui 仍会失败，故不取。
  fetch_source QSCINTILLA "QScintilla_src-${QSCINTILLA_VERSION}.tar.gz" \
    "$SRC/qscintilla" Python/project.py Python/pyproject-qt5.toml \
    src/qscintilla.pro || return 1
  qmake_ready || return 1
  if ! pyqt5_ready; then
    warn "  PyQt5 未就绪，无法构建 QScintilla Python 绑定"
    return 1
  fi
  # external-lib 模式：源码包里没有 src/，链接已装好的 QScintilla。
  # project.py 会读 --qsci-* 这三个目录，并用 QMAKEFEATURES 找
  # qscintilla2.prf（其中 INCLUDEPATH/LIBS 用 $$[QT_INSTALL_*]，即私有 Qt）。
  cd "$SRC/qscintilla/Python" || return 1
  cp -f pyproject-qt5.toml pyproject.toml || return 1
  mkdir -p "$BUILD/qsci"
  PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" \
    "$DEPS_PREFIX/bin/sip-install" \
      --qmake="$DEPS_PREFIX/bin/qmake" \
      --target-dir="$PY_SITE" \
      --build-dir="$BUILD/qsci" \
      --jobs="$JOBS" \
      --qsci-include-dir="$DEPS_PREFIX/include" \
      --qsci-library-dir="$DEPS_PREFIX/lib" \
      --qsci-features-dir="$SRC/qscintilla/src/features" || return 1
  if ! find "$PY_SITE/PyQt5" -maxdepth 1 -name 'Qsci*.so' -print -quit | grep -q .; then
    warn "  未生成 PyQt5/Qsci*.so"
    return 1
  fi
  if [[ ! -f "$PY_SITE/PyQt5/bindings/Qsci/qscimod5.sip" ]]; then
    warn "  未安装 PyQt5/bindings/Qsci/qscimod5.sip（QGIS gui.sip 找不到）"
    return 1
  fi
  PYTHONPATH="$PY_SITE${PYTHONPATH:+:$PYTHONPATH}" python3 -c \
    'from PyQt5 import Qsci; print("PyQt5.Qsci", Qsci.QSCINTILLA_VERSION_STR)'
}

for pair in "geos:dep_geos" "proj:dep_proj" "spatialindex:dep_spatialindex" \
            "libzip:dep_libzip" "exiv2:dep_exiv2" "swig:dep_swig" \
            "gdal_py:dep_gdal" \
            "qt:dep_qt" "qwt:dep_qwt" "qscintilla:dep_qscintilla" \
            "qca:dep_qca" "qtkeychain:dep_qtkeychain" \
            "sip:dep_sip" "pyqt5:dep_pyqt5" "qsci_py:dep_qsci_py" \
            "python_runtime2:dep_python_runtime"; do
  run_dep "${pair%%:*}" "${pair##*:}"
done

# --- 汇总 ------------------------------------------------------------------
python3 - "$REPORT_DIR" "$DEPS_PREFIX" "$STATUS_FILE" \
  "${GCC_LIBDIR:-NOT_FOUND}" "$PY_SITE" \
  "${FAILURES[@]+"${FAILURES[@]}"}" <<'PY'
import datetime, glob, json, os, sys
rep, prefix, status_file, gcc_lib, py_site = sys.argv[1:6]
fails = sys.argv[6:]
status = {}
for line in open(status_file, encoding='utf-8'):
    parts = line.strip().split('\t')
    if len(parts) == 2:
        status[parts[0]] = parts[1]
xcb_plugin = os.path.join(prefix, 'plugins', 'platforms', 'libqxcb.so')
xcb_qpa = any(glob.glob(os.path.join(prefix, 'lib', 'libQt5XcbQpa.so*')))
xcb_ok = os.path.isfile(xcb_plugin) and xcb_qpa
if not xcb_ok and not fails:
    fails = ['qt_xcb_platform_plugin']
data = {
    'generated_at': datetime.datetime.utcnow().isoformat() + 'Z',
    'deps_prefix': prefix,
    'gcc_runtime_libdir': gcc_lib,
    'python_site': py_site,
    'status': status,
    'xcb_platform_plugin': os.path.isfile(xcb_plugin),
    'xcb_qpa_library': bool(xcb_qpa),
    'failures': fails,
    'verdict': 'PASS' if not fails else 'FAIL',
}
with open(os.path.join(rep, 'deps-manifest.json'), 'w', encoding='utf-8') as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
print(json.dumps(data, ensure_ascii=False, indent=2))
PY

verify_hard_versions() {
  local qmake_out gdal_out
  qmake_out="$("$DEPS_PREFIX/bin/qmake" -v 2>&1 || true)"
  gdal_out="$(LD_LIBRARY_PATH="$DEPS_PREFIX/lib:$DEPS_PREFIX/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$DEPS_PREFIX/bin/gdalinfo" --version 2>&1 || true)"
  {
    printf '%s\n' '--- qmake -v ---'
    printf '%s\n' "$qmake_out"
    printf '%s\n' '--- gdalinfo --version ---'
    printf '%s\n' "$gdal_out"
  } > "${REPORT_DIR}/hard-version-check.txt"
  grep -Eq 'Qt version 5\.15\.13' <<<"$qmake_out" || {
    warn "硬性版本产物校验失败：qmake 不是 Qt 5.15.13：${qmake_out//$'\n'/ | }"
    return 1
  }
  grep -Eq 'GDAL 3\.9\.3' <<<"$gdal_out" || {
    warn "硬性版本产物校验失败：gdalinfo 不是 GDAL 3.9.3：${gdal_out//$'\n'/ | }"
    return 1
  }
  info "硬性版本产物校验通过：Qt 5.15.13 / GDAL 3.9.3"
}
if (( ${#FAILURES[@]} > 0 )); then
  die "依赖构建失败: ${FAILURES[*]}（完整日志见 dep-*.log）"
fi
if [[ ! -f "$DEPS_PREFIX/plugins/platforms/libqxcb.so" ]]; then
  die "依赖构建完成但缺 xcb 平台插件（真机桌面 GUI 不可用），见 deps-manifest.json / dep-qt.log"
fi
verify_hard_versions || die "硬性版本校验失败，拒绝继续构建 QGIS；证据见 ${REPORT_DIR}/hard-version-check.txt"
info "BUILD DEPS PASS —— 全部依赖已安装到 $DEPS_PREFIX"
