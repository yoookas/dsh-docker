#!/bin/sh
# 构建期执行：用 rustup 安装 Rust 工具链（stable，含 cargo / rustc / rustfmt / clippy）。
#
# 上游 devtools 变体不含 Rust，所以这里自己装。版本由 Dockerfile 的
# ARG RUST_VERSION 指定（stable 或具体版本号，如 1.101.0）。
# 默认走国内镜像 rsproxy.cn；要官方源就传 RUSTUP_DIST_SERVER / RUSTUP_UPDATE_ROOT
# 覆盖（rustup 自己认这两个环境变量）。
set -eu

RUST_VERSION="${RUST_VERSION:-stable}"
RUSTUP_DIST_SERVER="${RUSTUP_DIST_SERVER:-https://rsproxy.cn}"
RUSTUP_UPDATE_ROOT="${RUSTUP_UPDATE_ROOT:-https://rsproxy.cn/rustup}"

log() { printf '[install-rust] %s\n' "$*"; }

# ── 架构映射：uname -m → Rust 官方 target triple ───────────────────────
case "$(uname -m)" in
  x86_64|amd64)        triple=x86_64-unknown-linux-gnu ;;
  aarch64|arm64)       triple=aarch64-unknown-linux-gnu ;;
  *)
    echo "[install-rust] 错误：不支持的架构 $(uname -m)" >&2
    exit 1
    ;;
esac

export RUSTUP_HOME="${RUSTUP_HOME:-/root/.rustup}"
export CARGO_HOME="${CARGO_HOME:-/root/.cargo}"
export RUSTUP_DIST_SERVER RUSTUP_UPDATE_ROOT

log "目标版本：${RUST_VERSION}（${triple}）"
log "RUSTUP_HOME=${RUSTUP_HOME} CARGO_HOME=${CARGO_HOME}"

# ── 已装且版本一致就跳过（重复构建/缓存命中时省一次下载）──────────────
if [ -x "${CARGO_HOME}/bin/cargo" ]; then
  if [ "$RUST_VERSION" = stable ] || [ "$RUST_VERSION" = beta ] || [ "$RUST_VERSION" = nightly ]; then
    log "已安装 $("${CARGO_HOME}/bin/cargo" --version 2>/dev/null | head -n 1 || true)（${RUST_VERSION} 频道随上游），跳过安装"
    exit 0
  fi
  have="$("${CARGO_HOME}/bin/cargo" --version 2>/dev/null | awk '{print $2}' || true)"
  if [ "$have" = "${RUST_VERSION#v}" ]; then
    log "已安装 cargo ${have}，跳过安装"
    exit 0
  fi
fi

# ── 装 rustup-init（官方脚本依赖 /tmp 与交互，直接下二进制更可控）──────
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

init="${tmp}/rustup-init"
fetch() { # url out
  if command -v curl >/dev/null 2>&1; then
    # --retry-all-errors 才会重试 SSL timeout / 连接重置这类错误
    curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors \
      --connect-timeout 15 --max-time 300 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --tries=5 --timeout=30 -O "$2" "$1"
  else
    return 1
  fi
}

log "下载 rustup-init（${triple}）"
fetch "${RUSTUP_UPDATE_ROOT}/dist/${triple}/rustup-init" "$init" \
  || { echo '[install-rust] 错误：下载 rustup-init 失败' >&2; exit 1; }
chmod +x "$init"

# ── 安装：--no-modify-path，PATH 由 Dockerfile 管 ──────────────────────
# rustup 下载有连接重置，重试几次（镜像站偶发抖动）；成功后不再重试
ok=0
for attempt in 1 2 3; do
  if "$init" -y --no-modify-path --default-toolchain "${RUST_VERSION}" --profile minimal; then
    ok=1
    break
  fi
  log "rustup 安装失败（第 ${attempt} 次），10 秒后重试"
  sleep 10
done
[ "$ok" = 1 ] || { echo '[install-rust] 错误：rustup 安装失败' >&2; exit 1; }

# 常用组件：格式化（rustfmt）与 lint（clippy）
"${CARGO_HOME}/bin/rustup" component add rustfmt clippy \
  || echo '[install-rust] 警告：rustfmt/clippy 安装失败（工具链仍可用）' >&2

# rustup 的代理都在 ${CARGO_HOME}/bin，软链进 /usr/local/bin（默认 PATH），SSH 登录即可用
mkdir -p /usr/local/bin
for bin in cargo rustc rustup rustfmt cargo-clippy clippy-driver; do
  [ -e "${CARGO_HOME}/bin/${bin}" ] && ln -sf "${CARGO_HOME}/bin/${bin}" "/usr/local/bin/${bin}"
done
[ -e "${CARGO_HOME}/bin/clippy" ] && ln -sf "${CARGO_HOME}/bin/clippy" /usr/local/bin/clippy

# ── Cargo 国内镜像源：写进 ${CARGO_HOME}/config.toml，所有项目自动走镜像 ──
# 用 sparse 协议（git 协议在 rsproxy 上会被拒绝/超时）。
# 官方源：构建时传 --build-arg CARGO_MIRROR_OFF=1，或删掉这个文件。
# 注意：Cargo 不支持用环境变量做 [source] 替换，只能写配置文件。
if [ "${CARGO_MIRROR_OFF:-0}" != '1' ]; then
  cat > "${CARGO_HOME}/config.toml" <<'CARGO_CFG'
[source.crates-io]
replace-with = "rsproxy-sparse"

[source.rsproxy-sparse]
registry = "sparse+https://rsproxy.cn/index/"
CARGO_CFG
  log "已写入 Cargo 镜像源配置：${CARGO_HOME}/config.toml（rsproxy.cn）"
fi

log "安装完成：$("${CARGO_HOME}/bin/cargo" --version 2>&1)"
log "rustc：$("${CARGO_HOME}/bin/rustc" --version 2>&1)"
