#!/bin/bash
# =============================================================================
# lib.sh — общая библиотека набора server-scripts.
#
# Что содержит:
#   - палитру и функции оформления (ui_*): заголовок, пункты меню, пауза,
#     сообщения «успех/ошибка/предупреждение/информация», пара «подпись: значение»;
#   - метки результата проверки (mark_ok/mark_bad/mark_warn);
#   - выравнивание таблиц с учётом кириллицы (pad_l/pad_r);
#   - подтверждение действия (confirm), склонение (plural), форматирование
#     интервалов времени (fmt_time/fmt_value);
#   - определение пакетного менеджера и активного фаервола.
#
# Подключение (из любого скрипта набора, лежащего рядом с этим файлом):
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   . "$SCRIPT_DIR/lib.sh"
#
# Настройки: не требуются. Файл подключается, но сам по себе не выполняется.
# Требования: bash 4.0+.
#
# Автор: Urdin-at <urdin@yandex.ru>
# Версия: 1.0
# =============================================================================

# Защита от повторного подключения: вложенные вызовы не переопределяют функции.
if [[ -n "${SCR_LIB_LOADED:-}" ]]; then
    return 0
fi
SCR_LIB_LOADED=1
# shellcheck disable=SC2034  # версия библиотеки: метка для диагностики
SCR_LIB_VERSION="1.0"

# ─────────────── Палитра ───────────────
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
# shellcheck disable=SC2034  # BLUE входит в единую палитру всех скриптов
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
NC=$'\033[0m'

# ─────────────── Оформление ───────────────

# Рамка с заголовком без очистки экрана: нужна там, где заголовок
# печатается поверх уже выведенных данных.
ui_header() {
    printf '%s\n' "${CYAN}══════════════════════════════════════════════════════${NC}"
    printf '%s\n' "${BOLD}${YELLOW}  $*${NC}"
    printf '%s\n' "${CYAN}══════════════════════════════════════════════════════${NC}"
}

# Заголовок экрана: очищает терминал и печатает рамку.
ui_title() {
    clear 2>/dev/null || true
    ui_header "$@"
}

# Пункт меню: номер зелёным, текст обычным.
ui_item() { printf ' %s\n' "${GREEN}$1)${NC} $2"; }

# Приглашение выбора: аргумент — максимальный номер пункта.
ui_ask() { printf '%s' "${GREEN}Выберите пункт [0-$1]: ${NC}"; }

# Чтение строки в меню. При EOF (Ctrl+D, конец неинтерактивного ввода) —
# сообщение и корректный выход: иначе цикл меню бесконечно печатает «Неверный выбор».
read_line() {
    local __target=$1
    # shellcheck disable=SC2229  # read получает имя переменной, а не значение
    if ! IFS= read -r "$__target"; then
        printf '\n'
        ui_warn "Ввод завершён."
        exit 0
    fi
}

# Пауза после информационного вывода: ждём любую клавишу, затем очищаем экран,
# чтобы вернуться в то же меню, а не оставить старый вывод на экране.
ui_pause() {
    printf '\n%s' "${YELLOW}Нажмите любую клавишу для продолжения...${NC}"
    read -rsn1 || true
    printf '\n'
    clear 2>/dev/null || true
}

ui_ok()   { printf '%s\n' "${GREEN}$*${NC}"; }
ui_err()  { printf '%s\n' "${RED}$*${NC}"; }
ui_warn() { printf '%s\n' "${YELLOW}$*${NC}"; }
ui_info() { printf '%s\n' "${CYAN}$*${NC}"; }

# Пара «подпись: значение»: подпись циан, значение жёлтым.
ui_kv() { printf '%s %s\n' "${CYAN}$1:${NC}" "${YELLOW}$2${NC}"; }

# Метки результата проверки — для аудита и диагностики.
mark_ok()   { printf ' %s✓%s %s\n' "${GREEN}" "${NC}" "$*"; }
mark_bad()  { printf ' %s✗%s %s\n' "${RED}" "${NC}" "$*"; }
mark_warn() { printf ' %s!%s %s\n' "${YELLOW}" "${NC}" "$*"; }

# ─────────────── Выравнивание таблиц ───────────────

