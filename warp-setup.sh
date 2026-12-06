#!/usr/bin/env bash
# =============================================================================
#  warp-setup.sh — Cloudflare WARP (MASQUE) как системный туннель
#
#  Ставит usque (реализация WARP по MASQUE) как полноценный системный туннель:
#  TUN-интерфейс, маршрут по умолчанию, DNS через туннель, вотчдог с fail-open,
#  polkit-разрешение и (на Omarchy) тумблер WARP в панели сети.
#
#  Проверено на: Omarchy / Arch Linux (systemd, systemd-resolved).
#  Должно работать на любом Arch-подобном дистрибутиве и на других
#  systemd-дистрибутивах (Debian/Ubuntu/Fedora) при наличии systemd-resolved.
#  Не работает без systemd.
#
#  Использование:
#     sudo ./warp-setup.sh                 # установить / обновить
#     sudo ./warp-setup.sh --sni DOMAIN    # свой SNI для обхода DPI
#     sudo ./warp-setup.sh --no-panel      # без тумблера в панели Omarchy
#     sudo ./warp-setup.sh --with-fallback # + экспериментальный DPI-fallback (выкл.)
#     sudo ./warp-setup.sh --uninstall     # удалить всё
#     ./warp-setup.sh --check              # только диагностика (без root)
#
#  Безопасность: всё, что меняется в сети, привязано к интерфейсу warp0.
#  Если туннель не поднялся, маршруты не добавляются; маршрут и DNS
#  откатываются за ~5 секунд. Скрипт идемпотентен: повторный запуск = обновление.
# =============================================================================
set -euo pipefail

USQUE_VER="4.2.1"
BYEDPI_VER="0.17.3"
BYEDPI_SHA_X86_64="98f73c32eacb571ebd88d790f6376ed9e70f02d44c1fe862472ecea75cd7117d"
ZAPRET_VER="72.13"
ZAPRET_SHA_X86_64="25c74e6c5f48963fa244c2955e76694a07c39447245a0457e2efdc74b3317e68"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PANEL="auto"
FALLBACK=0
UNINSTALL=0
CHECK=0
SNI_ARG=""

log()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33m!!  %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m!!  %s\033[0m\n' "$*" >&2; exit 1; }

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --uninstall)     UNINSTALL=1 ;;
    --no-panel)      PANEL="no" ;;
    --with-fallback) FALLBACK=1 ;;
    --check)         CHECK=1 ;;
    --sni)           shift; SNI_ARG="${1:-}" ;;
    -h|--help)       usage; exit 0 ;;
    *) die "неизвестный аргумент: $1 (см. --help)" ;;
  esac
  shift
done

# ---------------------------------------------------------------- окружение --
if [ -r /etc/os-release ]; then
  # shellcheck source=/dev/null
  . /etc/os-release
fi
ARCH="$(uname -m)"
TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || echo "$HOME")"

PM=""
for c in pacman apt-get dnf; do command -v "$c" >/dev/null 2>&1 && { PM="$c"; break; }; done

have() { command -v "$1" >/dev/null 2>&1; }

pkg_install() {  # пакеты по именам Arch; для apt/dnf — свой набор
  case "$PM" in
    pacman)  pacman -S --needed --noconfirm "$@" ;;
    apt-get) apt-get update -qq && apt-get install -y curl unzip tar openssl iproute2 nftables systemd-resolved ;;
    dnf)     dnf install -y curl unzip tar openssl iproute nftables systemd-resolved ;;
    *)       die "неизвестный пакетный менеджер; установи вручную: curl unzip tar openssl iproute2" ;;
  esac
}

check_env() {
  log "дистрибутив: ${PRETTY_NAME:-неизвестно} · arch=$ARCH · pkg=$PM"
  have systemctl || die "нужен systemd"
  systemctl --version >/dev/null 2>&1 || die "systemctl не отвечает"
  if systemctl is-active --quiet systemd-resolved; then
    log "systemd-resolved: активен"
  else
    warn "systemd-resolved не активен — DNS через туннель (per-link) работать не будет."
    warn "Включи: sudo systemctl enable --now systemd-resolved (или ставь раздел DNS вручную)."
  fi
  for t in curl tar unzip openssl ip logger; do
    have "$t" || warn "нет $t — будет поставлен"
  done
  if [ "$ARCH" != "x86_64" ]; then
    warn "архитектура $ARCH: usque поддержан, но byedpi/zapret — только x86_64/aarch64."
  fi
}

