# warp-setup

[English](README.md) · [**Русский**](README.ru.md)

[![ci](https://github.com/adiska143/warp-setup/actions/workflows/ci.yml/badge.svg)](https://github.com/adiska143/warp-setup/actions/workflows/ci.yml)

Cloudflare WARP как **полноценный системный туннель** на Linux с systemd,
построенный на [usque](https://github.com/Diniboy1123/usque) — открытой
реализации протокола WARP по MASQUE — с обходом DPI подменой SNI, автоматической
маршрутизацией и DNS, вотчдогом с откатом и (на Omarchy) тумблером в панели сети.

```
приложение → warp0 (TUN) → usque → TLS 1.3 к 162.159.198.2:443 (SNI: www.cloudflare.com)
           → edge Cloudflare → сеть WARP → сайт
```

## Зачем

У некоторых провайдеров официальный клиент WARP не может даже
зарегистрироваться: провайдер отбрасывает TLS-рукопожатия, в которых SNI
заканчивается на `cloudflareclient.com`. `usque` позволяет отправить другой,
разрешённый SNI — и Cloudflare всё равно обслуживает MASQUE-сессию. Скрипт
упаковывает это в обычный туннель: маршруты, DNS и вотчдог, так что **все**
приложения, включая установленные позже, идут через WARP без отдельной настройки.

## Как это работает

1. **Обход DPI** — в TLS ClientHello стоит `www.cloudflare.com` вместо
   `*.cloudflareclient.com`, и рукопожатие проходит фильтр.
2. **Туннель** — внутри этого TLS `usque` говорит на MASQUE / CONNECT-IP (тот же
   протокол, что у официального клиента) и получает адрес в сети WARP.
3. **Маршрутизация** — интерфейс `warp0`, `default dev warp0 metric 50` и DNS
   `1.1.1.1`, привязанный к этому интерфейсу. Всё это применяется **только после
   успешного рукопожатия** (`--on-connect`), поэтому неудачный туннель сеть не
   трогает.
4. **Безопасность** — endpoint прибит к физическому шлюзу `/32`-маршрутом (чтобы
   туннель не зацикливался сам в себя); вотчдог раз в 30 с проверяет `warp=on` и
   возвращает прямой интернет при сбое (fail-open). Каждый шаг ограничен
   `timeout`, так что плохой туннель стоит секунды, а не минуты.

## Требования

- systemd и **systemd-resolved** (`resolvectl`)
- поддержка TUN и `iproute2`
- root
- доступ к GitHub (при установке) и к Cloudflare (для туннеля)
- проверено на **Omarchy / Arch Linux**; должно работать на других
  Arch-подобных и systemd-дистрибутивах (см. *Совместимость*)

## Установка

Из последнего релиза (git не нужен):

```bash
curl -fsSL https://github.com/adiska143/warp-setup/releases/latest/download/warp-setup.sh -o warp-setup.sh
sudo bash warp-setup.sh
```

Из исходников:

```bash
git clone https://github.com/adiska143/warp-setup
cd warp-setup
sudo ./warp-setup.sh            # установить / обновить (идемпотентно)
./warp-setup.sh --check         # проверка зависимостей, root не нужен
```

Скрипт скачивает `usque` (и `byedpi`, который нужен только чтобы пройти DPI при
регистрации), сверяет SHA-256, регистрирует аккаунт, ставит юниты и сам подбирает
рабочий SNI.

## Управление

```bash
systemctl status warp-tunnel.service
sudo systemctl stop  warp-tunnel.service     # вернуть прямой интернет
sudo systemctl start warp-tunnel.service     # включить туннель
journalctl -u warp-tunnel -f

curl -s https://www.cloudflare.com/cdn-cgi/trace | grep warp=   # warp=on
```

На Omarchy в панели сети появляется переключатель **WARP** (рядом со строкой
DNS). Polkit-правило разрешает пользователю управлять только этим одним юнитом.

![Переключатель WARP в панели сети Omarchy](docs/panel.png)

## Удаление

```bash
sudo ./warp-setup.sh --uninstall
```

Удаляет юниты, скрипты, конфиг, polkit-правило и клон панели Omarchy, возвращает
прямой маршрут.

## Обход DPI и его пределы

Обход держится на том, что провайдер фильтрует по SNI, а Cloudflare принимает
чужой SNI. Это побочный эффект, а не документированная возможность, поэтому он
может перестать работать. Установщик перебирает несколько SNI
(`www.cloudflare.com`, `cloudflare.com`, `one.one.one.one`) и сохраняет рабочий в
`/etc/warp-tunnel/sni`. Если в конкретной сети не подходит ни один — туннель не
поднимется, тогда нужен другой транспорт.

## Экспериментальный fallback

`--with-fallback` ставит второй профиль (`desync`): **правильный** SNI плюс
прозрачный desync ClientHello через NFQUEUE (`nfqws` из
[zapret](https://github.com/bol-van/zapret)). Правило nftables матчит **только**
`ip daddr <endpoint WARP> tcp dport 443` с флагом `bypass`, поэтому остальной
интернет оно не затрагивает.

Ставится **выключенным** и не проверен end-to-end во всех сетях. Включается
вручную:

```bash
sudo /usr/local/lib/warp-fallback.sh tune   # подобрать рабочую стратегию
sudo /usr/local/lib/warp-fallback.sh on     # попробовать desync-профиль (автооткат)
sudo /usr/local/lib/warp-fallback.sh off
```

## Совместимость

| Система | Статус |
|---|---|
| Omarchy, Arch, EndeavourOS, CachyOS, Garuda, Manjaro | полностью (pacman, панель Omarchy) |
| Debian/Ubuntu (apt), Fedora (dnf) | ядро работает; зависимости ставятся автоматически; панели Omarchy нет |
| Без systemd (OpenRC, runit, Alpine) | не поддерживается |
| Архитектуры | usque: amd64/arm64; byedpi: x86_64/aarch64; fallback: x86_64 |

Без `systemd-resolved` DNS не заворачивается в туннель через `resolvectl`
(резолвинг работает, но через DNS провайдера).

## Безопасность

- `/etc/usque/config.json` хранит ключи устройства, права `600`.
- Polkit-правило даёт одному пользователю право управлять ровно одним юнитом
  `warp-tunnel.service`.
- Системные proxy-переменные не выставляются; маршрутизация — обычный default
  route на TUN-интерфейсе.

## Благодарности

- [usque](https://github.com/Diniboy1123/usque) — MASQUE-клиент WARP
- [byedpi](https://github.com/hufrea/byedpi) — обход DPI при регистрации
- [zapret](https://github.com/bol-van/zapret) — `nfqws` для опционального fallback

## Лицензия

MIT — см. [LICENSE](LICENSE).
