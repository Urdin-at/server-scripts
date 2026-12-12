#!/bin/bash
# =============================================================================
# security_audit.sh — базовый аудит безопасности Linux-хоста.
#
# Меню:
#   1. Сводка — быстрый список проверок и найденных проблем;
#   2. SSH — эффективные настройки sshd;
#   3. Открытые порты — слушающие сокеты и процессы;
#   4. Обновления — доступные обновления, отдельно безопасности;
#   5. Права и SUID — suid-файлы, доступные на запись, права ключей;
#   6. Учётные записи — UID 0, пустые пароли, sudo, сроки действия;
#   7. Входы и блокировки — последние входы, неудачные попытки, faillock.
#
# Настройки: не требуются. Скрипт только читает данные, ничего не меняет.
#
# Требования: bash; команды ss, find, stat, awk; sshd, apt/dnf — по наличию.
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

# Эффективное значение параметра sshd
sshd_get() {
    local key=$1
    if command -v sshd &>/dev/null; then
        sshd -T 2>/dev/null | awk -v k="$key" '$1==k {print $2; exit}'
    else
        grep -hiE "^[[:space:]]*${key}[[:space:]]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
            | awk '{print $2; exit}'
    fi
}

# ─────────────── 1. Сводка ───────────────
show_summary() {
    local problems=0 val uid0 empties secupd perm
    local rootlogin passauth pubkey

    ui_title "СВОДКА БЕЗОПАСНОСТИ"

    rootlogin=$(sshd_get permitrootlogin)
    case "${rootlogin:-yes}" in
        no) mark_ok "Вход root по SSH запрещён" ;;
        prohibit-password|without-password) mark_ok "Root по SSH — только по ключу" ;;
        *) mark_bad "Root может входить по паролю (PermitRootLogin=${rootlogin:-yes})"; problems=$((problems + 1)) ;;
    esac

    passauth=$(sshd_get passwordauthentication)
    if [[ "${passauth:-yes}" == "no" ]]; then
        mark_ok "Вход по паролю запрещён (только ключи)"
    else
        mark_warn "Вход по паролю разрешён (PasswordAuthentication=${passauth:-yes})"
    fi

    pubkey=$(sshd_get pubkeyauthentication)
    [[ "${pubkey:-yes}" == "yes" ]] && mark_ok "Вход по ключам разрешён" || { mark_bad "Вход по ключам запрещён"; problems=$((problems + 1)); }

    uid0=$(awk -F: '$3==0 {print $1}' /etc/passwd | grep -vx root | paste -sd' ' -)
    if [[ -z "$uid0" ]]; then
        mark_ok "Лишних пользователей с UID 0 нет"
    else
        mark_bad "UID 0 кроме root: $uid0"
        problems=$((problems + 1))
    fi

    empties=$(awk -F: '$2=="" {print $1}' /etc/shadow 2>/dev/null | paste -sd' ' -)
    if [[ -z "$empties" ]]; then
        mark_ok "Пустых паролей нет"
    else
        mark_bad "Пустые пароли: $empties"
        problems=$((problems + 1))
    fi

    perm=$(stat -c '%a' /etc/ssh/ssh_host_ed25519_key 2>/dev/null)
    if [[ -z "$perm" ]]; then
        mark_warn "Ключ хоста ed25519 не найден"
    elif [[ "$perm" == "600" ]]; then
        mark_ok "Права на ключ хоста 600"
    else
        mark_bad "Права на ключ хоста: $perm (нужно 600)"
        problems=$((problems + 1))
    fi

    if command -v apt &>/dev/null; then
        secupd=$(apt list --upgradable 2>/dev/null | grep -ci security || true)
        if [[ "${secupd:-0}" -eq 0 ]]; then
            mark_ok "Обновлений безопасности не найдено"
        else
            mark_bad "Обновлений безопасности: $secupd"
            problems=$((problems + 1))
        fi
    elif command -v dnf &>/dev/null; then
        secupd=$(dnf -q check-update --security 2>/dev/null | grep -c '^[a-zA-Z0-9]' || true)
        [[ "${secupd:-0}" -eq 0 ]] && mark_ok "Обновлений безопасности не найдено" \
            || { mark_bad "Обновлений безопасности: $secupd"; problems=$((problems + 1)); }
    fi

    if command -v systemctl &>/dev/null; then
        local failed
        failed=$(systemctl --failed --no-legend --plain 2>/dev/null | wc -l)
        if [[ "$failed" -eq 0 ]]; then
            mark_ok "Упавших сервисов нет"
        else
            mark_warn "Упавших сервисов: $failed"
        fi
    fi

    echo
    if [[ $problems -eq 0 ]]; then
        ui_ok "Проблем не обнаружено"
    else
        ui_err "Найдено проблем: $problems"
    fi
    ui_pause
}