if [ "$CHECK" -eq 1 ]; then
  check_env
  echo "---"
  for t in curl tar unzip openssl ip resolvectl logger nft systemd-resolve; do
    printf '%-16s %s\n' "$t" "$(command -v "$t" 2>/dev/null || echo 'НЕТ')"
  done
  exit 0
fi

[ "$(id -u)" -eq 0 ] || die "запусти через sudo (нужен root)"

# ------------------------------------------------------------------ download --
fetch() {  # url dest — падает при ошибке
  curl -fsSL --retry 3 --connect-timeout 15 -m 300 -o "$2" "$1" \
    || die "не удалось скачать: $1"
}

fetch_soft() { curl -fsSL --retry 2 --connect-timeout 15 -m 300 -o "$2" "$1"; }

ensure_deps() {
  local missing=0 t
  for t in curl tar unzip openssl ip logger; do have "$t" || missing=1; done
  if [ "$missing" -eq 1 ]; then
    log "ставлю недостающие пакеты через $PM"
    pkg_install curl unzip tar openssl iproute2 || die "не удалось поставить зависимости"
  fi
}

sha_ok() {  # file expected
  local got; got="$(sha256sum "$1" | awk '{print $1}')"
  [ "$got" = "$2" ] || die "не совпала контрольная сумма: $1"
}

usque_arch() { case "$ARCH" in x86_64) echo amd64;; aarch64) echo arm64;; *) die "нет сборки usque для $ARCH";; esac; }

download_tools() {
  local ua; ua="$(usque_arch)"

  log "скачиваю usque $USQUE_VER ($ua)"
  fetch "https://github.com/Diniboy1123/usque/releases/download/v${USQUE_VER}/usque_${USQUE_VER}_linux_${ua}.zip" "$WORK/usque.zip"
  fetch "https://github.com/Diniboy1123/usque/releases/download/v${USQUE_VER}/checksums.txt" "$WORK/usque.sha"
  local want; want="$(awk -v f="usque_${USQUE_VER}_linux_${ua}.zip" '$2==f {print $1}' "$WORK/usque.sha")"
  [ -n "$want" ] || die "нет контрольной суммы для usque_${USQUE_VER}_linux_${ua}.zip"
  sha_ok "$WORK/usque.zip" "$want"
  unzip -oq "$WORK/usque.zip" -d "$WORK/usque" && chmod +x "$WORK/usque/usque"
  install -m 0755 "$WORK/usque/usque" /usr/local/bin/usque

  log "скачиваю byedpi $BYEDPI_VER (нужен для регистрации в сетях с DPI)"
  local ba; case "$ARCH" in x86_64) ba=x86_64;; aarch64) ba=aarch64;; *) ba="" ;; esac
  if [ -n "$ba" ]; then
    local bver="${BYEDPI_VER#0.}"
    if fetch_soft "https://github.com/hufrea/byedpi/releases/download/v${BYEDPI_VER}/byedpi-${bver}-${ba}.tar.gz" "$WORK/byedpi.tgz"; then
      [ "$ba" = x86_64 ] && sha_ok "$WORK/byedpi.tgz" "$BYEDPI_SHA_X86_64"
      tar xzf "$WORK/byedpi.tgz" -C "$WORK"
      mv "$WORK/ciadpi-${ba}" "$WORK/ciadpi" 2>/dev/null || true
      chmod +x "$WORK/ciadpi" 2>/dev/null || true
    else
      warn "byedpi не скачался; если регистрация напрямую не пройдёт — нужен обход DPI"
    fi
  fi

  if [ "$FALLBACK" -eq 1 ]; then
    log "скачиваю zapret $ZAPRET_VER (nfqws для fallback)"
    fetch "https://github.com/bol-van/zapret/releases/download/v${ZAPRET_VER}/zapret-v${ZAPRET_VER}.tar.gz" "$WORK/zapret.tgz"
    [ "$ARCH" = x86_64 ] && sha_ok "$WORK/zapret.tgz" "$ZAPRET_SHA_X86_64"
    tar xzf "$WORK/zapret.tgz" -C "$WORK" "zapret-v${ZAPRET_VER}/binaries/linux-${ARCH}/nfqws" 2>/dev/null \
      || tar xzf "$WORK/zapret.tgz" -C "$WORK"
    local nfq; nfq="$(find "$WORK" -type f -name nfqws | head -1)"
    [ -n "$nfq" ] && install -m 0755 "$nfq" /usr/local/lib/nfqws
  fi
}

