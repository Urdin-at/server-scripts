#!/bin/bash
# =============================================================================
# cron.sh — задания по расписанию: cron и systemd-таймеры.
#
# Меню:
#   1. Задания cron — crontab текущего пользователя (обычно root);
#   2. Системные задания — /etc/crontab, /etc/cron.d, cron.{hourly,daily,...};
#   3. Systemd-таймеры — список, следующее и последнее срабатывание;
#   4. Добавить задание — шаблоны расписания или своё;
#   5. Удалить задание — по номеру, с подтверждением;
#   6. История запусков — журнал cron и таймеров.
#
# Настройки: не требуются. Изменяющие действия выполняются с подтверждением.
#
# Требования: bash; crontab (пакет cron/cronie) или systemd; root для системных.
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

has_crontab() { command -v crontab &>/dev/null; }

# ─────────────── 1. Cron текущего пользователя ───────────────
show_user_cron() {
    local out n=0

    ui_title "ЗАДАНИЯ CRON: $(id -un)"

    if ! has_crontab; then
        ui_warn "Команда crontab не найдена (пакет cron не установлен)"
        ui_pause
        return 0
    fi

    out=$(crontab -l 2>/dev/null)
    if [[ -z "$out" ]]; then
        ui_warn "Заданий нет"
        ui_pause
        return 0
    fi

    printf '%s\n' "${CYAN}$(printf '%-4s' '№') РАСПИСАНИЕ / КОМАНДА${NC}"
    while IFS= read -r line; do
        [[ -z "${line// }" ]] && continue
        n=$((n + 1))
        if [[ "$line" == \#* ]]; then
            printf '%s%3d%s %s\n' "$BLUE" "$n" "$NC" "$line"
        else
            printf '%s%3d%s %s\n' "$YELLOW" "$n" "$NC" "$line"
        fi
    done <<< "$out"

    echo
    ui_kv "Всего строк" "$n"
    ui_info "Служба: $(systemctl is-active cron 2>/dev/null || systemctl is-active crond 2>/dev/null || echo 'неизвестно')"
    ui_pause
}

# ─────────────── 2. Системные задания ───────────────
show_system_cron() {
    local d f

    ui_title "СИСТЕМНЫЕ ЗАДАНИЯ"

    if [[ -f /etc/crontab ]]; then
        ui_info "/etc/crontab:"
        grep -vE '^[[:space:]]*(#|$)' /etc/crontab | sed 's/^/  /'
    else
        ui_warn "/etc/crontab отсутствует"
    fi

    echo
    ui_info "/etc/cron.d:"
    if compgen -G "/etc/cron.d/*" >/dev/null; then
        for f in /etc/cron.d/*; do
            [[ -f "$f" ]] || continue
            printf '  %s\n' "$f"
            grep -vE '^[[:space:]]*(#|$)' "$f" | sed 's/^/    /'
        done
    else
        printf '  пусто\n'
    fi

    echo
    for d in hourly daily weekly monthly; do
        ui_info "/etc/cron.$d:"
        if compgen -G "/etc/cron.$d/*" >/dev/null; then
            ls -1 "/etc/cron.$d" | sed 's/^/  /'
        else
            printf '  пусто\n'
        fi
    done
    ui_pause
}

# ─────────────── 3. Systemd-таймеры ───────────────
show_timers() {
    ui_title "SYSTEMD-ТАЙМЕРЫ"

    if ! command -v systemctl &>/dev/null; then
        ui_err "systemd не обнаружен"
        ui_pause
        return 1
    fi

    systemctl list-timers --all --no-pager 2>/dev/null | sed 's/^/  /'
    ui_pause
}

# ─────────────── 4. Добавить ───────────────
add_job() {
    local choice sched cmd label tmp

    ui_title "НОВОЕ ЗАДАНИЕ CRON"

    if ! has_crontab; then
        ui_warn "Команда crontab не найдена (пакет cron не установлен)"
        ui_pause
        return 0
    fi

    echo
    ui_item 1 "Каждый час (в начале часа)"
    ui_item 2 "Ежедневно в 03:00"
    ui_item 3 "Еженедельно, воскресенье 03:00"
    ui_item 4 "Ежемесячно, 1-е число 03:00"
    ui_item 5 "Своё расписание"
    ui_item 0 "Назад"
    echo
    ui_ask 5
    read -r choice

    case "$choice" in
        1) sched="0 * * * *" ;;
        2) sched="0 3 * * *" ;;
        3) sched="0 3 * * 0" ;;
        4) sched="0 3 1 * *" ;;
        5)
            printf '%s' "${GREEN}Расписание (5 полей, например «30 2 * * 1»): ${NC}"
            read -r sched
            if ! [[ "$sched" =~ ^([^[:space:]]+[[:space:]]+){4}[^[:space:]]+$ ]]; then
                ui_err "Нужно ровно 5 полей"
                ui_pause
                return 1
            fi
            ;;
        0) return 0 ;;
        *) ui_err "Неверный выбор"; sleep 1; return 1 ;;
    esac

    printf '%s' "${GREEN}Команда: ${NC}"
    read -r cmd
    if [[ -z "$cmd" ]]; then
        ui_err "Команда не может быть пустой"
        ui_pause
        return 1
    fi

    printf '%s' "${GREEN}Метка (для поиска, необязательно): ${NC}"
    read -r label
    [[ -z "$label" ]] && label="scr-job-$(date +%s)"

    echo
    ui_info "Будет добавлено:"
    ui_kv "Расписание" "$sched"
    ui_kv "Команда" "$cmd"
    ui_kv "Метка" "$label"

    if ! confirm "Добавить задание?"; then
        return 0
    fi

    tmp=$(mktemp)
    {
        crontab -l 2>/dev/null
        printf '\n# scr:%s\n%s %s\n' "$label" "$sched" "$cmd"
    } > "$tmp"

    if crontab "$tmp"; then
        ui_ok "Задание добавлено (метка: $label)"
    else
        ui_err "Не удалось записать crontab"
    fi
    rm -f "$tmp"
    ui_pause
}

# ─────────────── 5. Удалить ───────────────
delete_job() {
    local out choice
    local -a jobs=() nums=()

    ui_title "УДАЛЕНИЕ ЗАДАНИЯ"

    if ! has_crontab; then
        ui_warn "Команда crontab не найдена"
        ui_pause
        return 0
    fi

    out=$(crontab -l 2>/dev/null)
    if [[ -z "$out" ]]; then
        ui_warn "Заданий нет"
        ui_pause
        return 0
    fi

    local n=0 i=0 line
    while IFS= read -r line; do
        n=$((n + 1))
        [[ -z "${line// }" ]] && continue
        [[ "$line" == \#* ]] && continue
        jobs+=("$line")
        nums+=("$n")
        i=$((i + 1))
        printf ' %s%2d)%s %s\n' "$GREEN" "$i" "$NC" "$line"
    done <<< "$out"

    if [[ ${#jobs[@]} -eq 0 ]]; then
        ui_warn "Активных заданий нет"
        ui_pause
        return 0
    fi

    printf ' %s 0)%s Назад\n' "$GREEN" "$NC"
    echo
    printf '%s' "${GREEN}Выберите задание [0-${#jobs[@]}]: ${NC}"
    read -r choice

    [[ "$choice" == "0" || -z "$choice" ]] && return 0
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#jobs[@]} )); then
        ui_err "Неверный выбор"
        ui_pause
        return 1
    fi

    local idx=$((choice - 1))
    ui_kv "Удалить" "${jobs[$idx]}"

    if ! confirm "Задание будет удалено вместе с меткой над ним. Продолжить?"; then
        return 0
    fi

    local real=${nums[$idx]}
    local prev=$((real - 1))
    local tmp
    tmp=$(mktemp)

    # удаляем строку задания и метку "# scr:" непосредственно над ней
    awk -v del="$real" -v prev="$prev" '
        { lines[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) {
                if (i == del) continue
                if (i == prev && lines[i] ~ /^# scr:/) continue
                print lines[i]
            }
        }
    ' <<< "$out" > "$tmp"

    if crontab "$tmp"; then
        ui_ok "Задание удалено"
    else
        ui_err "Не удалось обновить crontab"
    fi
    rm -f "$tmp"
    ui_pause
}

# ─────────────── 6. История ───────────────
show_history() {
    local unit

    ui_title "ИСТОРИЯ ЗАПУСКОВ"

    if ! command -v journalctl &>/dev/null; then
        ui_err "journalctl не найден"
        ui_pause
        return 1
    fi

    for unit in cron crond cronie; do
        if systemctl cat "${unit}.service" &>/dev/null; then
            ui_info "Журнал ${unit}.service:"
            journalctl -u "$unit" -n 20 --no-pager 2>/dev/null | sed 's/^/  /'
            ui_pause
            return 0
        fi
    done

    ui_warn "Служба cron не найдена"
    ui_pause
}

# ─────────────── Основной цикл ───────────────
while true; do
    ui_title "ЗАДАНИЯ ПО РАСПИСАНИЮ"
    ui_item 1 "Задания cron ($(id -un))"
    ui_item 2 "Системные задания"
    ui_item 3 "Systemd-таймеры"
    ui_item 4 "Добавить задание"
    ui_item 5 "Удалить задание"
    ui_item 6 "История запусков"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 6
    read -r choice

    case "$choice" in
        1) show_user_cron ;;
        2) show_system_cron ;;
        3) show_timers ;;
        4) add_job ;;
        5) delete_job ;;
        6) show_history ;;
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