# ─────────────── 2. SSH ───────────────
show_ssh() {
    local key val

    ui_title "SSH-КОНФИГУРАЦИЯ"

    if ! command -v sshd &>/dev/null && [[ ! -f /etc/ssh/sshd_config ]]; then
        ui_warn "sshd не обнаружен"
        ui_pause
        return 0
    fi

    ui_info "Эффективные настройки:"
    for key in port permitrootlogin passwordauthentication pubkeyauthentication \
               kbdinteractiveauthentication maxauthtries x11forwarding allowtcpforwarding; do
        val=$(sshd_get "$key")
        ui_kv "$key" "${val:-не задан}"
    done

    echo
    ui_info "Файлы конфигурации:"
    printf '  %s\n' /etc/ssh/sshd_config
    ls -1 /etc/ssh/sshd_config.d/*.conf 2>/dev/null | sed 's/^/  /'

    echo
    ui_info "Права на ключи хоста:"
    stat -c '  %a %U:%G %n' /etc/ssh/ssh_host_*_key 2>/dev/null
    ui_pause
}

# ─────────────── 3. Открытые порты ───────────────
show_ports() {
    local data

    ui_title "ОТКРЫТЫЕ ПОРТЫ"

    if ! command -v ss &>/dev/null; then
        ui_err "Команда ss не найдена"
        ui_pause
        return 1
    fi

    data=$(ss -tulpnH 2>/dev/null | awk '{print $1, $5, $7}')
    if [[ -z "$data" ]]; then
        ui_warn "Слушающих сокетов не найдено"
        ui_pause
        return 0
    fi

    printf '%s\n' "${CYAN}$(printf '%-6s' 'ПРОТО') $(printf '%-24s' 'АДРЕС') ПРОЦЕСС${NC}"
    printf '%s\n' "$data" | while read -r proto addr proc; do
        local name=""
        [[ "$proc" == users:* ]] && name=$(printf '%s' "$proc" | sed 's/users:(("//; s/".*//')
        [[ -z "$name" ]] && name="—"

        local color="$NC"
        case "$addr" in
            0.0.0.0:*|\[::\]:*|*:*) color="$YELLOW" ;;
        esac
        printf '%s%-6s%s %s%-24s%s %s\n' "$color" "$proto" "$NC" "$YELLOW" "$addr" "$NC" "$name"
    done

    echo
    ui_info "Адреса 0.0.0.0 и [::] означают приём на всех интерфейсах."
    ui_pause
}

# ─────────────── 4. Обновления ───────────────
show_updates() {
    local total=0 sec=0 list

    ui_title "ОБНОВЛЕНИЯ СИСТЕМЫ"

    if command -v apt &>/dev/null; then
        list=$(apt list --upgradable 2>/dev/null | grep -v '^Listing' || true)
        total=$(printf '%s\n' "$list" | grep -c '/' || true)
        sec=$(printf '%s\n' "$list" | grep -ci security || true)

        ui_kv "Доступно обновлений" "${total:-0}"
        ui_kv "Из них безопасности" "${sec:-0}"
        echo
        if [[ "${total:-0}" -gt 0 ]]; then
            ui_info "Первые 20:"
            printf '%s\n' "$list" | head -20 | sed 's/^/  /'
        else
            ui_ok "Обновлений нет"
        fi
    elif command -v dnf &>/dev/null; then
        list=$(dnf -q check-update 2>/dev/null || true)
        total=$(printf '%s\n' "$list" | grep -c '^[a-zA-Z0-9]' || true)
        ui_kv "Доступно обновлений" "${total:-0}"
        echo
        printf '%s\n' "$list" | head -20 | sed 's/^/  /'
    else
        ui_err "Не найден пакетный менеджер apt или dnf"
    fi

    echo
    if [[ -e /run/reboot-required ]]; then
        ui_warn "Требуется перезагрузка"
    else
        ui_info "Перезагрузка не требуется"
    fi
    ui_pause
}