# -------------------------------------------------------------- registration --
register_account() {
  install -d -m 0755 /etc/usque
  rm -f /etc/usque/config.json

  log "регистрирую устройство в WARP"
  if ( cd "$WORK" && timeout 90 /usr/local/bin/usque -c /etc/usque/config.json register --accept-tos -n "$(hostname -s)" 2>"$WORK/reg1.log" ); then
    log "регистрация напрямую — успешно"
  else
    warn "прямая регистрация не прошла (API за DPI?) — пробую через локальный desync"
    if [ -x "$WORK/ciadpi" ]; then
      "$WORK/ciadpi" -i 127.0.0.1 -p 1080 --oob 1+s >/dev/null 2>&1 &
      local pid=$!; sleep 1
      if ( cd "$WORK" && HTTPS_PROXY=socks5://127.0.0.1:1080 ALL_PROXY=socks5://127.0.0.1:1080 \
           timeout 120 /usr/local/bin/usque -c /etc/usque/config.json register --accept-tos -n "$(hostname -s)" ); then
        log "регистрация через desync — успешно"
      else
        kill "$pid" 2>/dev/null || true
        die "регистрация не удалась. Проверь вывод выше; возможно, нужен другой обход DPI."
      fi
      kill "$pid" 2>/dev/null || true
    else
      die "регистрация не удалась, а byedpi недоступен. См. $WORK/reg1.log"
    fi
  fi
  # На случай, если usque проигнорировал -c и записал конфиг в CWD.
  if [ ! -f /etc/usque/config.json ] && [ -f "$WORK/config.json" ]; then
    install -m 0600 "$WORK/config.json" /etc/usque/config.json
  fi
  chmod 0600 /etc/usque/config.json
  grep -q '"access_token"' /etc/usque/config.json || die "в конфиге нет access_token"
}

