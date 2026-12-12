#!/bin/bash
# =============================================================================
# sysinfo.sh — сводная информация о системе и мониторинг по подразделам.
#
# Меню:
#   1. Основная информация — ОС, ядро, CPU, память, своп, диск, сеть, сервисы;
#   2. Процессор — модель, ядра, нагрузка, топ процессов;
#   3. Память — RAM и swap;
#   4. Диски — разделы (df) и устройства (lsblk);
#   5. Сеть — IPv4/IPv6, шлюз, DNS;
#   6. Процессы — топ по CPU;
#   7. Сервисы — упавшие юниты и необходимость перезагрузки.
#
# Настройки: не требуются. Скрипт только читает данные, ничего не меняет.
#
# Требования: bash; команды ps, free, df, ip, lsblk, awk; dpkg или rpm.
#
# Подключение: lib.sh — общая палитра, оформление меню и помощники.
#
# Автор: Urdin-at <urdin@yandex.ru>
# Версия: 1.1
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

# Время работы в человеческом виде
uptime_str() {
    local sec days hours mins
    sec=$(awk '{print int($1)}' /proc/uptime)
    days=$((sec / 86400))
    hours=$(( (sec % 86400) / 3600 ))
    mins=$(( (sec % 3600) / 60 ))

    if (( days > 0 )); then
        printf '%s дн %s ч %s мин' "$days" "$hours" "$mins"
    elif (( hours > 0 )); then
        printf '%s ч %s мин' "$hours" "$mins"
    else
        printf '%s мин' "$mins"
    fi
}

# Таблица процессов (общая для пунктов 2 и 6)
proc_table() {
    local limit=$1 data wuser

    data=$(ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu 2>/dev/null | tail -n +2 | head -n "$limit")
    wuser=$(printf '%s\n' "$data" | awk '{ if (length($2) > m) m = length($2) } END { print m + 0 }')
    (( wuser < 12 )) && wuser=12

    printf '%s\n' "${CYAN}$(pad_r "PID" 7) │ $(pad_l "ПОЛЬЗОВАТЕЛЬ" "$wuser") │ $(pad_r "%CPU" 5) │ $(pad_r "%MEM" 5) │ КОМАНДА${NC}"
    printf '%s\n' "$data" | while read -r pid user cpu mem comm; do
        printf '%s │ %s │ %s │ %s │ %s\n' \
            "${YELLOW}$(pad_r "$pid" 7)${NC}" \
            "$(pad_l "$user" "$wuser")" \
            "${YELLOW}$(pad_r "$cpu" 5)${NC}" \
            "${YELLOW}$(pad_r "$mem" 5)${NC}" \
            "$comm"
    done
}

