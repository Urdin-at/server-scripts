#!/bin/bash
# =============================================================================
# netdiag.sh — диагностика сети Linux-хоста.
#
# Меню:
#   1. Интерфейсы — состояние, IPv4 и IPv6 адреса, MAC, MTU;
#   2. Маршруты — таблица маршрутизации и шлюзы по умолчанию;
#   3. DNS — серверы, поисковые домены, проверка резолва;
#   4. Доступность — ping и traceroute до узла;
#   5. Порты — локальные слушающие и проверка удалённого порта;
#   6. Скорость — MTU интерфейсов и iperf3 при наличии.
#
# Настройки: не требуются. Скрипт только читает данные; ping/traceroute и
# iperf3 выполняются по запросу.
#
# Требования: bash; ip, ss; ping, traceroute, iperf3 — по наличию.
#
# Подключение: lib.sh — общая палитра, оформление меню и помощники.
#
# Автор: Urdin-at <urdin@yandex.ru>
# Версия: 1.0
# =============================================================================
# ─────────────── Общая библиотека (lib.sh) ───────────────
# Палитра, функции ui_*, подтверждения и общие помощники — в lib.sh рядом
# со скриптом. Так оформление и поведение меню правятся в одном месте.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
if [[ ! -r "$SCRIPT_DIR/lib.sh" ]]; then
    printf 'Ошибка: рядом со скриптом нет lib.sh (%s)\n' "${SCRIPT_DIR:-?}" >&2
    printf 'Запускайте через scr.sh или из каталога scripts/.\n' >&2
    exit 1
fi
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

# ─────────────── 1. Интерфейсы ───────────────
show_ifaces() {
    local name state rest mac mtu v4 v6 req

    ui_title "ИНТЕРФЕЙСЫ"

    while read -r name state rest; do
        [[ "${name%%@*}" == "lo" ]] && continue
        req=${name%%@*}
        mac=$(ip -o link show "$req" 2>/dev/null | awk '/link\// {for (i=1; i<=NF; i++) if ($i=="link/ether") {print $(i+1); exit}}')
        mtu=$(ip -o link show "$req" 2>/dev/null | awk '/mtu/ {for (i=1; i<=NF; i++) if ($i=="mtu") {print $(i+1); exit}}')
        v4=$(ip -o -4 addr show "$req" 2>/dev/null | awk '{printf "%s%s", (n++ ? " " : ""), $4}')
        v6=$(ip -o -6 addr show "$req" scope global 2>/dev/null | awk '{printf "%s%s", (n++ ? " " : ""), $4}')

        ui_kv "$name" "$state"
        [[ -n "$mac" ]] && printf '    %s %s\n' "${CYAN}MAC:${NC}" "${YELLOW}$mac${NC}"
        [[ -n "$mtu" ]] && printf '    %s %s\n' "${CYAN}MTU:${NC}" "${YELLOW}$mtu${NC}"
        printf '    %s %s\n' "${CYAN}IPv4:${NC}" "${YELLOW}${v4:-нет}${NC}"
        printf '    %s %s\n' "${CYAN}IPv6:${NC}" "${YELLOW}${v6:-нет глобального}${NC}"
        echo
    done < <(ip -br link show 2>/dev/null)

    ui_pause
}

# ─────────────── 2. Маршруты ───────────────
show_routes() {
    local gw gw6

    ui_title "МАРШРУТЫ"

    gw=$(ip route show default 2>/dev/null | awk '/^default/{print $3; exit}')
    gw6=$(ip -6 route show default 2>/dev/null | awk '/^default/{print $3; exit}')
    ui_kv "Шлюз IPv4" "${gw:-нет}"
    ui_kv "Шлюз IPv6" "${gw6:-нет}"
    echo

    ui_info "Таблица IPv4:"
    ip route show 2>/dev/null | sed 's/^/  /'
    echo

    ui_info "Таблица IPv6:"
    ip -6 route show 2>/dev/null | head -15 | sed 's/^/  /'

    echo
    ui_info "Правила маршрутизации:"
    ip rule show 2>/dev/null | sed 's/^/  /'
    ui_pause
}