# Дополнить строку пробелами справа до ширины w (в символах, не в байтах).
pad_l() {
    local s="$1" w="$2" n=${#1}
    printf '%s' "$s"
    (( n < w )) && printf '%*s' $((w - n)) ''
    return 0
}

# Дополнить строку пробелами слева до ширины w (выравнивание чисел вправо).
pad_r() {
    local s="$1" w="$2" n=${#1}
    (( n < w )) && printf '%*s' $((w - n)) ''
    printf '%s' "$s"
    return 0
}

# ─────────────── Подтверждение ───────────────

# Спросить подтверждение в стиле меню: 1) Да / 2) Нет.
# Возвращает 0 только при явном выборе «Да»; пустой ввод и EOF — отказ.
confirm() {
    local answer
    printf '\n%s\n' "${YELLOW}$1${NC}"
    printf ' %s1)%s Да\n' "$GREEN" "$NC"
    printf ' %s2)%s Нет\n' "$GREEN" "$NC"
    printf '%s' "${GREEN}Выберите пункт [1-2]: ${NC}"
    read -r answer || return 1
    [[ "$answer" == "1" ]]
}

# ─────────────── Склонение и интервалы ───────────────

# Склонение по числу: plural 5 неделя недели недель → «недель».
plural() {
    local n=$1 one=$2 few=$3 many=$4 m
    m=$((n % 100))
    if (( m >= 11 && m <= 14 )); then
        printf '%s' "$many"
    else
        case $((n % 10)) in
            1) printf '%s' "$one" ;;
            2|3|4) printf '%s' "$few" ;;
            *) printf '%s' "$many" ;;
        esac
    fi
}

# Секунды → крупные единицы, только если значение кратно: 600 → «10 минут».
# Некратное значение остаётся в секундах — так его можно сверить с конфигом.
fmt_time() {
    local v=$1 n
    [[ "$v" =~ ^[0-9]+$ ]] || { printf '%s' "$v"; return; }

    if (( v >= 604800 && v % 604800 == 0 )); then
        n=$((v / 604800)); printf '%s %s' "$n" "$(plural "$n" неделя недели недель)"
    elif (( v >= 86400 && v % 86400 == 0 )); then
        n=$((v / 86400)); printf '%s %s' "$n" "$(plural "$n" день дня дней)"
    elif (( v >= 3600 && v % 3600 == 0 )); then
        n=$((v / 3600)); printf '%s %s' "$n" "$(plural "$n" час часа часов)"
    elif (( v >= 60 && v % 60 == 0 )); then
        n=$((v / 60)); printf '%s %s' "$n" "$(plural "$n" минута минуты минут)"
    else
        printf '%s %s' "$v" "$(plural "$v" секунда секунды секунд)"
    fi
}

# Значение из конфига (600, 10m, 2h, 1d, 1w) → человеко-читаемый вид.
fmt_value() {
    local v=$1 n u

    if [[ "$v" =~ ^([0-9]+)([smhdw])$ ]]; then
        n=${BASH_REMATCH[1]}
        u=${BASH_REMATCH[2]}
        case "$u" in
            s) fmt_time "$n" ;;
            m) fmt_time "$((n * 60))" ;;
            h) fmt_time "$((n * 3600))" ;;
            d) fmt_time "$((n * 86400))" ;;
            w) fmt_time "$((n * 604800))" ;;
        esac
    elif [[ "$v" =~ ^[0-9]+$ ]]; then
        fmt_time "$v"
    else
        printf '%s' "$v"
    fi
}

# ─────────────── Системные определения ───────────────

# Пакетный менеджер: apt|dnf|yum|zypper|pacman|unknown.
detect_package_manager() {
    if command -v apt &>/dev/null; then
        echo "apt"
    elif command -v dnf &>/dev/null; then
        echo "dnf"
    elif command -v yum &>/dev/null; then
        echo "yum"
    elif command -v zypper &>/dev/null; then
        echo "zypper"
    elif command -v pacman &>/dev/null; then
        echo "pacman"
    else
        echo "unknown"
    fi
}

# Активный фаервол: ufw|firewalld|nftables|iptables|iptables-norules|none.
# Порядок важен: сначала проверяются надстройки, затем чистый iptables.
detect_firewall() {
    local rules

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        echo "ufw"; return
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "firewalld"; return
    fi
    if command -v nft >/dev/null 2>&1 && systemctl is-active --quiet nftables 2>/dev/null; then
        echo "nftables"; return
    fi
    if command -v iptables >/dev/null 2>&1; then
        rules=$(iptables -S 2>/dev/null | wc -l)
        if [[ ${rules:-0} -gt 1 ]]; then echo "iptables"; else echo "iptables-norules"; fi
        return
    fi
    echo "none"
}

# Строка состояния фаервола для шапки и диагностики.
show_firewall_status() {
    local fw rules
    fw=$(detect_firewall)

    case "$fw" in
        ufw)
            printf ' Фаервол: %s\n' "${GREEN}ufw — активен${NC}" ;;
        firewalld)
            printf ' Фаервол: %s\n' "${GREEN}firewalld — активен${NC}" ;;
        nftables)
            printf ' Фаервол: %s\n' "${GREEN}nftables — активен${NC}" ;;
        iptables)
            rules=$(iptables -S 2>/dev/null | wc -l)
            printf ' Фаервол: %s\n' "${GREEN}iptables — есть правила (${rules})${NC}" ;;
        iptables-norules)
            printf ' Фаервол: %s\n' "${RED}iptables — правил нет${NC}" ;;
        *)
            printf ' Фаервол: %s\n' "${YELLOW}не обнаружен${NC}" ;;
    esac
}