# ─────────────── 1. Основная информация ───────────────
show_overview() {
    local os_name virt model cores total available stotal sused
    local fs size used avail pcent gw dns failed reboot

    ui_title "ОСНОВНАЯ ИНФОРМАЦИЯ"

    if [[ -f /etc/os-release ]]; then
        os_name=$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-$NAME}")
    else
        os_name="не удалось определить"
    fi
    ui_kv "Операционная система" "$os_name"
    ui_kv "Ядро" "$(uname -r)"
    ui_kv "Архитектура" "$(uname -m)"

    if command -v systemd-detect-virt &>/dev/null; then
        virt=$(systemd-detect-virt 2>/dev/null || true)
        [[ "$virt" == "none" ]] && virt="физическая машина"
        ui_kv "Виртуализация" "${virt:-неизвестно}"
    fi

    if command -v dpkg &>/dev/null; then
        ui_kv "Пакеты" "DEB (Debian/Ubuntu)"
    elif command -v rpm &>/dev/null; then
        ui_kv "Пакеты" "RPM (Red Hat/CentOS/Fedora)"
    else
        ui_kv "Пакеты" "не удалось определить"
    fi

    ui_kv "Время работы" "$(uptime_str)"
    ui_kv "Нагрузка (1/5/15)" "$(awk '{printf "%s / %s / %s", $1, $2, $3}' /proc/loadavg)"

    model=$(awk -F': ' '/model name/ {print $2; exit}' /proc/cpuinfo)
    cores=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)
    ui_kv "Модель CPU" "${model:-неизвестно}"
    ui_kv "Ядер CPU" "$cores"

    read -r _ total _ _ _ _ available <<< "$(free -h | awk '/^Mem:/{print}')"
    ui_kv "Память" "$total, доступно $available"

    read -r _ stotal sused _ <<< "$(free -h | awk '/^Swap:/{print}')"
    if [[ "${stotal:-0}" =~ ^0 ]]; then
        ui_kv "Своп" "не используется"
    else
        ui_kv "Своп" "$sused занято из $stotal"
    fi

    read -r fs size used avail pcent _ <<< "$(df -h / 2>/dev/null | tail -1)"
    ui_kv "Диск /" "занято $used из $size ($pcent), свободно $avail"
    ui_kv "Inode /" "$(df -i / 2>/dev/null | awk 'NR==2{print $5}')"

    ui_info "Сеть:"
    while read -r iface addr; do
        [[ -n "$iface" ]] || continue
        printf '%s %s\n' "$iface" "${YELLOW}$addr${NC}"
    done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2" "$4}')

    gw=$(ip route show default 2>/dev/null | awk '/^default/{print $3; exit}')
    printf '\t%s %s\n' "${CYAN}шлюз:${NC}" "${YELLOW}${gw:-нет}${NC}"

    dns=$(awk '/^nameserver/{printf "%s%s", (n++?", ":""), $2}' /etc/resolv.conf 2>/dev/null)
    printf '\t%s %s\n' "${CYAN}DNS:${NC}" "${YELLOW}${dns:-нет}${NC}"

    if command -v systemctl &>/dev/null; then
        failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
        if [[ -z "$failed" ]]; then
            ui_kv "Сломанные сервисы" "нет"
        else
            ui_warn "Сломанные сервисы:"
            printf '%s\n' "$failed" | sed 's/^/  - /'
        fi
    fi

    reboot="нет"
    if [[ -e /run/reboot-required || -e /var/run/reboot-required ]]; then
        reboot="да"
    elif command -v needs-restarting &>/dev/null; then
        needs-restarting -r &>/dev/null || reboot="да"
    fi
    ui_kv "Требуется перезагрузка" "$reboot"

    ui_pause
}

# ─────────────── 2. Процессор ───────────────
show_cpu() {
    local model cores load

    ui_title "ПРОЦЕССОР"

    model=$(awk -F': ' '/model name/ {print $2; exit}' /proc/cpuinfo)
    cores=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)
    load=$(awk '{printf "%s / %s / %s", $1, $2, $3}' /proc/loadavg)

    ui_kv "Модель" "${model:-неизвестно}"
    ui_kv "Ядер" "$cores"
    ui_kv "Загрузка (1/5/15 мин)" "$load"
    echo
    ui_info "Топ процессов по CPU:"
    proc_table 5
    ui_pause
}

# ─────────────── 3. Память ───────────────
show_memory() {
    local total used free buffcache available
    local stotal sused sfree

    ui_title "ПАМЯТЬ"

    read -r _ total used free _ buffcache available <<< "$(free -h | awk '/^Mem:/{print}')"
    ui_kv "Всего" "$total"
    ui_kv "Использовано" "$used"
    ui_kv "Свободно" "$free"
    ui_kv "Буферы/кэш" "$buffcache"
    ui_kv "Доступно" "$available"
    echo

    read -r _ stotal sused sfree <<< "$(free -h | awk '/^Swap:/{print}')"
    ui_kv "Swap всего" "${stotal:-0}"
    ui_kv "Swap использовано" "${sused:-0}"
    ui_kv "Swap свободно" "${sfree:-0}"
    ui_pause
}