# ------------------------------------------------------------- system files --
install_system_files() {
  log "ставлю скрипты и юниты"
  install -d -m 0755 /etc/warp-tunnel /usr/local/lib /etc/polkit-1/rules.d
  [ -f /etc/warp-tunnel/profile ] || echo stealth > /etc/warp-tunnel/profile
  [ -f /etc/warp-tunnel/sni ]     || echo www.cloudflare.com > /etc/warp-tunnel/sni

  cat > /usr/local/lib/warp-tunnel.sh <<'EOS'
#!/bin/bash
# warp-tunnel.sh — маршрутизация/DNS для usque nativetun (Cloudflare WARP).
set -u
IFACE=warp0
CONFIG=/etc/usque/config.json
STATE=/run/warp-tunnel
mkdir -p "$STATE"
log() { logger -t warp-tunnel -- "$*"; echo "$*" >&2; }
physical() {
  GW=$(ip route show default 2>/dev/null | awk '/^default/ {print $3; exit}')
  DEV=$(ip route show default 2>/dev/null | awk '/^default/ {print $5; exit}')
}
endpoint() {
  [ -r "$CONFIG" ] || return 1
  sed -n 's/.*"endpoint_h2_v4"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG" | head -1
}
wait_online() {
  for _ in $(seq 1 90); do
    if ip route show default 2>/dev/null | grep -q '^default' &&
       timeout 6 curl -fsS -m 4 -o /dev/null https://1.1.1.1/cdn-cgi/trace 2>/dev/null; then
      log "wait-online: сеть готова"; return 0
    fi
    sleep 2
  done
  log "wait-online: сеть не появилась за 180с"; return 1
}
up() {
  for _ in $(seq 1 30); do
    physical; [ -n "${GW:-}" ] && [ -n "${DEV:-}" ] && break; sleep 1
  done
  if [ -z "${GW:-}" ] || [ -z "${DEV:-}" ]; then
    log "up: нет default-маршрута — маршруты не трогаю"; return 1
  fi
  EP=$(endpoint)
  [ -n "${EP:-}" ] && { ip route replace "$EP"/32 via "$GW" dev "$DEV" || return 1; }
  ip route replace default dev "$IFACE" metric 50 || return 1
  if ! timeout 8 curl -fsS -m 5 -o /dev/null https://1.1.1.1/cdn-cgi/trace 2>/dev/null; then
    log "up: туннель не пропускает трафик — откат"; down; return 1
  fi
  timeout 5 resolvectl dns "$IFACE" 1.1.1.1 1.0.0.1 >/dev/null 2>&1
  timeout 5 resolvectl domain "$IFACE" '~.' >/dev/null 2>&1
  timeout 5 resolvectl flush-caches >/dev/null 2>&1
  if ! timeout 8 curl -fsS -m 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'; then
    log "up: warp=on не подтверждён — откат"; down; return 1
  fi
  if ! timeout 5 getent ahostsv4 example.com >/dev/null 2>&1; then
    log "up: DNS через туннель не отвечает — откат"; down; return 1
  fi
  log "up: туннель активен (default dev $IFACE, DNS 1.1.1.1 через туннель)"; return 0
}
down() {
  rm -f "$STATE/connected"
  ip route del default dev "$IFACE" metric 50 2>/dev/null || true
  EP=$(endpoint)
  [ -n "${EP:-}" ] && ip route del "$EP"/32 2>/dev/null || true
  timeout 5 resolvectl revert "$IFACE" >/dev/null 2>&1 || true
  timeout 5 resolvectl flush-caches >/dev/null 2>&1 || true
  log "down: маршруты и DNS возвращены"
}
check() {
  systemctl is-active --quiet warp-tunnel.service || { rm -f "$STATE/fails"; exit 0; }
  if [ -f "$STATE/connected" ] && ! ip route show default 2>/dev/null | grep -q "dev $IFACE"; then
    log "check: маршрут через $IFACE пропал — восстанавливаю"; up && exit 0
  fi
  if timeout 12 curl -fsS -m 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on' &&
     timeout 5 getent ahostsv4 example.com >/dev/null 2>&1; then
    rm -f "$STATE/fails"; exit 0
  fi
  n=$(( $(cat "$STATE/fails" 2>/dev/null || echo 0) + 1 ))
  echo "$n" > "$STATE/fails"
  log "check: провал $n/4"
  if [ "$n" -ge 4 ]; then
    rm -f "$STATE/fails"
    if [ -x /usr/local/lib/warp-fallback.sh ] && [ -f /etc/warp-tunnel/auto-fallback ]; then
      log "check: запускаю auto-fallback"; /usr/local/lib/warp-fallback.sh auto
    else
      log "check: перезапускаю туннель"; systemctl restart --no-block warp-tunnel.service
    fi
  fi
}
case "${1:-}" in
  wait-online) wait_online ;; up) up ;; down) down ;; check) check ;;
  *) echo "usage: $0 wait-online|up|down|check" >&2; exit 2 ;;
esac
EOS
  chmod 0755 /usr/local/lib/warp-tunnel.sh

  cat > /usr/local/lib/warp-tunnel-run.sh <<'EOS'
#!/bin/bash
set -u
PROFILE=$(cat /etc/warp-tunnel/profile 2>/dev/null || echo stealth)
SNI=$(cat /etc/warp-tunnel/sni 2>/dev/null || echo www.cloudflare.com)
ARGS=( -c /etc/usque/config.json nativetun --http2 -n warp0 -m 1280 --always-reconnect
       --on-connect /usr/local/lib/warp-tunnel-on-connect
       --on-disconnect /usr/local/lib/warp-tunnel-on-disconnect )
[ "$PROFILE" != "desync" ] && ARGS+=( -s "$SNI" )
exec /usr/local/bin/usque "${ARGS[@]}"
EOS
  chmod 0755 /usr/local/lib/warp-tunnel-run.sh

  cat > /usr/local/lib/warp-tunnel-on-connect <<'EOS'
#!/bin/sh
mkdir -p /run/warp-tunnel
touch /run/warp-tunnel/connected
exec /usr/local/lib/warp-tunnel.sh up
EOS
  cat > /usr/local/lib/warp-tunnel-on-disconnect <<'EOS'
#!/bin/sh
rm -f /run/warp-tunnel/connected
exec /usr/local/lib/warp-tunnel.sh down
EOS
  chmod 0755 /usr/local/lib/warp-tunnel-on-connect /usr/local/lib/warp-tunnel-on-disconnect

  cat > /etc/systemd/system/warp-tunnel.service <<'EOS'