# ─────────────── 3. DNS ───────────────
show_dns() {
    local servers domains test_host

    ui_title "DNS"

    servers=$(awk '/^nameserver/{printf "%s%s", (n++?", ":""), $2}' /etc/resolv.conf 2>/dev/null)
    domains=$(awk '/^(search|domain)/{ $1=""; sub(/^ /,""); print }' /etc/resolv.conf 2>/dev/null)
    ui_kv "Серверы" "${servers:-нет}"
    ui_kv "Домены поиска" "${domains:-нет}"
    echo

    if command -v resolvectl &>/dev/null; then
        ui_info "resolvectl:"
        resolvectl status 2>/dev/null | grep -E 'Current DNS Server|DNS Servers|DNS Domain' | sed 's/^/  /'
        echo
    fi

    printf '%s' "${GREEN}Проверить имя [Enter — example.com]: ${NC}"
    read -r test_host
    test_host=${test_host:-example.com}

    ui_info "Резолв $test_host:"
    if getent ahosts "$test_host" 2>/dev/null | awk '{print $1}' | sort -u | head -5 | sed 's/^/  /'; then
        :
    else
        ui_err "  не разрешается"
    fi

    echo
    if command -v dig &>/dev/null; then
        if [[ -n "$servers" ]]; then
            local s=${servers%%,*}
            ui_info "Запрос напрямую к $s:"
            dig +short +time=2 +tries=1 "$test_host" "@$s" 2>/dev/null | head -5 | sed 's/^/  /'
        fi
    fi
    ui_pause
}

# ─────────────── 4. Доступность ───────────────
show_reach() {
    local host

    ui_title "ДОСТУПНОСТЬ"

    printf '%s' "${GREEN}Узел или адрес [Enter — 1.1.1.1]: ${NC}"
    read -r host
    host=${host:-1.1.1.1}

    echo
    if command -v ping &>/dev/null; then
        ui_info "ping $host:"
        if ping -c 4 -W 2 "$host" 2>&1 | tail -5 | sed 's/^/  /'; then
            :
        else
            ui_err "  узел не отвечает"
        fi
    else
        ui_err "ping не найден"
    fi

    echo
    if command -v traceroute &>/dev/null; then
        ui_info "traceroute $host:"
        traceroute -m 12 -w 2 "$host" 2>&1 | head -15 | sed 's/^/  /'
    else
        ui_warn "traceroute не найден"
    fi
    ui_pause
}

# ─────────────── 5. Порты ───────────────
show_ports() {
    local host port

    ui_title "ПОРТЫ"

    ui_info "Локальные слушающие сокеты:"
    ss -tulpnH 2>/dev/null | awk '{print $1, $5, $7}' | while read -r proto addr proc; do
        local name="—"
        [[ "$proc" == users:* ]] && name=$(printf '%s' "$proc" | sed 's/users:(("//; s/".*//')
        printf '  %-5s %-24s %s\n' "$proto" "$addr" "$name"
    done

    echo
    printf '%s' "${GREEN}Проверить удалённый порт (host:port, Enter — пропустить): ${NC}"
    read -r host
    [[ -z "$host" ]] && { ui_pause; return 0; }

    if [[ "$host" != *:* ]]; then
        ui_err "Формат: host:port"
        ui_pause
        return 1
    fi
    port=${host##*:}
    host=${host%:*}

    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        ui_err "Порт должен быть числом"
        ui_pause
        return 1
    fi

    ui_info "Проверка $host:$port (TCP):"
    if timeout 5 bash -c "cat < /dev/null > /dev/tcp/$host/$port" 2>/dev/null; then
        ui_ok "  порт открыт"
    else
        ui_err "  порт закрыт или недоступен"
    fi
    ui_pause
}

# ─────────────── 6. Скорость ───────────────
show_speed() {
    local server

    ui_title "MTU И СКОРОСТЬ"

    ui_info "MTU интерфейсов:"
    ip -o link show 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="mtu") {print "  " $2 " " $(i+1); break}}'
    echo

    if ! command -v iperf3 &>/dev/null; then
        ui_warn "iperf3 не установлен — тест скорости недоступен"
        ui_info "Установка: apt install iperf3"
        ui_pause
        return 0
    fi

    printf '%s' "${GREEN}Сервер iperf3 [Enter — пропустить]: ${NC}"
    read -r server
    [[ -z "$server" ]] && { ui_pause; return 0; }

    ui_info "Тест TCP до $server (5 секунд):"
    iperf3 -c "$server" -t 5 2>&1 | tail -12 | sed 's/^/  /'
    ui_pause
}

# ─────────────── Основной цикл ───────────────
while true; do
    ui_title "ДИАГНОСТИКА СЕТИ"
    ui_item 1 "Интерфейсы"
    ui_item 2 "Маршруты"
    ui_item 3 "DNS"
    ui_item 4 "Доступность"
    ui_item 5 "Порты"
    ui_item 6 "MTU и скорость"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 6
    read -r choice

    case "$choice" in
        1) show_ifaces ;;
        2) show_routes ;;
        3) show_dns ;;
        4) show_reach ;;
        5) show_ports ;;
        6) show_speed ;;
        0)
            clear 2>/dev/null || true
            exit 0
            ;;
        *)
            ui_err "Неверный выбор"
            sleep 1
            ;;
    esac
done