# ─────────────── 4. Диски ───────────────
show_disk() {
    local data width

    ui_title "ДИСКИ"

    ui_info "Разделы:"
    data=$(df -h --output=source,size,used,avail,pcent,target 2>/dev/null | tail -n +2)
    width=$(printf '%s\n' "$data" | awk '{ if (length($1) > m) m = length($1) } END { print m + 0 }')
    [[ $width -lt 4 ]] && width=4

    printf '%s\n' "${CYAN}$(pad_l "ФС" "$width") │ $(pad_r "РАЗМЕР" 7) │ $(pad_r "ЗАНЯТО" 7) │ $(pad_r "СВОБОДНО" 8) │ $(pad_r "ИСП." 5) │ ТОЧКА${NC}"
    printf '%s\n' "$data" | while read -r fs size used avail pcent mnt; do
        printf '%s │ %s │ %s │ %s │ %s │ %s\n' \
            "$(pad_l "$fs" "$width")" \
            "${YELLOW}$(pad_r "$size" 7)${NC}" \
            "${YELLOW}$(pad_r "$used" 7)${NC}" \
            "${YELLOW}$(pad_r "$avail" 8)${NC}" \
            "${YELLOW}$(pad_r "$pcent" 5)${NC}" \
            "$mnt"
    done

    echo
    ui_info "Устройства:"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null | grep -v loop
    ui_pause
}

# ─────────────── 5. Сеть ───────────────
show_network() {
    local iface addr gw gw6 dns v6found=0

    ui_title "СЕТЬ"

    ui_info "IPv4-адреса:"
    while read -r iface addr; do
        [[ -z "$iface" ]] && continue
        ui_kv "$iface" "$addr"
    done < <(ip -o -4 addr show 2>/dev/null | awk '{print $2, $4}')
    echo

    gw=$(ip route 2>/dev/null | awk '/^default/ {print $3; exit}')
    ui_kv "Шлюз IPv4" "${gw:-нет}"
    echo

    ui_info "IPv6-адреса:"
    while read -r iface addr scope; do
        [[ -z "$iface" ]] && continue
        ui_kv "$iface" "$addr (${scope:-—})"
        v6found=1
    done < <(ip -o -6 addr show 2>/dev/null | awk '{print $2, $4, $6}')
    [[ $v6found -eq 0 ]] && ui_warn "IPv6 не настроен."

    gw6=$(ip -6 route 2>/dev/null | awk '/^default/ {print $3; exit}')
    [[ -n "$gw6" ]] && ui_kv "Шлюз IPv6" "$gw6"

    echo
    dns=$(awk '/^nameserver/{printf "%s%s", (n++?", ":""), $2}' /etc/resolv.conf 2>/dev/null)
    ui_kv "DNS" "${dns:-нет}"
    ui_pause
}

# ─────────────── 6. Процессы ───────────────
show_processes() {
    ui_title "ПРОЦЕССЫ"
    proc_table 10
    ui_pause
}

# ─────────────── 7. Сервисы ───────────────
show_services() {
    local failed running reboot

    ui_title "СЕРВИСЫ И ПЕРЕЗАГРУЗКА"

    if ! command -v systemctl &>/dev/null; then
        ui_warn "systemd не обнаружен"
        ui_pause
        return 0
    fi

    running=$(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | wc -l)
    failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')

    ui_kv "Запущено сервисов" "$running"
    if [[ -z "$failed" ]]; then
        ui_kv "Упавших сервисов" "нет"
    else
        ui_kv "Упавших сервисов" "$(printf '%s\n' "$failed" | wc -l)"
        echo
        ui_warn "Список:"
        printf '%s\n' "$failed" | sed 's/^/  - /'
    fi

    echo
    reboot="нет"
    if [[ -e /run/reboot-required || -e /var/run/reboot-required ]]; then
        reboot="да"
    elif command -v needs-restarting &>/dev/null; then
        needs-restarting -r &>/dev/null || reboot="да"
    fi
    ui_kv "Требуется перезагрузка" "$reboot"
    ui_pause
}

# ─────────────── Основной цикл ───────────────
while true; do
    ui_title "СИСТЕМНАЯ ИНФОРМАЦИЯ"
    ui_item 1 "Основная информация"
    ui_item 2 "Процессор"
    ui_item 3 "Память"
    ui_item 4 "Диски"
    ui_item 5 "Сеть"
    ui_item 6 "Процессы"
    ui_item 7 "Сервисы и перезагрузка"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 7
    read -r choice

    case "$choice" in
        1) show_overview ;;
        2) show_cpu ;;
        3) show_memory ;;
        4) show_disk ;;
        5) show_network ;;
        6) show_processes ;;
        7) show_services ;;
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