[Unit]
Description=Cloudflare WARP full tunnel (usque nativetun)
Documentation=https://github.com/Diniboy1123/usque
After=NetworkManager.service network-online.target
Wants=NetworkManager.service
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStartPre=/usr/local/lib/warp-tunnel.sh wait-online
ExecStart=/usr/local/lib/warp-tunnel-run.sh
ExecStopPost=/usr/local/lib/warp-tunnel.sh down
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOS

  cat > /etc/systemd/system/warp-tunnel-watchdog.service <<'EOS'
[Unit]
Description=WARP tunnel health check
After=warp-tunnel.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/warp-tunnel.sh check
EOS

  cat > /etc/systemd/system/warp-tunnel-watchdog.timer <<'EOS'
[Unit]
Description=Periodic WARP tunnel health check

[Timer]
OnBootSec=60
OnUnitActiveSec=30
AccuracySec=5s
Unit=warp-tunnel-watchdog.service

[Install]
WantedBy=timers.target
EOS

  cat > /etc/polkit-1/rules.d/50-warp-tunnel.rules <<EOS
// Разрешает $TARGET_USER управлять только юнитом warp-tunnel.service без пароля.
polkit.addRule(function(action, subject) {
    if (action.id !== "org.freedesktop.systemd1.manage-units") return;
    if (subject.user !== "$TARGET_USER") return;
    var unit = action.lookup("unit");
    if (unit === "warp-tunnel.service") return polkit.Result.YES;
});
EOS
  chmod 0644 /etc/polkit-1/rules.d/50-warp-tunnel.rules

  systemctl daemon-reload
  systemctl enable warp-tunnel.service
  systemctl enable --now warp-tunnel-watchdog.timer
}

# --------------------------------------------------------------------- SNI ---
tune_sni() {
  local cands=() s
  [ -n "$SNI_ARG" ] && cands+=("$SNI_ARG")
  cands+=( "$(cat /etc/warp-tunnel/sni 2>/dev/null || echo www.cloudflare.com)" \
           www.cloudflare.com cloudflare.com one.one.one.one )

  log "проверяю рабочий SNI (подмена имени для обхода DPI)"
  for s in "${cands[@]}"; do
    [ -n "$s" ] || continue
    echo "$s" > /etc/warp-tunnel/sni
    systemctl restart --no-block warp-tunnel.service
    for _ in $(seq 1 20); do
      sleep 1
      if timeout 8 curl -fsS -m 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'; then
        log "рабочий SNI: $s"; return 0
      fi
    done
    warn "SNI $s не подошёл"
  done
  return 1
}