# ─────────────── 5. Права и SUID ───────────────
show_perms() {
    local suid ww keys

    ui_title "ПРАВА И SUID"

    ui_info "Файлы с флагом SUID:"
    suid=$(find / -xdev -type f -perm -4000 2>/dev/null | head -40)
    if [[ -z "$suid" ]]; then
        ui_warn "  не найдено"
    else
        printf '%s\n' "$suid" | while read -r f; do
            printf '  %s\n' "$f"
        done
    fi

    echo
    ui_info "Файлы в /etc, доступные на запись всем:"
    ww=$(find /etc -xdev -type f -perm -0002 2>/dev/null | head -20)
    [[ -z "$ww" ]] && printf '  не найдено\n' || printf '%s\n' "$ww" | sed 's/^/  /'

    echo
    ui_info "Права на ключи:"
    keys=$(stat -c '%a %U:%G %n' /etc/ssh/ssh_host_*_key /root/.ssh/* /home/*/.ssh/* 2>/dev/null)
    [[ -z "$keys" ]] && printf '  ключей не найдено\n' || printf '%s\n' "$keys" | sed 's/^/  /'

    echo
    ui_info "Файлы с нестандартными правами в /root/.ssh (ожидается 600/700):"
    find /root/.ssh -maxdepth 1 \( -type f -o -type d \) -printf '  %m %p\n' 2>/dev/null
    ui_pause
}

# ─────────────── 6. Учётные записи ───────────────
show_accounts() {
    local uid0 empties sudo_users rootage

    ui_title "УЧЁТНЫЕ ЗАПИСИ"

    uid0=$(awk -F: '$3==0 {print "  " $1 " (UID 0)"}' /etc/passwd)
    ui_info "Пользователи с UID 0:"
    printf '%s\n' "$uid0"

    echo
    empties=$(awk -F: '$2=="" {print "  " $1}' /etc/shadow 2>/dev/null)
    ui_info "Пустые пароли:"
    [[ -z "$empties" ]] && printf '  не найдено\n' || printf '%s\n' "$empties"

    echo
    ui_info "Пользователи с оболочкой:"
    awk -F: '$7 !~ /(nologin|false|sync|shutdown|halt)$/ {printf "  %s (UID %s, %s)\n", $1, $3, $7}' /etc/passwd

    echo
    ui_info "Группа sudo:"
    sudo_users=$(getent group sudo 2>/dev/null | cut -d: -f4)
    [[ -z "$sudo_users" ]] && printf '  пусто\n' || printf '  %s\n' "$sudo_users"

    echo
    ui_info "Срок действия учётной записи root:"
    rootage=$(chage -l root 2>/dev/null | grep -E 'Password expires|Account expires|Last password change')
    [[ -z "$rootage" ]] && printf '  нет данных\n' || printf '%s\n' "$rootage" | sed 's/^/  /'
    ui_pause
}

# ─────────────── 7. Входы и блокировки ───────────────
show_logins() {
    ui_title "ВХОДЫ И БЛОКИРОВКИ"

    echo
    ui_info "Последние успешные входы:"
    if command -v last &>/dev/null; then
        last -n 10 2>/dev/null | head -10 | sed 's/^/  /'
    else
        printf '  команда last не найдена\n'
    fi

    echo
    ui_info "Неудачные попытки входа:"
    if command -v lastb &>/dev/null; then
        local bad
        bad=$(lastb -n 10 2>/dev/null | head -10)
        [[ -z "$bad" ]] && printf '  нет данных\n' || printf '%s\n' "$bad" | sed 's/^/  /'
    else
        journalctl -u ssh -g 'Failed password' -n 10 --no-pager 2>/dev/null | sed 's/^/  /' \
            || printf '  нет данных\n'
    fi

    echo
    ui_info "Блокировки faillock:"
    if command -v faillock &>/dev/null; then
        local fl
        fl=$(faillock 2>/dev/null | head -20)
        [[ -z "$fl" ]] && printf '  нет данных\n' || printf '%s\n' "$fl" | sed 's/^/  /'
    else
        printf '  faillock не найден\n'
    fi
    ui_pause
}

# ─────────────── Основной цикл ───────────────
while true; do
    ui_title "АУДИТ БЕЗОПАСНОСТИ"
    ui_item 1 "Сводка"
    ui_item 2 "SSH-конфигурация"
    ui_item 3 "Открытые порты"
    ui_item 4 "Обновления"
    ui_item 5 "Права и SUID"
    ui_item 6 "Учётные записи"
    ui_item 7 "Входы и блокировки"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 7
    read -r choice

    case "$choice" in
        1) show_summary ;;
        2) show_ssh ;;
        3) show_ports ;;
        4) show_updates ;;
        5) show_perms ;;
        6) show_accounts ;;
        7) show_logins ;;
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