# ---------------------------------------------------------------- omarchy ----
panel_setup() {
  [ "$PANEL" = "no" ] && { log "панель Omarchy пропущена (--no-panel)"; return 0; }
  local obin="/usr/share/omarchy/bin/omarchy"
  [ -x "$obin" ] || obin="$(command -v omarchy || true)"
  [ -n "$obin" ] || { log "Omarchy не найден — тумблер в панели не ставлю"; return 0; }
  [ -n "${SUDO_USER:-}" ] || { warn "не вижу SUDO_USER — панель пропущена"; return 0; }

  local uid; uid="$(id -u "$TARGET_USER")"
  local runas=(runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" \
               XDG_RUNTIME_DIR="/run/user/$uid" \
               DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus")

  log "ставлю тумблер WARP в панель сети Omarchy"
  if [ -d "$TARGET_HOME/.config/omarchy/plugins/${TARGET_USER}.network" ]; then
    log "клон панели уже есть — обновляю правку"
  else
    "${runas[@]}" "$obin" plugin clone omarchy.network >/dev/null 2>&1 \
      || { warn "omarchy plugin clone не удался — панель пропущена"; return 0; }
  fi

  local dir="$TARGET_HOME/.config/omarchy/plugins/${TARGET_USER}.network"
  [ -f "$dir/Panel.qml" ] || { warn "нет Panel.qml в клоне — панель пропущена"; return 0; }

  python3 - "$dir/Panel.qml" <<'PY' || warn "не удалось вставить блок WARP (другая версия панели?)"
import sys
p = sys.argv[1]
s = open(p).read()
if 'toggleWarp' in s:
    print('block already present'); sys.exit(0)
a = '''  function toggleNetwork() {
    if (!networkManagerAvailable) return
    Quickshell.execDetached(["omarchy-network-wifi", Networking.wifiEnabled ? "off" : "on"])
  }'''
add = a + '''

  property bool warpActive: false
  property bool warpBusy: false
  function refreshWarp() { if (!warpStatusProc.running) warpStatusProc.running = true }
  function toggleWarp() {
    if (warpBusy) return
    warpBusy = true
    warpToggleProc.command = ["systemctl", warpActive ? "stop" : "start", "warp-tunnel.service"]
    warpToggleProc.running = true
  }
  Commons.Translations { id: warpStrings; directory: Qt.resolvedUrl("i18n") }'''
if a not in s:
    print('anchor toggleNetwork not found'); sys.exit(1)
s = s.replace(a, add, 1)

b = '''    if (opened) {
      refresh(!(wifiDevice && wifiDevice.scannerEnabled))'''
if b not in s:
    print('anchor onOpened not found'); sys.exit(1)
s = s.replace(b, b + '\n      refreshWarp()', 1)

c = '''  Process {
    id: detailsProc
    command: ["omarchy-network-status", "--verbose"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.updateDetails(text)
    }
  }'''
d = c + '''

  Process {
    id: warpStatusProc
    command: ["systemctl", "is-active", "warp-tunnel.service"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.warpActive = (text.trim() === "active")
    }
  }
  Process {
    id: warpToggleProc
    onExited: function(exitCode) { root.warpBusy = false; root.refreshWarp() }
  }
  Timer {
    id: warpPoll
    interval: 5000
    repeat: true
    running: root.opened
    onTriggered: root.refreshWarp()
  }'''
if c not in s:
    print('anchor detailsProc not found'); sys.exit(1)
s = s.replace(c, d, 1)

e = '''      // Wi-Fi networks (only if a Wi-Fi station is available).
      PanelSeparator {
        visible: root.wifiStationAvailable'''
f = '''      PanelSeparator { foreground: root.bar.foreground }
      Column {
        width: parent.width
        spacing: Style.space(10)
        Item {
          width: parent.width
          implicitHeight: Math.max(warpHeader.implicitHeight, warpRow.implicitHeight)
          PanelSectionHeader {
            id: warpHeader
            text: warpStrings.t("warp.title")
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
          }
          Row {
            id: warpRow
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(6)
            PanelSectionHeader {
              id: warpStateLabel
              text: root.warpActive ? warpStrings.t("warp.on") : warpStrings.t("warp.off")
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
              opacity: root.warpActive ? 1.0 : 0.6
              anchors.verticalCenter: parent.verticalCenter
            }
            ToggleSwitch {
              id: warpSwitch
              trackHeight: Math.round(warpStateLabel.font.pixelSize * 1.2)
              cursorPad: Style.space(3)
              anchors.verticalCenter: warpStateLabel.verticalCenter
              anchors.verticalCenterOffset: Math.round(warpStateLabel.topPadding / 2)
              checked: root.warpActive
              busy: root.warpBusy
              foreground: root.bar.foreground
              onToggled: root.toggleWarp()
              PanelToolTip {
                visible: warpSwitch.containsMouse
                text: warpStrings.t("warp.tooltip")
                fontFamily: root.bar.fontFamily
              }
            }
          }
        }
      }

''' + e
if e not in s:
    print('anchor wifi section not found'); sys.exit(1)
s = s.replace(e, f, 1)

open(p, 'w').write(s)
print('ok')
PY

  install -d -m 0755 "$dir/i18n"
  cat > "$dir/i18n/en.json" <<'EOS'
{ "warp.title": "WARP", "warp.on": "on", "warp.off": "off", "warp.tooltip": "Cloudflare WARP tunnel" }
EOS
  cat > "$dir/i18n/ru.json" <<'EOS'
{ "warp.title": "WARP", "warp.on": "вкл", "warp.off": "выкл", "warp.tooltip": "Туннель Cloudflare WARP" }
EOS
  chown -R "$TARGET_USER:" "$dir" 2>/dev/null || true

  if "${runas[@]}" "$obin" restart shell >/dev/null 2>&1; then
    log "shell Omarchy перезапущен"
  else
    warn "перезапусти shell вручную: omarchy restart shell"
  fi
}

# ---------------------------------------------------------------- fallback ---
fallback_setup() {
  [ "$FALLBACK" -eq 1 ] || return 0
  [ -x /usr/local/lib/nfqws ] || { warn "nfqws не скачался — fallback пропущен"; return 0; }

  log "ставлю экспериментальный DPI-fallback (выключен по умолчанию)"
  cat > /usr/local/lib/warp-fallback.sh <<'EOS'
#!/bin/bash
set -u
TABLE=warpdesync; QNUM=200; CONF=/etc/usque/config.json
PUBKEY_SNI=consumer-masque.cloudflareclient.com
PROFILE=/etc/warp-tunnel/profile; DESYNC_CONF=/etc/warp-tunnel/desync.conf
STATE=/run/warp-tunnel; mkdir -p "$STATE"
log() { logger -t warp-fallback -- "$*"; echo "$*" >&2; }
endpoint() { sed -n 's/.*"endpoint_h2_v4"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONF" 2>/dev/null | head -1; }
strategy() { grep -vE '^[[:space:]]*(#|$)' "$DESYNC_CONF" 2>/dev/null | head -1; }
rules_add() {
  local e; e=$(endpoint); [ -n "$e" ] || return 1
  nft delete table inet $TABLE 2>/dev/null || true
  nft add table inet $TABLE && nft add chain inet $TABLE out '{ type filter hook output priority 0; policy accept; }' \
    && nft add rule inet $TABLE out ip daddr "$e" tcp dport 443 queue num "$QNUM" bypass
}
rules_del() { nft delete table inet $TABLE 2>/dev/null || true; }
run() { local s; s=$(strategy); [ -n "$s" ] || return 1; exec /usr/local/lib/nfqws --qnum="$QNUM" $s; }
try_strategy() {
  local s="$1" e; e=$(endpoint); rules_add || return 1
  /usr/local/lib/nfqws --qnum="$QNUM" $s >/dev/null 2>&1 & local pid=$!
  sleep 1; local out; out=$(timeout 8 openssl s_client -connect "$e:443" -servername "$PUBKEY_SNI" -brief </dev/null 2>&1)
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; rules_del
  echo "$out" | grep -q 'CONNECTION ESTABLISHED'
}
tune() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if try_strategy "$s"; then printf '%s\n' "$s" > "$DESYNC_CONF"; return 0; fi
  done <<'LIST'
--dpi-desync=multisplit --dpi-desync-split-pos=1
--dpi-desync=multisplit --dpi-desync-split-pos=sniext
--dpi-desync=multidisorder --dpi-desync-split-pos=1
--dpi-desync=multidisorder --dpi-desync-split-pos=sniext
--dpi-desync=fakedsplit --dpi-desync-split-pos=1 --dpi-desync-fooling=md5sig
--dpi-desync=multisplit --dpi-desync-split-pos=1 --dpi-desync-split-seqovl=1
LIST
  return 1
}
healthy() { timeout 10 curl -fsS -m 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'; }
on() {
  [ -s "$DESYNC_CONF" ] || { log "fallback не настроен"; return 1; }
  echo desync > "$PROFILE"
  systemctl start warp-desync.service || { echo stealth > "$PROFILE"; return 1; }
  systemctl restart --no-block warp-tunnel.service
  local d=$(( $(date +%s) + 45 ))
  while [ "$(date +%s)" -lt "$d" ]; do healthy && { log "fallback работает"; return 0; }; sleep 2; done
  off; return 1
}
off() { systemctl stop warp-desync.service 2>/dev/null || true; rules_del; echo stealth > "$PROFILE"; }
status() { echo "profile=$(cat "$PROFILE" 2>/dev/null || echo stealth)"; echo "strategy=$(strategy || true)"; echo "auto=$([ -f /etc/warp-tunnel/auto-fallback ] && echo on || echo off)"; }
auto() {
  local p; p=$(cat "$PROFILE" 2>/dev/null || echo stealth)
  if [ "$p" = desync ]; then systemctl stop --no-block warp-tunnel.service 2>/dev/null || true; off; return 0; fi
  local last now; last=$(cat "$STATE/fallback-last" 2>/dev/null || echo 0); now=$(date +%s)
  if [ -s "$DESYNC_CONF" ] && [ $((now-last)) -ge 1800 ]; then
    date +%s > "$STATE/fallback-last"; on && return 0
    systemctl stop --no-block warp-tunnel.service 2>/dev/null || true; return 0
  fi
  systemctl restart --no-block warp-tunnel.service
}
case "${1:-}" in
  rules-add) rules_add;; rules-del) rules_del;; run) run;; tune) tune;;
  on) on;; off) off;; status) status;; auto) auto;;
  *) echo "usage: $0 tune|on|off|status|auto" >&2; exit 2;;
esac
EOS
  chmod 0755 /usr/local/lib/warp-fallback.sh

  cat > /etc/systemd/system/warp-desync.service <<'EOS'
[Unit]
Description=DPI desync (nfqws) for the WARP endpoint only
After=network.target
Before=warp-tunnel.service

[Service]
Type=simple
ExecStartPre=/usr/local/lib/warp-fallback.sh rules-add
ExecStart=/usr/local/lib/warp-fallback.sh run
ExecStopPost=/usr/local/lib/warp-fallback.sh rules-del
Restart=no
EOS
  rm -f /etc/warp-tunnel/auto-fallback
  systemctl daemon-reload
  warn "fallback установлен, но ВЫКЛЮЧЕН. Проверка: sudo /usr/local/lib/warp-fallback.sh tune && sudo /usr/local/lib/warp-fallback.sh on"
}

# ---------------------------------------------------------------- uninstall --
uninstall_all() {
  log "удаляю установку"
  systemctl disable --now warp-tunnel.service       2>/dev/null || true
  systemctl disable --now warp-tunnel-watchdog.timer 2>/dev/null || true
  systemctl disable --now warp-desync.service        2>/dev/null || true
  if [ -x /usr/local/lib/warp-tunnel.sh ]; then
    /usr/local/lib/warp-tunnel.sh down 2>/dev/null || true
  fi
  rm -f /etc/systemd/system/warp-tunnel.service \
        /etc/systemd/system/warp-tunnel-watchdog.service \
        /etc/systemd/system/warp-tunnel-watchdog.timer \
        /etc/systemd/system/warp-desync.service \
        /usr/local/lib/warp-tunnel.sh /usr/local/lib/warp-tunnel-run.sh \
        /usr/local/lib/warp-tunnel-on-connect /usr/local/lib/warp-tunnel-on-disconnect \
        /usr/local/lib/warp-fallback.sh /usr/local/lib/nfqws \
        /usr/local/bin/usque \
        /etc/polkit-1/rules.d/50-warp-tunnel.rules
  rm -rf /etc/usque /etc/warp-tunnel
  systemctl daemon-reload
  systemctl restart polkit 2>/dev/null || true

  if [ -n "${SUDO_USER:-}" ] && have omarchy; then
    local uid; uid="$(id -u "$TARGET_USER")"
    runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" \
      XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
      omarchy plugin disable "${TARGET_USER}.network" >/dev/null 2>&1 || true
    runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" \
      XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
      omarchy plugin enable omarchy.network >/dev/null 2>&1 || true
    runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" \
      XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
      omarchy restart shell >/dev/null 2>&1 || true
    rm -rf "$TARGET_HOME/.config/omarchy/plugins/${TARGET_USER}.network"
  fi

  echo "Готово. Маршруты по умолчанию:"; ip route show default
  echo "Конфиг WARP удалён (аккаунт на стороне Cloudflare остаётся)."
}

# -------------------------------------------------------------------- main ---
if [ "$UNINSTALL" -eq 1 ]; then uninstall_all; exit 0; fi

check_env
ensure_deps
download_tools
register_account
install_system_files

if tune_sni; then
  log "туннель работает"
else
  warn "не удалось подтвердить warp=on ни с одним SNI."
  warn "Сеть может блокировать WARP сильнее; смотри журнал: journalctl -u warp-tunnel -n 50"
fi

panel_setup
fallback_setup

log "готово"
printf '  профиль: %s\n  SNI: %s\n  статус: %s\n' \
  "$(cat /etc/warp-tunnel/profile 2>/dev/null || echo stealth)" \
  "$(cat /etc/warp-tunnel/sni 2>/dev/null || echo -)" \
  "$(systemctl is-active warp-tunnel.service 2>/dev/null || true)"
printf '  проверка: curl -s https://www.cloudflare.com/cdn-cgi/trace | grep warp=\n'
printf '  удалить:  sudo %s --uninstall\n' "$0"
