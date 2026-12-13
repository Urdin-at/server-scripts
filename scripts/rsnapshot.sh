#!/bin/bash
# =============================================================================
# rsnapshot.sh — управление резервным копированием через rsnapshot.
#
# Что делает:
#   - ставит rsnapshot и зависимости;
#   - ведёт источники (локальные каталоги и удалённые хосты) и генерирует
#     /etc/rsnapshot.conf только с табами, с бэкапом прежней версии;
#   - запускает уровни alpha/beta/gamma/delta, в том числе в режиме -t;
#   - восстанавливает файлы из снапшотов: поиск, dry-run, возврат на место
#     или в указанный каталог;
#   - пишет /etc/cron.d/rsnapshot с маркером, показывает и отключает задачи;
#   - уведомляет об ошибках и успешных запусках по почте;
#   - выполняет pre/post-хуки (дампы БД и т. п.);
#   - показывает состояние, диагностику, размеры снапшотов, хвост лога;
#   - делает бэкап и восстановление собственной конфигурации менеджера.
#
# Настройки менеджера: /etc/rsnapshot-manager/
#   settings.conf  — параметры (snapshot_root, retain, logfile, ...)
#   hosts/<id>/info.conf     — имя, адрес, пользователь, порт, ключ
#   hosts/<id>/folders.conf  — по одной папке на строку
#   hosts/<id>/exclude.conf  — исключения хоста, по шаблону на строку
#   hooks.conf     — глобальные хуки: строки «pre:команда» и «post:команда»
#   state.conf     — последний запуск и его результат
#   mail.conf      — SMTP-сервер, отправитель и условия (права 600)
#   recipients.conf— адреса получателей, по одному в строке (права 600)
#   msmtprc        — рабочий конфиг msmtp, создаётся автоматически (права 600)
#
# Требования: bash 4.0+, rsnapshot, rsync, openssh-client; msmtp и ca-certificates — для почты.
# Автор: Urdin-at <urdin@yandex.ru>
# Версия: 1.0
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

SCRIPT_VERSION="1.0"
MGR_DIR="${RSN_MGR_DIR:-/etc/rsnapshot-manager}"
SETTINGS_FILE="$MGR_DIR/settings.conf"
SOURCES_FILE="$MGR_DIR/sources.list"   # старый формат, только для переноса
HOSTS_DIR="$MGR_DIR/hosts"
HOOKS_FILE="$MGR_DIR/hooks.conf"
EXCLUDES_DIR="$MGR_DIR/excludes"
STATE_FILE="$MGR_DIR/state.conf"
MAIL_FILE="$MGR_DIR/mail.conf"
RECIPIENTS_FILE="$MGR_DIR/recipients.conf"
MSMTPRC="$MGR_DIR/msmtprc"
LOG_DIR="${RSN_LOG_DIR:-/var/log/rsnapshot-manager}"
MAIL_LOG="$LOG_DIR/mail.log"
CHANGE_LOG="$LOG_DIR/changes.log"
LOCK_FILE="$MGR_DIR/.lock"
RSN_CONF="${RSN_CONF:-/etc/rsnapshot.conf}"
CRON_FILE="${RSN_CRON:-/etc/cron.d/rsnapshot}"
HISTORY_DIR="$MGR_DIR/history"
HISTORY_INDEX="$HISTORY_DIR/index.tsv"
LAST_CONF_INFO="$MGR_DIR/last-generated.tsv"   # время, путь, sha256
MANUAL_CONF="$MGR_DIR/manual.conf"
CRON_MARK="# managed by rsnapshot.sh"

# Уровни rsnapshot: имя и подпись для меню.
LEVELS=(alpha beta gamma delta)
level_title() {
    case "$1" in
        alpha) printf 'alpha — частый (каждые 4 часа)' ;;
        beta)  printf 'beta — ежедневный' ;;
        gamma) printf 'gamma — еженедельный' ;;
        delta) printf 'delta — ежемесячный' ;;
        *)     printf '%s' "$1" ;;
    esac
}

retain_default() {
    case "$1" in
        alpha) printf '6' ;;
        beta)  printf '7' ;;
        gamma) printf '4' ;;
        delta) printf '3' ;;
        *)     printf '0' ;;
    esac
}

cron_default() {
    case "$1" in
        alpha) printf '0 */4 * * *' ;;
        beta)  printf '30 3 * * *' ;;
        gamma) printf '0 4 * * 0' ;;
        delta) printf '0 5 1 * *' ;;
        *)     printf '0 3 * * *' ;;
    esac
}

# ─────────────── Ограничение скорости ───────────────

# rsnapshot/rsync задают bwlimit в КБ/с; показываем ещё и в битах.
human_speed() {
    local kb="${1:-}" bits
    [[ -z "$kb" ]] && { printf '—'; return 0; }
    [[ "$kb" =~ ^[0-9]+$ ]] || { printf '%s КБ/с' "$kb"; return 0; }
    bits=$(( kb * 8000 ))
    awk -v b="$bits" 'BEGIN {
        if (b >= 1000000000)     { v = b / 1000000000; u = "Гбит/с" }
        else if (b >= 1000000)   { v = b / 1000000;    u = "Мбит/с" }
        else if (b >= 1000)      { v = b / 1000;       u = "Кбит/с" }
        else                     { v = b;              u = "бит/с" }
        if (v == int(v)) printf "%.0f %s", v, u
        else             printf "%.1f %s", v, u
    }'
}

# ─────────────── Расшифровка cron ───────────────

# Названия дней недели: формы «по понедельникам» и краткие.
CRON_DOW_LONG=(воскресеньям понедельникам вторникам средам четвергам пятницам субботам)
CRON_MONTHS=(января февраля марта апреля мая июня июля августа сентября октября ноября декабря)

cron_dow_phrase() {
    local d="$1" out="" part sep=""
    local IFS=','
    if [[ "$d" =~ ^[0-7]$ ]]; then
        printf 'по %s' "${CRON_DOW_LONG[$((10#$d % 7))]}"
        return 0
    fi
    if [[ "$d" == "1-5" ]]; then
        printf 'по будням'
        return 0
    fi
    for part in $d; do
        if [[ "$part" =~ ^[0-7]$ ]]; then
            out+="$sep${CRON_DOW_LONG[$((10#$part % 7))]}"
            sep=", "
        else
            out+="$sep$part"
            sep=", "
        fi
    done
    printf 'по %s' "$out"
}

cron_dom_phrase() {
    local dom="$1" mon="$2"
    if [[ "$dom" == */* ]]; then
        local n="${dom#*/}"
        printf 'каждые %s %s' "$n" "$(plural "$n" день дня дней)"
    elif [[ "$dom" =~ ^[0-9]+$ ]]; then
        if [[ "$mon" =~ ^[0-9]+$ ]]; then
            printf '%d %s' "$((10#$dom))" "${CRON_MONTHS[$((10#$mon - 1))]}"
        elif [[ "$dom" == "1" ]]; then
            printf '1-го числа каждого месяца'
        else
            printf '%d-го числа каждого месяца' "$((10#$dom))"
        fi
    else
        printf 'по числам: %s' "$dom"
    fi
}

# Человекочитаемая расшифровка пятипольного cron-выражения.
cron_human() {
    local expr="${1:-}" min hour dom mon dow time_part
    case "$expr" in
        ""|off|OFF|no|none)    printf 'выключено'; return 0 ;;
        @hourly)               printf 'каждый час в :00'; return 0 ;;
        @daily|@midnight)      printf 'ежедневно в 00:00'; return 0 ;;
        @weekly)               printf 'по воскресеньям в 00:00'; return 0 ;;
        @monthly)              printf '1-го числа каждого месяца в 00:00'; return 0 ;;
        @yearly|@annually)     printf '1 января в 00:00'; return 0 ;;
        @reboot)               printf 'при загрузке'; return 0 ;;
    esac
    read -r min hour dom mon dow <<<"$expr"
    if [[ -z "$dow" ]]; then
        printf '%s' "$expr"
        return 0
    fi
    if [[ "$min" == "*" ]]; then
        time_part="каждую минуту"
    elif [[ "$min" == */* ]]; then
        time_part="каждые ${min#*/} $(plural "${min#*/}" минуту минуты минут)"
    elif [[ "$hour" == "*" && "$min" =~ ^[0-9]+$ ]]; then
        time_part=$(printf 'каждый час в :%02d' "$((10#$min))")
    elif [[ "$hour" == */* ]]; then
        time_part="каждые ${hour#*/} $(plural "${hour#*/}" час часа часов)"
        [[ "$min" == "0" ]] || time_part+=$(printf ' в :%02d' "$((10#$min))")
    elif [[ "$min" =~ ^[0-9]+$ && "$hour" =~ ^[0-9]+$ ]]; then
        time_part=$(printf 'в %02d:%02d' "$((10#$hour))" "$((10#$min))")
    else
        printf '%s' "$expr"
        return 0
    fi
    if [[ "$dow" != "*" ]]; then
        printf '%s %s' "$(cron_dow_phrase "$dow")" "$time_part"
    elif [[ "$dom" != "*" ]]; then
        printf '%s %s' "$(cron_dom_phrase "$dom" "$mon")" "$time_part"
    elif [[ "$mon" != "*" ]]; then
        printf 'в месяцы %s %s' "$mon" "$time_part"
    else
        case "$time_part" in
            "в "*) printf 'ежедневно %s' "$time_part" ;;
            *)     printf '%s' "$time_part" ;;
        esac
    fi
}

# ─────────────── Служебные файлы ───────────────

ensure_mgr_dir() {
    [[ -d "$MGR_DIR" ]] || mkdir -p "$MGR_DIR" || return 1
    chmod 700 "$MGR_DIR" 2>/dev/null
    [[ -d "$LOG_DIR" ]] || mkdir -p "$LOG_DIR" 2>/dev/null
    chmod 700 "$LOG_DIR" 2>/dev/null
    if [[ -f "$MGR_DIR/mail.log" && ! -f "$MAIL_LOG" ]]; then
        mv "$MGR_DIR/mail.log" "$MAIL_LOG" 2>/dev/null && chmod 600 "$MAIL_LOG" 2>/dev/null
    fi
    return 0
}

# log_change СООБЩЕНИЕ — журнал изменений конфигурации и действий.
log_change() {
    [[ "${LOG_SUPPRESS:-0}" == 1 ]] && return 0
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    mkdir -p "$LOG_DIR" 2>/dev/null
    chmod 700 "$LOG_DIR" 2>/dev/null
    printf '%s\t%s\t%s\n' "$ts" "${SUDO_USER:-${USER:-root}}" "$*" >> "$CHANGE_LOG" 2>/dev/null
    chmod 600 "$CHANGE_LOG" 2>/dev/null
    return 0
}

# settings_get КЛЮЧ [ПО-УМОЛЧАНИЮ]
settings_get() {
    local key="$1" def="${2:-}" val=""
    if [[ -f "$SETTINGS_FILE" ]]; then
        val=$(awk -F= -v k="$key" '$1==k{sub(/^[^=]*=/,""); print; exit}' "$SETTINGS_FILE")
    fi
    [[ -n "$val" ]] && printf '%s' "$val" || printf '%s' "$def"
}

# settings_set КЛЮЧ ЗНАЧЕНИЕ
settings_set() {
    local key="$1" val="$2" tmp
    ensure_mgr_dir || return 1
    tmp=$(mktemp) || return 1
    if [[ -f "$SETTINGS_FILE" ]]; then
        KEY="$key" VAL="$val" awk -F= 'BEGIN{k=ENVIRON["KEY"]; v=ENVIRON["VAL"]}
            $1==k { if (!done) { print k "=" v; done=1 } ; next }
            { print }
            END { if (!done) print k "=" v }' "$SETTINGS_FILE" > "$tmp"
    else
        printf '%s=%s\n' "$key" "$val" > "$tmp"
    fi
    mv "$tmp" "$SETTINGS_FILE" || return 1
    chmod 600 "$SETTINGS_FILE"
    case "$key" in
        exclude_patterns) log_change "глобальные исключения: ${val:-пусто}" ;;
        cron_*)           log_change "расписание $key: ${val:-выключено}" ;;
        notify_channel)   log_change "уведомления: ${val}" ;;
        *)                log_change "параметр $key: ${val}" ;;
    esac
    return 0
}

state_get() {
    local key="$1" def="${2:-}" val=""
    if [[ -f "$STATE_FILE" ]]; then
        val=$(awk -F= -v k="$key" '$1==k{sub(/^[^=]*=/,""); print; exit}' "$STATE_FILE")
    fi
    [[ -n "$val" ]] && printf '%s' "$val" || printf '%s' "$def"
}

state_set() {
    local key="$1" val="$2" tmp
    ensure_mgr_dir || return 1
    tmp=$(mktemp) || return 1
    if [[ -f "$STATE_FILE" ]]; then
        KEY="$key" VAL="$val" awk -F= 'BEGIN{k=ENVIRON["KEY"]; v=ENVIRON["VAL"]}
            $1==k { if (!done) { print k "=" v; done=1 } ; next }
            { print }
            END { if (!done) print k "=" v }' "$STATE_FILE" > "$tmp"
    else
        printf '%s=%s\n' "$key" "$val" > "$tmp"
    fi
    mv "$tmp" "$STATE_FILE" || return 1
    chmod 600 "$STATE_FILE"
    return 0
}

backup_file() {
    local f="$1" bak
    [[ -f "$f" ]] || return 0
    bak="${f}.bak.$(date +%Y%m%d%H%M%S)"
    cp -p "$f" "$bak" || { ui_err "Не удалось сделать бэкап $f"; return 1; }
    ui_ok "Бэкап: $bak"
    return 0
}

conf_hash() {   # файл → sha256
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
}

# Копия конфига в историю: файл, причина.
history_add() {
    local src="$1" reason="$2" ts name sum i=1 cnt
    [[ -f "$src" ]] || return 0
    mkdir -p "$HISTORY_DIR" && chmod 700 "$HISTORY_DIR" || return 1
    ts=$(date '+%Y%m%d-%H%M%S')
    name="$HISTORY_DIR/rsnapshot.conf.$ts.$reason"
    while [[ -e "$name" ]]; do name="$HISTORY_DIR/rsnapshot.conf.$ts-$i.$reason"; i=$((i + 1)); done
    cp -p "$src" "$name" && chmod 600 "$name" || return 1
    sum=$(conf_hash "$src")
    printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$sum" "$reason" "$src" >> "$HISTORY_INDEX"
    chmod 600 "$HISTORY_INDEX" 2>/dev/null
    cnt=$(find "$HISTORY_DIR" -maxdepth 1 -type f -name 'rsnapshot.conf.*' | wc -l)
    if (( cnt > 50 )); then
        find "$HISTORY_DIR" -maxdepth 1 -type f -name 'rsnapshot.conf.*' -printf '%T@ %p\n' \
            | sort -n | head -n $((cnt - 50)) | cut -d' ' -f2- | while IFS= read -r i; do rm -f "$i"; done
    fi
    return 0
}

# Строка в manual.conf — то, что генератор не умеет и не должен терять.
conf_manual_add() {
    local line="$1"
    [[ -z "$line" ]] && return 0
    mkdir -p "$MGR_DIR" || return 1
    touch "$MANUAL_CONF" && chmod 600 "$MANUAL_CONF"
    grep -Fxq -- "$line" "$MANUAL_CONF" || printf '%s\n' "$line" >> "$MANUAL_CONF"
}

# Конфиг на диске отличается от сгенерированного скриптом?
conf_is_manual() {
    local cur last tmp rc=1
    [[ -f "$RSN_CONF" ]] || return 1
    cur=$(conf_hash "$RSN_CONF")
    if [[ -s "$LAST_CONF_INFO" ]]; then
        last=$(awk -F'\t' '{h=$3} END{print h}' "$LAST_CONF_INFO" 2>/dev/null)
        [[ -n "$last" && "$cur" == "$last" ]] && return 1
        return 0
    fi
    tmp=$(mktemp) || return 1
    conf_render > "$tmp" 2>/dev/null
    if ! diff -q <(grep -v '^# Сгенерировано' "$RSN_CONF") <(grep -v '^# Сгенерировано' "$tmp") >/dev/null 2>&1; then
        rc=0
    fi
    rm -f "$tmp"
    return $rc
}

conf_startup_check() {
    conf_is_manual || return 0
    if [[ -s "$LAST_CONF_INFO" ]]; then
        ui_warn "Конфиг $RSN_CONF изменён вручную после последней генерации скриптом."
    else
        ui_warn "Конфиг $RSN_CONF не совпадает с тем, что генерирует скрипт: он настроен вручную."
    fi
    ui_info "Скрипт не станет менять его без подтверждения."
    ui_info "Перенести ручные настройки в редактируемую конфигурацию:"
    ui_info "«Сервис» → «Работа с конфигурацией» → «Считать настройки из конфига»."
    ui_info "Разбор файла с пояснениями — там же, пункт 1."
    ui_pause
}

require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        ui_err "Скрипт должен запускаться от root."
        return 1
    fi
    return 0
}

# Проверка, что в конфиге rsnapshot разделители — табы, а не пробелы.
# Пробелы внутри значений (ssh_args «-p 22», rsync_long_args) допустимы.
check_tabs_only() {
    local f="$1" bad
    [[ -f "$f" ]] || { ui_err "Файл не найден: $f"; return 1; }
    bad=$(awk '
        /^[[:space:]]*#/ {next}
        /^[[:space:]]*$/ {next}
        {
            tab = index($0, "\t")
            if (tab == 0) { print NR ": нет табуляции: " $0; next }
            head = substr($0, 1, tab - 1)
            if (head ~ / /) print NR ": пробел вместо таба: " $0
        }
    ' "$f")
    if [[ -n "$bad" ]]; then
        ui_err "Ошибка разделителей в $f:"
        printf '%s\n' "$bad"
        return 1
    fi
    return 0
}

normalize_dir() {
    local d="$1"
    [[ "$d" == */ ]] || d="$d/"
    printf '%s' "$d"
}

# ─────────────── Хосты и папки ───────────────

host_ids() {
    [[ -d "$HOSTS_DIR" ]] || return 0
    find "$HOSTS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort
}

host_count() {
    local n=0 id
    while IFS= read -r id; do [[ -n "$id" ]] && n=$((n + 1)); done < <(host_ids)
    printf '%s' "$n"
}

host_slug() {
    local s
    s=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._-' '-')
    s="${s#-}"; s="${s%-}"
    printf '%s' "${s:-host}"
}

host_info_get() {   # id, ключ, значение по умолчанию
    local f="$HOSTS_DIR/$1/info.conf" v
    if [[ ! -f "$f" ]]; then printf '%s' "${3:-}"; return 0; fi
    v=$(awk -F= -v k="$2" '$1==k{sub(/^[^=]*=/,"");print;exit}' "$f")
    printf '%s' "${v:-${3:-}}"
}

host_info_set() {   # id, ключ, значение
    local id="$1" key="$2" val="$3" f tmp
    f="$HOSTS_DIR/$id/info.conf"
    mkdir -p "$HOSTS_DIR/$id" && chmod 700 "$HOSTS_DIR/$id" || return 1
    tmp=$(mktemp) || return 1
    if [[ -f "$f" ]]; then
        KEY="$key" VAL="$val" awk -F= 'BEGIN{k=ENVIRON["KEY"];v=ENVIRON["VAL"]}
            $1==k { if (!done) { print k "=" v; done=1 }; next }
            { print }
            END { if (!done) print k "=" v }' "$f" > "$tmp"
    else
        printf '%s=%s\n' "$key" "$val" > "$tmp"
    fi
    mv "$tmp" "$f" && chmod 600 "$f"
}

host_load() {
    HOST_ID="$1"
    HOST_NAME=$(host_info_get "$1" name "$1")
    HOST_ADDR=$(host_info_get "$1" addr '')
    HOST_USER=$(host_info_get "$1" user 'root')
    HOST_PORT=$(host_info_get "$1" port '22')
    HOST_KEY=$(host_info_get "$1" key '')
}

HOST_FOLDERS=()
host_folders_load() {
    local f="$HOSTS_DIR/$1/folders.conf"
    HOST_FOLDERS=()
    [[ -f "$f" ]] && mapfile -t HOST_FOLDERS < <(grep -v '^[[:space:]]*$' "$f")
    return 0
}

host_folders_save() {
    local dir="$HOSTS_DIR/$1" tmp old="" new
    mkdir -p "$dir" || return 1
    [[ -f "$dir/folders.conf" ]] && old=$(sha256sum "$dir/folders.conf" | awk '{print $1}')
    tmp=$(mktemp) || return 1
    if (( ${#HOST_FOLDERS[@]} )); then printf '%s\n' "${HOST_FOLDERS[@]}" > "$tmp"; else : > "$tmp"; fi
    mv "$tmp" "$dir/folders.conf" && chmod 600 "$dir/folders.conf" || return 1
    new=$(sha256sum "$dir/folders.conf" | awk '{print $1}')
    [[ "$old" != "$new" ]] && log_change "хост $1: папок ${#HOST_FOLDERS[@]}"
    return 0
}

HOST_EXCL=()
host_excl_load() {
    local f="$HOSTS_DIR/$1/exclude.conf"
    HOST_EXCL=()
    [[ -f "$f" ]] && mapfile -t HOST_EXCL < <(grep -v '^[[:space:]]*$' "$f")
    return 0
}

host_excl_save() {
    local dir="$HOSTS_DIR/$1" tmp old="" new
    mkdir -p "$dir" || return 1
    [[ -f "$dir/exclude.conf" ]] && old=$(sha256sum "$dir/exclude.conf" | awk '{print $1}')
    tmp=$(mktemp) || return 1
    if (( ${#HOST_EXCL[@]} )); then printf '%s\n' "${HOST_EXCL[@]}" > "$tmp"; else : > "$tmp"; fi
    mv "$tmp" "$dir/exclude.conf" && chmod 600 "$dir/exclude.conf" || return 1
    new=$(sha256sum "$dir/exclude.conf" | awk '{print $1}')
    [[ "$old" != "$new" ]] && log_change "хост $1: исключений ${#HOST_EXCL[@]}"
    return 0
}

host_src_for() {   # папка → строка источника для rsnapshot
    local folder="$1"
    if [[ -z "$HOST_ADDR" ]]; then
        printf '%s' "$folder"
    else
        printf '%s@%s:%s' "${HOST_USER:-root}" "$HOST_ADDR" "$folder"
    fi
}

host_dest_for() {   # приёмник: --relative сам выстроит полный путь папки
    printf '%s/' "$HOST_ID"
}

# Проверка входа по текущим значениям HOST_* (без чтения файлов).
ssh_try() {
    [[ -z "$HOST_ADDR" ]] && return 0
    local -a a=(ssh -n -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
    [[ -n "$HOST_PORT" && "$HOST_PORT" != "22" ]] && a+=(-p "$HOST_PORT")
    if [[ -n "$HOST_KEY" ]]; then
        a+=(-i "$HOST_KEY")
    else
        local def
        def=$(host_default_pub 2>/dev/null) && a+=(-i "${def%.pub}")
    fi
    "${a[@]}" "${HOST_USER:-root}@${HOST_ADDR}" true 2>/dev/null
}

host_reachable() {
    host_load "$1"
    ssh_try
}

host_path_exists() {
    local path="$1"
    [[ -z "$HOST_ADDR" ]] && { [[ -e "$path" ]]; return; }
    local -a a=(ssh -n -o BatchMode=yes -o ConnectTimeout=8)
    [[ -n "$HOST_PORT" && "$HOST_PORT" != "22" ]] && a+=(-p "$HOST_PORT")
    [[ -n "$HOST_KEY" ]] && a+=(-i "$HOST_KEY")
    "${a[@]}" "${HOST_USER:-root}@${HOST_ADDR}" "test -e '$path'" 2>/dev/null
}

host_folder_count() {   # id
    local f="$HOSTS_DIR/$1/folders.conf"
    [[ -f "$f" ]] || { printf '0'; return; }
    awk 'NF{c++} END{print c+0}' "$f"
}

host_folder_listed() {
    local x
    for x in "${HOST_FOLDERS[@]}"; do
        [[ "$x" == "$1" ]] && return 0
    done
    return 1
}

HOST_PICK_ID=""
host_pick() {
    local prompt="$1" n=0 id total
    HOST_PICK_ID=""
    total=$(host_count)
    if (( total == 0 )); then ui_warn "Хостов нет."; return 1; fi
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        n=$((n + 1))
        host_load "$id"
        if [[ -z "$HOST_ADDR" ]]; then
            printf ' %s%2d)%s %s — локальный, папок: %s\n' "$GREEN" "$n" "$NC" "$HOST_NAME" "$(host_folder_count "$id")"
        else
            printf ' %s%2d)%s %s — %s@%s:%s, папок: %s\n' "$GREEN" "$n" "$NC" "$HOST_NAME" "$HOST_USER" "$HOST_ADDR" "$HOST_PORT" "$(host_folder_count "$id")"
        fi
    done < <(host_ids)
    printf '%s' "${CYAN}${prompt} (0 — отмена): ${NC}"
    read_line n
    [[ "$n" == "0" || -z "$n" ]] && return 1
    if ! [[ "$n" =~ ^[0-9]+$ ]] || (( 10#$n < 1 || 10#$n > total )); then
        ui_err "Нет такого номера."; return 1
    fi
    HOST_PICK_ID=$(host_ids | sed -n "${n}p")
    return 0
}

LOCAL_HOST_ID="localhost"

local_host_ensure() {
    local f="$HOSTS_DIR/$LOCAL_HOST_ID/info.conf" nm
    if [[ ! -f "$f" ]]; then
        host_info_set "$LOCAL_HOST_ID" name "Этот сервер"
        host_info_set "$LOCAL_HOST_ID" addr ""
        host_info_set "$LOCAL_HOST_ID" user "$(id -un)"
        host_info_set "$LOCAL_HOST_ID" port 22
        host_info_set "$LOCAL_HOST_ID" key ""
        host_folders_load "$LOCAL_HOST_ID"; host_folders_save "$LOCAL_HOST_ID"
        host_excl_load "$LOCAL_HOST_ID"; host_excl_save "$LOCAL_HOST_ID"
        return 0
    fi
    nm=$(host_info_get "$LOCAL_HOST_ID" name "localhost")
    if [[ "$nm" == "localhost" || -z "$nm" ]]; then
        host_info_set "$LOCAL_HOST_ID" name "Этот сервер"
    fi
}

# Перенос старого sources.list в хосты.
hosts_migrate() {
    [[ -s "$SOURCES_FILE" ]] || return 0
    (( $(host_count) > 0 )) && return 0
    local src dst user addr path id
    while IFS=$'\t' read -r src dst _; do
        [[ -z "$src" ]] && continue
        if [[ "$src" =~ ^([^@]+)@([^:]+):(.*)$ ]]; then
            user="${BASH_REMATCH[1]}"; addr="${BASH_REMATCH[2]}"; path="${BASH_REMATCH[3]}"
            id=$(host_slug "$addr")
            if [[ ! -d "$HOSTS_DIR/$id" ]]; then
                host_info_set "$id" name "$addr"
                host_info_set "$id" addr "$addr"
                host_info_set "$id" user "$user"
                host_info_set "$id" port 22
                host_info_set "$id" key ''
            fi
        else
            id="localhost"; path="$src"
            if [[ ! -d "$HOSTS_DIR/$id" ]]; then
                host_info_set "$id" name "localhost"
                host_info_set "$id" addr ''
                host_info_set "$id" user "$(id -un)"
                host_info_set "$id" port 22
                host_info_set "$id" key ''
            fi
        fi
        path=$(normalize_dir "$path")
        host_load "$id"
        host_folders_load "$id"
        if ! host_folder_listed "$path"; then
            HOST_FOLDERS+=("$path")
            host_folders_save "$id"
        fi
    done < "$SOURCES_FILE"
    ui_info "Старый список источников перенесён в хосты и папки."
}

# ─────────────── SSH-ключи ───────────────

key_path() {
    case "$1" in
        rsa)     printf '%s/.ssh/id_rsa' "$HOME" ;;
        ed25519) printf '%s/.ssh/id_ed25519' "$HOME" ;;
        *)       return 1 ;;
    esac
}

ensure_key() {
    local type priv pub
    type=$(settings_get ssh_key_type ed25519)
    priv=$(key_path "$type") || { ui_err "Неизвестный тип ключа: $type"; return 1; }
    pub="${priv}.pub"

    if [[ -f "$priv" && -f "$pub" ]]; then
        chmod 600 "$priv" 2>/dev/null
        mark_ok "Ключ найден: $priv"
        return 0
    fi

    ui_warn "Ключа $type нет."
    confirm "Создать новый ключ $type без пароля (для cron)?" || return 1
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
    if [[ "$type" == "rsa" ]]; then
        ssh-keygen -t rsa -b 4096 -f "$priv" -N "" -C "rsnapshot@$(hostname)" || return 1
    else
        ssh-keygen -t ed25519 -f "$priv" -N "" -C "rsnapshot@$(hostname)" || return 1
    fi
    chmod 600 "$priv"
    chmod 644 "$pub"
    ui_ok "Ключ создан: $priv"
    return 0
}

copy_key() {
    local type priv remote
    type=$(settings_get ssh_key_type ed25519)
    priv=$(key_path "$type") || return 1
    [[ -f "${priv}.pub" ]] || { ui_err "Нет открытого ключа ${priv}.pub"; return 1; }

    printf '%s' "${CYAN}Куда скопировать ключ (user@host): ${NC}"
    read_line remote
    [[ -z "$remote" ]] && return 1

    ui_info "Копирование ${priv}.pub на $remote..."
    if ! ssh-copy-id -i "${priv}.pub" "$remote"; then
        ui_err "ssh-copy-id не сработал (нужен пароль или доступ по ключу)."
        return 1
    fi
    if ssh -n -o BatchMode=yes -o ConnectTimeout=8 "$remote" true 2>/dev/null; then
        mark_ok "Вход по ключу работает."
        return 0
    fi
    mark_warn "Ключ скопирован, но вход без пароля не подтверждён."
    return 1
}

keys_menu() {
    local c type
    while :; do
        ui_title "Менеджер rsnapshot — SSH-ключи"
        type=$(settings_get ssh_key_type ed25519)
        ui_kv "Тип ключа" "$type"
        ui_kv "Путь" "$(key_path "$type" 2>/dev/null || echo '—')"
        echo
        ui_item 1 "Создать ключ (если нет)"
        ui_item 2 "Скопировать ключ на удалённый хост"
        ui_item 3 "Сменить тип ключа (rsa/ed25519)"
        ui_item 4 "Проверить вход на всех хостах"
        echo
        ui_item 0 "Назад"
        ui_ask 4
        read_line c
        case "$c" in
            1) ui_title "SSH-ключи — создание ключа"; ensure_key; ui_pause ;;
            2) ui_title "SSH-ключи — копирование на хост"; copy_key; ui_pause ;;
            3)
                ui_title "SSH-ключи — тип ключа"
                printf '%s' "${CYAN}Тип (rsa/ed25519) [${type}]: ${NC}"
                read_line c
                if [[ "$c" == "rsa" || "$c" == "ed25519" ]]; then
                    settings_set ssh_key_type "$c"
                    ui_ok "Сохранено."
                else
                    ui_warn "Без изменений."
                fi
                ui_pause ;;
            4)
                ui_title "SSH-ключи — проверка входа на хостах"
                if (( $(host_count) == 0 )); then
                    ui_warn "Хостов нет."
                else
                    while IFS= read -r hid; do
                        [[ -z "$hid" ]] && continue
                        host_load "$hid"
                        host_folders_load "$hid"
                        if [[ -z "$HOST_ADDR" ]]; then
                            mark_ok "$HOST_NAME — локальный"
                        elif host_reachable "$hid"; then
                            mark_ok "$HOST_NAME ($HOST_USER@$HOST_ADDR) — вход работает"
                        else
                            mark_bad "$HOST_NAME ($HOST_USER@$HOST_ADDR) — нет входа"
                        fi
                        for folder in "${HOST_FOLDERS[@]}"; do
                            if host_path_exists "$folder"; then
                                mark_ok "  $folder"
                            else
                                mark_bad "  $folder — недоступна"
                            fi
                        done
                    done < <(host_ids)
                fi
                ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Настройки ───────────────

show_settings() {
    local notify
    ui_kv "папка хранилища" "$(settings_get snapshot_root /var/backups/rsnapshot/)"
    ui_kv "сколько копий хранить" "alpha — $(settings_get retain_alpha 6), beta — $(settings_get retain_beta 7), gamma — $(settings_get retain_gamma 4), delta — $(settings_get retain_delta 3)"
    ui_kv "файл журнала" "$(settings_get logfile /var/log/rsnapshot.log)"
    local bw; bw=$(settings_get bwlimit '')
    if [[ -z "$bw" ]]; then
        ui_kv "ограничение скорости" "— (без лимита)"
    else
        ui_kv "ограничение скорости" "$bw КБ/с — $(human_speed "$bw")"
    fi
    local excl n
    excl=$(settings_get exclude_patterns '')
    if [[ -z "$excl" ]]; then
        ui_kv "глобальные исключения" "нет"
    else
        n=$(awk -F';' '{print NF}' <<<"$excl")
        ui_kv "глобальные исключения" "$n $(plural "$n" шаблон шаблона шаблонов)"
    fi
    case "$(settings_get notify_channel none)" in
        mail) notify="почта, получателей: $( [[ -f "$RECIPIENTS_FILE" ]] && awk 'NF{c++} END{print c+0}' "$RECIPIENTS_FILE" || echo 0 )" ;;
        *)    notify="выключены" ;;
    esac
    ui_kv "уведомления" "$notify"
    local lvl expr
    for lvl in "${LEVELS[@]}"; do
        expr=$(settings_get "cron_$lvl" "$(cron_default "$lvl")")
        ui_kv "расписание $lvl" "$(cron_human "$expr")"
    done
}

# ─────────────── Исключения ───────────────

EXCL=()
EXCL_PICK=""
EXCL_CTX="global"       # global | host
EXCL_HOST_ID=""
EXCL_HOST_LABEL=""

exclude_load() {
    local raw f
    EXCL=()
    EXCL_PICK=""
    if [[ "$EXCL_CTX" == "host" ]]; then
        f="$HOSTS_DIR/$EXCL_HOST_ID/exclude.conf"
        EXCL_HOST_LABEL=$(host_info_get "$EXCL_HOST_ID" name "$EXCL_HOST_ID")
        [[ -f "$f" ]] && mapfile -t EXCL < <(grep -v '^[[:space:]]*$' "$f")
        return 0
    fi
    raw=$(settings_get exclude_patterns '')
    [[ -z "$raw" ]] && return 0
    local IFS=';'
    read -ra EXCL <<<"$raw"
}

exclude_save() {
    local joined="" dir tmp
    if [[ "$EXCL_CTX" == "host" ]]; then
        dir="$HOSTS_DIR/$EXCL_HOST_ID"
        mkdir -p "$dir" || return 1
        tmp=$(mktemp) || return 1
        if (( ${#EXCL[@]} )); then printf '%s\n' "${EXCL[@]}" > "$tmp"; else : > "$tmp"; fi
        mv "$tmp" "$dir/exclude.conf" && chmod 600 "$dir/exclude.conf"
        return 0
    fi
    if (( ${#EXCL[@]} )); then
        local IFS=';'
        joined="${EXCL[*]}"
    fi
    settings_set exclude_patterns "$joined"
}

# Что именно будет пропущено при таком шаблоне.
exclude_explain() {
    local p="$1" ext
    case "$p" in
        "")        printf 'ничего — пустой шаблон' ;;
        *"**"*)    printf 'все совпадения по шаблону %s, включая вложенные каталоги' "$p" ;;
        */)        printf 'каталог %s целиком' "${p%/}" ;;
        *'/*')     printf 'всё содержимое каталога %s' "${p%/*}" ;;
        '*.'*)     ext="${p##*.}"; printf 'все файлы с расширением .%s в любом каталоге' "$ext" ;;
        *'*'*|*'?'*) printf 'все пути, подходящие под шаблон %s' "$p" ;;
        /*)        printf 'конкретный путь %s' "$p" ;;
        *)         printf 'файлы и каталоги с именем %s в любом каталоге' "$p" ;;
    esac
}

exclude_print_list() {
    local i=0 p
    if (( ${#EXCL[@]} == 0 )); then
        ui_info "Список исключений пуст."
        return 0
    fi
    for p in "${EXCL[@]}"; do
        i=$((i + 1))
        printf ' %s%2d)%s %s %s— %s%s\n' "$GREEN" "$i" "$NC" "$p" "$CYAN" "$(exclude_explain "$p")" "$NC"
    done
}

excl_screen() {   # подшапка действий с исключениями
    if [[ "$EXCL_CTX" == "host" ]]; then
        ui_title "Исключения хоста ${EXCL_HOST_LABEL} — $1"
    else
        ui_title "Глобальные исключения — $1"
    fi
}

exclude_add() {
    local v
    excl_screen "добавление"
    printf '%s' "${CYAN}Новый шаблон (например /proc/* или *.tmp; пусто — отмена): ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    EXCL+=("$v")
    exclude_save
    ui_ok "Добавлено."
    printf ' %sБудет пропущено: %s%s\n' "$CYAN" "$(exclude_explain "$v")" "$NC"
    ui_pause
}

# Запрашивает номер шаблона, печатает его в stdout. Неверный ввод — код 1.
exclude_pick() {
    local v
    if (( ${#EXCL[@]} == 0 )); then
        ui_info "Список шаблонов пуст."
        return 1
    fi
    printf '%s' "${CYAN}Номер шаблона (пусто — отмена): ${NC}"
    read_line v
    EXCL_PICK=""
    [[ -z "$v" ]] && return 1
    if ! [[ "$v" =~ ^[0-9]+$ ]] || (( 10#$v < 1 || 10#$v > ${#EXCL[@]} )); then
        ui_err "Нет такого номера."
        sleep 1
        return 1
    fi
    EXCL_PICK=$((10#$v))
    return 0
}

exclude_edit_one() {
    local n v old
    excl_screen "редактирование"
    if ! exclude_pick; then ui_pause; return 0; fi
    n="$EXCL_PICK"
    old="${EXCL[$((n - 1))]}"
    printf '%s' "${CYAN}Новый шаблон [${old}]: ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Без изменений."; ui_pause; return 0; }
    EXCL[$((n - 1))]="$v"
    exclude_save
    ui_ok "Сохранено."
    printf ' %sБудет пропущено: %s%s\n' "$CYAN" "$(exclude_explain "$v")" "$NC"
    ui_pause
}

exclude_delete_one() {
    local n old
    excl_screen "удаление"
    if ! exclude_pick; then ui_pause; return 0; fi
    n="$EXCL_PICK"
    old="${EXCL[$((n - 1))]}"
    unset 'EXCL[n-1]'
    EXCL=("${EXCL[@]}")
    exclude_save
    ui_ok "Удалён шаблон: $old"
    ui_pause
}

exclude_menu() {
    local c
    exclude_load
    while :; do
        if [[ "$EXCL_CTX" == "host" ]]; then
            ui_title "Исключения хоста — ${EXCL_HOST_LABEL}"
            ui_info "Действуют на все папки этого хоста. Общие для всех — «Настройки» → «Глобальные исключения»."
        else
            ui_title "Глобальные исключения"
            ui_info "Действуют на все хосты. Для отдельного хоста — «Настройки» → «Источники» → «Управление хостами» → «Редактировать хост» → «Управление исключениями»."
        fi
        printf ' %sВсего шаблонов: %s\n\n' "$CYAN" "${#EXCL[@]}"
        exclude_print_list
        echo
        ui_item 1 "Добавить"
        ui_item 2 "Редактировать"
        ui_item 3 "Удалить"
        ui_item 4 "Очистить всё"
        echo
        ui_item 0 "Назад"
        echo
        ui_ask 4
        read_line c
        case "$c" in
            1) exclude_add ;;
            2) exclude_edit_one ;;
            3) exclude_delete_one ;;
            4) if confirm "Очистить все исключения (${#EXCL[@]})?"; then
                   EXCL=()
                   exclude_save
                   ui_ok "Список исключений очищен."
               fi
               ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Расписание по уровням ───────────────

schedule_in_list() {
    case " $2 " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

schedule_apply() {
    if [[ -f "$CRON_FILE" ]]; then
        cron_write >/dev/null && ui_info "Задание cron обновлено."
    else
        ui_info "Задание cron ещё не создано — откройте «Настройки» → «Планировщик (cron)»."
    fi
}

schedule_save() {
    settings_set "cron_$1" "$2"
    ui_ok "Сохранено: $(cron_human "$2")"
    schedule_apply
}

schedule_current_time() {
    local min hour _rest
    read -r min hour _rest <<<"$(settings_get "cron_$1" "$(cron_default "$1")")"
    [[ "$min" =~ ^[0-9]+$ && "$hour" =~ ^[0-9]+$ ]] || { printf '03:30'; return; }
    printf '%02d:%02d' "$((10#$hour))" "$((10#$min))"
}

# Разбирает ЧЧ:ММ, печатает «минуты часы» для cron.
schedule_parse_time() {
    [[ "$1" =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] || return 1
    printf '%d %d' "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[1]}))"
}

schedule_alpha_edit() {
    local v n unit expr cur
    cur=$(settings_get cron_alpha "$(cron_default alpha)")
    ui_title "alpha — интервал"
    ui_kv "Сейчас" "$(cron_human "$cur")"
    echo
    ui_info "Допустимо: 5, 10, 15, 20, 30 минут или 1, 2, 3, 4, 6, 8, 12 часов."
    ui_info "Интервал должен укладываться в сутки целое число раз."
    echo
    printf '%s' "${CYAN}Интервал, например 15м или 4ч (пусто — отмена): ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    v=${v// /}
    unit=""
    case "$v" in
        *[чhЧ]) unit=h; n=${v%[чhЧ]} ;;
        *[мmМ]) unit=m; n=${v%[мmМ]} ;;
        *)      n="$v" ;;
    esac
    if ! [[ "$n" =~ ^[0-9]+$ ]]; then
        ui_err "Нужно число минут или часов."; ui_pause; return 0
    fi
    n=$((10#$n))
    if [[ -z "$unit" ]]; then
        if schedule_in_list "$n" "5 10 15 20 30"; then
            unit=m
        elif schedule_in_list "$n" "1 2 3 4 6 8 12"; then
            unit=h
        else
            ui_err "Недопустимый интервал. Минуты: 5, 10, 15, 20, 30; часы: 1, 2, 3, 4, 6, 8, 12 (для часов добавьте «ч»)."
            ui_pause
            return 0
        fi
    fi
    if [[ "$unit" == "m" ]]; then
        if ! schedule_in_list "$n" "5 10 15 20 30"; then
            ui_err "Минуты: только 5, 10, 15, 20 или 30."; ui_pause; return 0
        fi
        expr="*/$n * * * *"
    else
        if ! schedule_in_list "$n" "1 2 3 4 6 8 12"; then
            ui_err "Часы: только 1, 2, 3, 4, 6, 8 или 12."; ui_pause; return 0
        fi
        expr="0 */$n * * *"
    fi
    schedule_save alpha "$expr"
    ui_pause
}

schedule_beta_edit() {
    local v t cur_expr expr
    cur_expr=$(settings_get cron_beta "$(cron_default beta)")
    ui_title "beta — время запуска"
    ui_kv "Сейчас" "$(cron_human "$cur_expr")"
    echo
    printf '%s' "${CYAN}Время ЧЧ:ММ [$(schedule_current_time beta)]: ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    if ! t=$(schedule_parse_time "$v"); then
        ui_err "Неверное время, нужно ЧЧ:ММ (00:00–23:59)."; ui_pause; return 0
    fi
    expr="$t * * *"
    schedule_save beta "$expr"
    ui_pause
}

# Приводит день недели к 0–6; понимает 0–7, пн..вс.
schedule_dow() {
    local d="${1,,}"
    case "$d" in
        0|7|вс|вс.|sun) printf '0'; return 0 ;;
        1|пн|пн.|mon)   printf '1'; return 0 ;;
        2|вт|вт.|tue)   printf '2'; return 0 ;;
        3|ср|ср.|wed)   printf '3'; return 0 ;;
        4|чт|чт.|thu)   printf '4'; return 0 ;;
        5|пт|пт.|fri)   printf '5'; return 0 ;;
        6|сб|сб.|sat)   printf '6'; return 0 ;;
        *) return 1 ;;
    esac
}

schedule_gamma_edit() {
    local v d t list="" part expr cur_expr
    cur_expr=$(settings_get cron_gamma "$(cron_default gamma)")
    ui_title "gamma — день недели и время"
    ui_kv "Сейчас" "$(cron_human "$cur_expr")"
    echo
    printf '%s' "${CYAN}День недели (0–6 или пн,вт,ср,чт,пт,сб,вс; можно список через запятую) [вс]: ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    local IFS=','
    for part in $v; do
        part=${part// /}
        if ! d=$(schedule_dow "$part"); then
            ui_err "Не понял день недели: $part"; ui_pause; return 0
        fi
        [[ ",$list," == *",$d,"* ]] || list+="${list:+,}$d"
    done
    unset IFS
    printf '%s' "${CYAN}Время ЧЧ:ММ [$(schedule_current_time gamma)]: ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    if ! t=$(schedule_parse_time "$v"); then
        ui_err "Неверное время, нужно ЧЧ:ММ (00:00–23:59)."; ui_pause; return 0
    fi
    expr="$t * * $list"
    schedule_save gamma "$expr"
    ui_pause
}

schedule_delta_edit() {
    local v d t expr cur_expr
    cur_expr=$(settings_get cron_delta "$(cron_default delta)")
    ui_title "delta — число месяца и время"
    ui_kv "Сейчас" "$(cron_human "$cur_expr")"
    echo
    printf '%s' "${CYAN}Число месяца 1–31 (пусто — отмена): ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    if ! [[ "$v" =~ ^[0-9]+$ ]] || (( 10#$v < 1 || 10#$v > 31 )); then
        ui_err "Нужно число от 1 до 31."; ui_pause; return 0
    fi
    d=$((10#$v))
    printf '%s' "${CYAN}Время ЧЧ:ММ [$(schedule_current_time delta)]: ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    if ! t=$(schedule_parse_time "$v"); then
        ui_err "Неверное время, нужно ЧЧ:ММ (00:00–23:59)."; ui_pause; return 0
    fi
    expr="$t $d * *"
    schedule_save delta "$expr"
    ui_pause
}

schedule_level_menu() {
    local lvl="$1" c
    while :; do
        ui_title "Расписание $lvl"
        ui_kv "Сейчас" "$(cron_human "$(settings_get "cron_$lvl" "$(cron_default "$lvl")")")"
        echo
        ui_item 1 "Изменить"
        ui_item 2 "Выключить"
        echo
        ui_item 0 "Назад"
        echo
        ui_ask 2
        read_line c
        case "$c" in
            1) "schedule_${lvl}_edit" ;;
            2) ui_title "Расписание $lvl — выключение"
               settings_set "cron_$lvl" off
               ui_ok "Расписание $lvl выключено."
               schedule_apply
               ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

schedule_menu() {
    local c i lvl off_list
    while :; do
        i=0
        ui_title "Расписание"
        if [[ -f "$CRON_FILE" ]]; then
            ui_kv "Задание cron" "создано — $CRON_FILE"
        else
            ui_kv "Задание cron" "не создано"
        fi
        echo
        for lvl in "${LEVELS[@]}"; do
            i=$((i + 1))
            ui_item "$i" "$lvl — $(cron_human "$(settings_get "cron_$lvl" "$(cron_default "$lvl")")")"
        done
        off_list=""
        for lvl in "${LEVELS[@]}"; do
            case "$(settings_get "cron_$lvl" "$(cron_default "$lvl")")" in
                ""|off|OFF|no|none) off_list+="$lvl " ;;
            esac
        done
        [[ -n "$off_list" ]] && ui_kv "Выключены" "${off_list% }"
        echo
        ui_item $(( ${#LEVELS[@]} + 1 )) "Записать задачи в cron"
        ui_item $(( ${#LEVELS[@]} + 2 )) "Выключить (удалить задачу)"
        echo
        ui_item 0 "Назад"
        echo
        ui_ask $(( ${#LEVELS[@]} + 2 ))
        read_line c
        case "$c" in
            0) return 0 ;;
            ''|*[!0-9]*) ui_warn "Нет такого пункта."; sleep 1 ;;
            *)
                if (( 10#$c >= 1 && 10#$c <= ${#LEVELS[@]} )); then
                    schedule_level_menu "${LEVELS[$((10#$c - 1))]}"
                elif (( 10#$c == ${#LEVELS[@]} + 1 )); then
                    ui_title "Расписание — запись задач cron"
                    confirm "Записать задачи в $CRON_FILE?" && cron_write
                    ui_pause
                elif (( 10#$c == ${#LEVELS[@]} + 2 )); then
                    ui_title "Расписание — удаление задачи cron"
                    if [[ -f "$CRON_FILE" ]]; then
                        confirm "Удалить $CRON_FILE?" && rm -f "$CRON_FILE" && ui_ok "Удалено."
                    else
                        ui_warn "Нечего удалять."
                    fi
                    ui_pause
                else
                    ui_warn "Нет такого пункта."; sleep 1
                fi ;;
        esac
    done
}

edit_settings() {
    local c v
    while :; do
        ui_title "Менеджер rsnapshot — настройки"
        show_settings
        echo
        ui_item 1 "Изменить папку хранилища"
        ui_item 2 "Изменить глубину хранения"
        ui_item 3 "Изменить файл журнала"
        ui_item 4 "Изменить ограничение скорости"
        ui_item 5 "Глобальные исключения"
        ui_item 6 "Расписание"
        ui_item 7 "Источники"
        ui_item 8 "SSH-ключи"
        ui_item 9 "Уведомления"
        ui_item 10 "Хуки (pre/post)"
        echo
        ui_item 0 "Назад"
        ui_ask 10
        read_line c
        case "$c" in
            1)
                ui_title "Настройки — папка хранилища"
                printf '%s' "${CYAN}папка хранилища [$(settings_get snapshot_root /var/backups/rsnapshot/)]: ${NC}"
                read_line v
                [[ -n "$v" ]] || { ui_warn "Без изменений."; ui_pause; continue; }
                settings_set snapshot_root "$(normalize_dir "$v")"
                ui_ok "Сохранено."; ui_pause ;;
            2)
                ui_title "Настройки — глубина хранения"
                local lvl key cur
                for lvl in "${LEVELS[@]}"; do
                    key="retain_$lvl"; cur=$(settings_get "$key" "$(retain_default "$lvl")")
                    printf '%s' "${CYAN}глубина $lvl, копий [${cur}]: ${NC}"
                    read_line v
                    [[ -n "$v" ]] || continue
                    if [[ "$v" =~ ^[0-9]+$ ]]; then settings_set "$key" "$v"; else ui_warn "$lvl: не число, пропущено."; fi
                done
                ui_ok "Сохранено."; ui_pause ;;
            3)
                ui_title "Настройки — файл журнала"
                printf '%s' "${CYAN}файл журнала [$(settings_get logfile /var/log/rsnapshot.log)]: ${NC}"
                read_line v
                [[ -n "$v" ]] && { settings_set logfile "$v"; ui_ok "Сохранено."; }
                ui_pause ;;
            4)
                ui_title "Настройки — ограничение скорости"
                printf '%s' "${CYAN}ограничение скорости, КБ/с (пусто — без лимита) [$(settings_get bwlimit '')]: ${NC}"
                read_line v
                if [[ -z "$v" || "$v" =~ ^[0-9]+$ ]]; then
                    settings_set bwlimit "$v"; ui_ok "Сохранено."
                else
                    ui_err "Нужно число."
                fi
                ui_pause ;;
            5)
                exclude_menu ;;
            6) schedule_menu ;;
            7) menu_sources ;;
            8) keys_menu ;;
            9) notify_menu ;;
            10) hooks_menu ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Генерация rsnapshot.conf ───────────────

rsnapshot_bin() {
    command -v rsnapshot 2>/dev/null || true
}

config_test() {
    local bin
    bin=$(rsnapshot_bin)
    [[ -n "$bin" ]] || { ui_warn "rsnapshot не установлен."; return 1; }
    "$bin" -c "$RSN_CONF" configtest
}

conf_render() {
    local root bwlimit excl src dst opts exfile folder id
    root=$(normalize_dir "$(settings_get snapshot_root /var/backups/rsnapshot/)")
    bwlimit=$(settings_get bwlimit "")
    excl=$(settings_get exclude_patterns "")
    {
        printf '# Сгенерировано rsnapshot.sh %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '# Правки вручную будут перезаписаны при следующей генерации.\n\n'
        printf 'config_version\t1.2\n\n'
        printf 'snapshot_root\t%s\n\n' "$root"
        printf 'cmd_cp\t\t/bin/cp\n'
        printf 'cmd_rsync\t/usr/bin/rsync\n'
        printf 'cmd_ssh\t\t/usr/bin/ssh\n'
        printf 'cmd_logger\t/usr/bin/logger\n\n'
        printf 'retain\talpha\t%s\n' "$(settings_get retain_alpha 6)"
        printf 'retain\tbeta\t%s\n' "$(settings_get retain_beta 7)"
        printf 'retain\tgamma\t%s\n' "$(settings_get retain_gamma 4)"
        printf 'retain\tdelta\t%s\n\n' "$(settings_get retain_delta 3)"
        printf 'verbose\t2\n'
        printf 'loglevel\t3\n'
        printf 'logfile\t%s\n' "$(settings_get logfile /var/log/rsnapshot.log)"
        printf 'lockfile\t/var/run/rsnapshot.pid\n\n'
        printf 'ssh_args\t%s\n' "$(settings_get ssh_args '-p 22')"
        if [[ -n "$bwlimit" ]]; then
            printf 'rsync_long_args\t--delete --numeric-ids --relative --delete-excluded --bwlimit=%s\n\n' "$bwlimit"
        else
            printf 'rsync_long_args\t--delete --numeric-ids --relative --delete-excluded\n\n'
        fi
        if [[ -n "$excl" ]]; then
            local IFS=';'
            for src in $excl; do
                [[ -n "$src" ]] && printf 'exclude\t%s\n' "$src"
            done
            printf '\n'
        fi
        if (( $(host_count) > 0 )); then
            mkdir -p "$EXCLUDES_DIR"
            rm -f "$EXCLUDES_DIR"/*.txt 2>/dev/null
            while IFS= read -r id; do
                [[ -z "$id" ]] && continue
                host_load "$id"
                host_folders_load "$id"
                host_excl_load "$id"
                exfile=""
                if (( ${#HOST_EXCL[@]} )); then
                    exfile="$EXCLUDES_DIR/$id.txt"
                    printf '%s\n' "${HOST_EXCL[@]}" > "$exfile"
                    chmod 600 "$exfile"
                fi
                for folder in "${HOST_FOLDERS[@]}"; do
                    src=$(host_src_for "$folder")
                    dst=$(host_dest_for "$folder")
                    opts=""
                    [[ -n "$exfile" ]] && opts="+rsync_long_args=--exclude-from=$exfile"
                    if [[ -n "$HOST_ADDR" ]]; then
                        if [[ "$HOST_PORT" != "22" || -n "$HOST_KEY" ]]; then
                            [[ -n "$opts" ]] && opts+=","
                            opts+="ssh_args=-p ${HOST_PORT:-22}"
                            [[ -n "$HOST_KEY" ]] && opts+=" -i $HOST_KEY"
                        fi
                    fi
                    if [[ -n "$opts" ]]; then
                        printf 'backup\t%s\t%s\t%s\n' "$src" "$dst" "$opts"
                    else
                        printf 'backup\t%s\t%s\n' "$src" "$dst"
                    fi
                done
            done < <(host_ids)
        else
            printf '# хосты не заданы\n'
        fi
        if [[ -s "$MANUAL_CONF" ]]; then
            printf '\n# Сохранено вручную (перенесено из прежнего конфига):\n'
            grep -v '^[[:space:]]*$' "$MANUAL_CONF"
        fi
    }
}

generate_conf() {
    local tmp diff_out cur last
    tmp=$(mktemp) || return 1
    conf_render > "$tmp"

    if ! check_tabs_only "$tmp"; then
        rm -f "$tmp"
        ui_err "Генератор выдал пробелы вместо табов — конфиг не записан."
        return 1
    fi
    if (( $(grep -c '^backup' "$tmp") == 0 )); then
        rm -f "$tmp"
        ui_err "Нет ни одного источника — конфиг не записан."
        return 1
    fi
    if [[ ! -d "$root" ]]; then
        ui_warn "Каталог $root ещё не создан — rsnapshot создаст его при первом запуске."
    fi

    if [[ -f "$RSN_CONF" ]]; then
        diff_out=$(diff -u "$RSN_CONF" "$tmp" || true)
        if [[ -n "$diff_out" ]]; then
            ui_info "Изменения:"
            printf '%s\n' "$diff_out" | sed -n '1,80p'
        else
            ui_warn "Конфиг не изменился."
        fi
    fi

    confirm "Записать в $RSN_CONF?" || { rm -f "$tmp"; return 0; }
    mkdir -p "$(dirname "$RSN_CONF")" 2>/dev/null
    if [[ -f "$RSN_CONF" ]]; then
        cur=$(conf_hash "$RSN_CONF")
        last=$(awk -F'\t' '{h=$3} END{print h}' "$LAST_CONF_INFO" 2>/dev/null)
        if [[ "$cur" != "$last" ]]; then
            history_add "$RSN_CONF" manual-before-replace
            ui_info "Файл правился вручную — его копия сохранена в истории."
        fi
    fi
    mv "$tmp" "$RSN_CONF" || { ui_err "Не удалось записать $RSN_CONF"; return 1; }
    chmod 600 "$RSN_CONF"
    history_add "$RSN_CONF" generated
    printf '%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$RSN_CONF" "$(conf_hash "$RSN_CONF")" > "$LAST_CONF_INFO"
    chmod 600 "$LAST_CONF_INFO"
    log_change "конфиг сгенерирован: $RSN_CONF (хостов: $(host_count))"
    ui_ok "Записано: $RSN_CONF"

    ui_info "configtest:"
    config_test
    return $?
}

# ─────────────── Состояние и диагностика ───────────────

# Короткое состояние пакета: сам rsnapshot и обязательные зависимости.
pkg_state() {
    local bin dep ver
    bin=$(rsnapshot_bin)
    ui_info "Состояние пакета"
    if [[ -n "$bin" ]]; then
        ver=$("$bin" 2>&1 | head -n1)
        mark_ok "rsnapshot установлен: ${ver:-версия неизвестна}"
        ui_kv "путь" "$bin"
    else
        mark_bad "rsnapshot не установлен"
    fi
    for dep in rsync ssh flock; do
        if command -v "$dep" >/dev/null 2>&1; then
            mark_ok "$dep: есть"
        else
            mark_bad "$dep: нет"
        fi
    done
}

show_status() {
    local skip_pkg=0 bin root last free
    [[ "${1:-}" == "--no-pkg" ]] && skip_pkg=1
    bin=$(rsnapshot_bin)
    if (( ! skip_pkg )); then
        if [[ -n "$bin" ]]; then
            mark_ok "rsnapshot: $bin"
            ui_kv "версия" "$("$bin" 2>&1 | head -n1)"
        else
            mark_bad "rsnapshot не установлен"
        fi
    fi
    if [[ -f "$RSN_CONF" ]]; then
        mark_ok "конфиг: $RSN_CONF"
    else
        mark_bad "конфиг: $RSN_CONF отсутствует"
    fi
    root=$(settings_get snapshot_root /var/backups/rsnapshot/)
    if [[ -d "$root" ]]; then
        ui_kv "хранилище" "$root"
        du -sh "$root" 2>/dev/null | awk '{print " размер: "$1}'
        free=$(df -Pk "$root" 2>/dev/null | awk 'NR==2{print $4}')
        if [[ -n "$free" ]]; then
            ui_kv "свободно" "$(numfmt --to=iec --suffix=B "$((free * 1024))" 2>/dev/null || echo "${free}K")"
        fi
    else
        mark_warn "хранилище: $root отсутствует"
    fi
    last=$(state_get last_run "")
    if [[ -n "$last" ]]; then
        ui_kv "последний запуск" "$last ($(state_get last_status '?'))"
    else
        mark_warn "запусков не было"
    fi
    [[ -f "$CRON_FILE" ]] && mark_ok "cron: $CRON_FILE" || mark_warn "cron-задача не настроена"
    return 0
}

diagnostics() {
    ui_title "Диагностика"
    local root logfile logdir parent src
    ui_info "== Конфигурация =="
    if [[ -f "$RSN_CONF" ]]; then
        check_tabs_only "$RSN_CONF" && mark_ok "разделители — табы"
        local ct_out ct_rc
        ct_out=$(config_test 2>&1); ct_rc=$?
        printf '%s\n' "$ct_out" | tail -n 8
        if (( ct_rc == 0 )); then
            mark_ok "configtest пройден"
        else
            mark_bad "configtest не пройден (код $ct_rc)"
        fi
    else
        mark_bad "конфиг отсутствует"
    fi

    echo
    ui_info "== Хранилище и лог =="
    root=$(settings_get snapshot_root /var/backups/rsnapshot/)
    logfile=$(settings_get logfile /var/log/rsnapshot.log)
    if [[ -d "$root" ]]; then
        if [[ -w "$root" ]]; then
            mark_ok "хранилище есть, запись разрешена: $root"
        else
            mark_bad "хранилище $root — нет прав на запись"
        fi
    else
        parent=$(dirname "$root")
        while [[ ! -d "$parent" && "$parent" != "/" ]]; do parent=$(dirname "$parent"); done
        if [[ -w "$parent" ]]; then
            mark_warn "хранилища нет — создастся при первом бэкапе: $root"
        else
            mark_bad "хранилища нет и создать нельзя: $parent недоступен на запись"
        fi
    fi
    logdir=$(dirname "$logfile")
    if [[ ! -d "$logdir" ]]; then
        mark_bad "нет каталога журнала: $logdir — rsnapshot не запустится"
    elif [[ -f "$logfile" && ! -w "$logfile" ]]; then
        mark_bad "журнал $logfile недоступен на запись"
    elif [[ ! -f "$logfile" && ! -w "$logdir" ]]; then
        mark_bad "нельзя создать журнал в $logdir"
    else
        mark_ok "журнал: $logfile"
    fi

    echo
    ui_info "== Источники =="
    if (( $(host_count) > 0 )); then
        while IFS= read -r hid; do
            [[ -z "$hid" ]] && continue
            host_load "$hid"
            if host_reachable "$hid"; then
                mark_ok "$HOST_NAME — доступен, папок: $(host_folder_count "$hid")"
            else
                mark_bad "$HOST_NAME — недоступен"
            fi
        done < <(host_ids)
    else
        mark_warn "хостов нет"
    fi

    echo
    ui_info "== Место =="
    root=$(settings_get snapshot_root /var/backups/rsnapshot/)
    df -h "$root" 2>/dev/null || df -h /

    echo
    ui_info "== Снапшоты =="
    if [[ -d "$root" ]]; then
        du -sh "$root"/* 2>/dev/null | sort -h | tail -n 12 || true
    else
        mark_warn "хранилища нет"
    fi

    echo
    ui_info "== Лог =="
    logfile=$(settings_get logfile /var/log/rsnapshot.log)
    if [[ -f "$logfile" ]]; then
        tail -n 20 "$logfile"
    else
        mark_warn "$logfile недоступен"
    fi
    return 0
}

# ─────────────── Запуск ───────────────

hooks_run() {
    local phase="$1" line cmd
    if [[ -f "$HOOKS_FILE" ]]; then
        while IFS= read -r line; do
            [[ -z "$line" || "$line" =~ ^# ]] && continue
            [[ "${line%%:*}" != "$phase" ]] && continue
            cmd="${line#*:}"
            [[ -z "$cmd" ]] && continue
            ui_info "Хук [$phase]: $cmd"
            bash -c "$cmd" || ui_warn "Хук завершился с ошибкой."
        done < "$HOOKS_FILE"
    fi
    return 0
}


free_kb() {
    df -Pk "$1" 2>/dev/null | awk 'NR==2{print $4}'
}

run_backup() {
    local c level mode args=() logfile rc avail
    if [[ -z "$(rsnapshot_bin)" ]]; then
        ui_err "rsnapshot не установлен."; return 1
    fi
    if [[ ! -f "$RSN_CONF" ]]; then
        ui_err "Нет $RSN_CONF — сначала сгенерируйте конфиг."; return 1
    fi
    check_tabs_only "$RSN_CONF" || return 1

    ui_title "Менеджер rsnapshot — запуск"
    local i=1
    for level in "${LEVELS[@]}"; do
        ui_item "$i" "$(level_title "$level")"
        i=$((i + 1))
    done
    echo
    ui_item 0 "Назад"
    ui_ask 4
    read_line c
    case "$c" in
        1) level="alpha" ;; 2) level="beta" ;; 3) level="gamma" ;; 4) level="delta" ;;
        0|"") return 0 ;;
        *) ui_warn "Нет такого пункта."; return 1 ;;
    esac

    echo
    ui_item 1 "dry-run (-t): показать команды без копирования"
    ui_item 2 "реальный запуск"
    echo
    ui_item 0 "Назад"
    ui_ask 2
    read_line c
    case "$c" in
        1) mode="dry" ;; 2) mode="real" ;; 0|"") return 0 ;;
        *) ui_warn "Нет такого пункта."; return 1 ;;
    esac

    if [[ "$mode" == "real" ]]; then
        avail=$(free_kb "$(settings_get snapshot_root /var/backups/rsnapshot/)")
        if [[ -n "$avail" ]] && (( avail < 1048576 )); then
            ui_warn "Свободно меньше 1 ГБ ($((avail / 1024)) МБ)."
            confirm "Продолжить?" || return 0
        fi
        confirm "Запустить rsnapshot $level по-настоящему?" || return 0
    fi

    logfile=$(settings_get logfile /var/log/rsnapshot.log)
    mkdir -p "$(dirname "$logfile")" 2>/dev/null
    args=(-c "$RSN_CONF")
    [[ "$mode" == "dry" ]] && args+=(-t)
    args+=(-v "$level")

    hooks_run pre
    ui_info "rsnapshot ${args[*]}"
    "$(rsnapshot_bin)" "${args[@]}" 2>&1 | tee -a "$logfile"
    rc=${PIPESTATUS[0]}

    if [[ "$mode" == "real" ]]; then
        case "$rc" in
            0) mark_ok "Успех."; state_set last_status ok; notify_send OK "rsnapshot $level: успех" ;;
            2) mark_warn "Завершено с предупреждениями (код 2)."; state_set last_status warn; notify_send WARN "rsnapshot $level: предупреждения" ;;
            *) mark_bad "Ошибка, код $rc."; state_set last_status err; notify_send ERR "rsnapshot $level: код $rc" ;;
        esac
        state_set last_run "$(date '+%Y-%m-%d %H:%M:%S')"
        state_set last_level "$level"
        state_set last_rc "$rc"
    else
        (( rc == 0 )) && mark_ok "Dry-run прошёл." || mark_bad "Dry-run: код $rc."
    fi
    hooks_run post
    return 0
}

# ─────────────── Восстановление ───────────────

snapshot_list() {
    local root
    root=$(settings_get snapshot_root /var/backups/rsnapshot/)
    [[ -d "$root" ]] || return 0
    find "$root" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null | sort
}

do_restore() {
    local root snap n pattern matches pick src target orig rel
    root=$(settings_get snapshot_root /var/backups/rsnapshot/)
    if [[ ! -d "$root" ]]; then
        ui_err "Хранилище $root отсутствует."; return 1
    fi

    ui_title "Менеджер rsnapshot — восстановление"
    local -a snaps=()
    local i=1 d
    while IFS= read -r d; do
        [[ -z "$d" ]] && continue
        snaps+=("$d")
        printf ' %s%2d)%s %s\n' "$GREEN" "$i" "$NC" "$d"
        i=$((i + 1))
    done < <(snapshot_list)
    (( ${#snaps[@]} > 0 )) || { ui_warn "Снапшотов нет."; return 0; }

    printf '%s' "${CYAN}Номер снапшота (0 — отмена): ${NC}"
    read_line n
    [[ "$n" == "0" || -z "$n" ]] && return 0
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#snaps[@]} )) || { ui_err "Нет такого номера."; return 1; }
    snap="$root/${snaps[$((n - 1))]}"

    printf '%s' "${CYAN}Что искать внутри снапшота (часть пути, например etc/passwd): ${NC}"
    read_line pattern
    [[ -z "$pattern" ]] && return 0

    matches=$(find "$snap" -path "*${pattern}*" 2>/dev/null | head -n 50)
    if [[ -z "$matches" ]]; then
        ui_warn "Ничего не найдено."; return 0
    fi
    ui_info "Найдено (до 50):"
    local -a found=()
    i=1
    while IFS= read -r d; do
        found+=("$d")
        printf ' %s%2d)%s %s\n' "$GREEN" "$i" "$NC" "${d#"$snap"/}"
        i=$((i + 1))
    done <<< "$matches"

    printf '%s' "${CYAN}Номер файла (0 — отмена): ${NC}"
    read_line pick
    [[ "$pick" == "0" || -z "$pick" ]] && return 0
    [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#found[@]} )) || { ui_err "Нет такого номера."; return 1; }
    src="${found[$((pick - 1))]}"

    printf '%s' "${CYAN}Каталог назначения (пусто — вернуть на исходное место): ${NC}"
    read_line target

    if [[ -z "$target" ]]; then
        rel="${src#"$snap"/}"
        orig="/${rel#*/}"
        ui_info "Исходный путь: $orig"
        confirm "Перезаписать $orig?" || return 0
        target=$(dirname "$orig")
    else
        mkdir -p "$target" || { ui_err "Не удалось создать $target"; return 1; }
    fi

    ui_info "Проверка (dry-run):"
    rsync -a --dry-run --itemize-changes "$src" "$target/" || { ui_err "dry-run не прошёл."; return 1; }
    confirm "Выполнить восстановление?" || return 0
    if rsync -a "$src" "$target/"; then
        mark_ok "Восстановлено в $target/"
    else
        ui_err "Ошибка rsync."
    fi
    return 0
}

# ─────────────── Cron ───────────────

cron_show() {
    if [[ -f "$CRON_FILE" ]]; then
        ui_info "Содержимое $CRON_FILE:"
        sed -n '1,20p' "$CRON_FILE"
    else
        ui_warn "Cron-задача отсутствует."
    fi
    local lvl off_list=""
    for lvl in "${LEVELS[@]}"; do
        case "$(settings_get "cron_$lvl" "$(cron_default "$lvl")")" in
            ""|off|OFF|no|none) off_list+="$lvl " ;;
        esac
    done
    [[ -n "$off_list" ]] && ui_warn "Выключены уровни: ${off_list% }"
    return 0
}

cron_write() {
    local tmp bin lvl sched
    bin=$(rsnapshot_bin)
    [[ -n "$bin" ]] || { ui_err "rsnapshot не установлен."; return 1; }
    tmp=$(mktemp) || return 1
    {
        printf '%s\n' "$CRON_MARK"
        printf '# Правки вручную будут перезаписаны.\n'
        for lvl in "${LEVELS[@]}"; do
            sched=$(settings_get "cron_$lvl" "$(cron_default "$lvl")")
            case "$sched" in
                ""|off|OFF|no|none) continue ;;
            esac
            printf '%s root %s -c %s %s\n' "$sched" "$bin" "$RSN_CONF" "$lvl"
        done
    } > "$tmp"
    backup_file "$CRON_FILE" >/dev/null
    if mv "$tmp" "$CRON_FILE"; then
        chmod 644 "$CRON_FILE"
        log_change "расписание cron записано: $CRON_FILE"
        ui_ok "Записано: $CRON_FILE"
    else
        ui_err "Не удалось записать $CRON_FILE"
        rm -f "$tmp"
        return 1
    fi
    return 0
}


# ─────────────── Уведомления по почте ───────────────

mail_get() {
    local key="$1" def="${2:-}"
    [[ -f "$MAIL_FILE" ]] || { printf '%s' "$def"; return 0; }
    local v
    v=$(awk -F= -v k="$key" '$1==k { sub(/^[^=]*=/, ""); print; exit }' "$MAIL_FILE")
    printf '%s' "${v:-$def}"
}

mail_set() {
    local key="$1" val="$2" tmp
    ensure_mgr_dir || return 1
    tmp=$(mktemp) || return 1
    if [[ -f "$MAIL_FILE" ]]; then
        KEY="$key" VAL="$val" awk -F= 'BEGIN{k=ENVIRON["KEY"]; v=ENVIRON["VAL"]}
            $1==k { if (!done) { print k "=" v; done=1 }; next }
            { print }
            END { if (!done) print k "=" v }' "$MAIL_FILE" > "$tmp"
    else
        printf '%s=%s\n' "$key" "$val" > "$tmp"
    fi
    mv "$tmp" "$MAIL_FILE" || return 1
    chmod 600 "$MAIL_FILE"
    return 0
}

mail_pkgs_missing() {
    local miss=()
    command -v msmtp >/dev/null 2>&1 || miss+=("msmtp")
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] || miss+=("ca-certificates")
    ( IFS=', '; printf '%s' "${miss[*]}" )
}

mail_tls_label() {
    case "$(mail_get tls starttls)" in
        ssl)  printf 'SSL' ;;
        none) printf 'без шифрования' ;;
        *)    printf 'STARTTLS' ;;
    esac
}

mail_server_line() {
    local h p
    h=$(mail_get host '')
    p=$(mail_get port '')
    if [[ -z "$h" ]]; then
        printf 'не настроен'
    else
        printf '%s:%s, %s' "$h" "${p:-587}" "$(mail_tls_label)"
    fi
}

msmtprc_write() {   # файл host port user pass from tls
    local out="$1" host="$2" port="$3" user="$4" pass="$5" from="$6" tls="$7" auth tmp
    [[ -n "$host" ]] || return 1
    mkdir -p "$(dirname "$MAIL_LOG")" 2>/dev/null && chmod 700 "$(dirname "$MAIL_LOG")" 2>/dev/null
    auth="off"; [[ -n "$user" ]] && auth="on"
    tmp=$(mktemp) || return 1
    {
        printf 'defaults\n'
        printf 'auth %s\n' "$auth"
        if [[ "$tls" == "none" ]]; then
            printf 'tls off\n'
        else
            printf 'tls on\n'
            if [[ "$tls" == "ssl" ]]; then printf 'tls_starttls off\n'; else printf 'tls_starttls on\n'; fi
            printf 'tls_trust_file /etc/ssl/certs/ca-certificates.crt\n'
        fi
        printf 'logfile %s\n' "$MAIL_LOG"
        printf 'account default\n'
        printf 'host %s\n' "$host"
        printf 'port %s\n' "$port"
        [[ -n "$user" ]] && printf 'user %s\n' "$user"
        [[ -n "$pass" ]] && printf 'password %s\n' "$pass"
        printf 'from %s\n' "${from:-$user}"
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$out" || { rm -f "$tmp"; return 1; }
    chmod 600 "$out"
    return 0
}

mail_write_msmtprc() {
    msmtprc_write "$MSMTPRC" "$(mail_get host '')" "$(mail_get port '587')" \
        "$(mail_get user '')" "$(mail_get pass '')" \
        "$(mail_get from "$(mail_get user '')")" "$(mail_get tls starttls)"
}

mail_body() {
    local status="$1" msg="$2"
    printf '%s\n\nХост: %s\nВремя: %s\n' "$msg" "$(hostname)" "$(date '+%d.%m.%Y %H:%M:%S %Z')"
    printf 'Статус: %s\n' "$status"
}

# Отправка через указанный msmtprc. Коды: 0 — успех, 2 — нет получателей, 4 — нет msmtp.
mail_send_conf() {
    local conf="$1" from="$2" subject="$3" body="$4"
    shift 4
    local -a rcpts=()
    if (( $# )); then
        rcpts=("$@")
    else
        [[ -f "$RECIPIENTS_FILE" ]] && mapfile -t rcpts < <(grep -v '^[[:space:]]*$' "$RECIPIENTS_FILE")
    fi
    (( ${#rcpts[@]} )) || return 2
    command -v msmtp >/dev/null 2>&1 || return 4
    printf 'From: %s\nTo: %s\nSubject: %s\nDate: %s\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' \
        "$from" "${rcpts[*]}" "$subject" "$(date -R)" "$body" \
        | msmtp -C "$conf" "${rcpts[@]}" 2>>"$MAIL_LOG"
    return $?
}

# Отправка штатным конфигом. Коды: 0 — успех, 2 — нет получателей, 3 — нет конфига сервера, 4 — нет msmtp.
mail_send() {
    local subject="$1" body="$2"
    command -v msmtp >/dev/null 2>&1 || return 4
    [[ -n "$(mail_get host '')" ]] || return 3
    mail_write_msmtprc || return 3
    mail_send_conf "$MSMTPRC" "$(mail_get from "$(mail_get user '')")" "$subject" "$body"
}

notify_send() {
    local status="$1" msg="$2"
    [[ "$(settings_get notify_channel none)" == "mail" ]] || return 0
    case "$status" in
        OK)   [[ "$(mail_get notify_on_ok on)" == "on" ]]   || return 0 ;;
        WARN) [[ "$(mail_get notify_on_warn on)" == "on" ]] || return 0 ;;
        ERR)  [[ "$(mail_get notify_on_error on)" == "on" ]] || return 0 ;;
        TEST) ;;
        *) return 0 ;;
    esac
    mail_send "rsnapshot: $status" "$(mail_body "$status" "$msg")"
}

# ── Получатели ──

RCPT=()

recipients_load() {
    RCPT=()
    [[ -f "$RECIPIENTS_FILE" ]] || return 0
    mapfile -t RCPT < <(grep -v '^[[:space:]]*$' "$RECIPIENTS_FILE")
    # миграция старого формата: mail.conf с один адресом в первой строке
    if (( ${#RCPT[@]} == 0 )) && [[ -s "$MAIL_FILE" ]] && ! grep -q '=' "$MAIL_FILE"; then
        local old; old=$(head -n1 "$MAIL_FILE")
        [[ -n "$old" ]] && { RCPT=("$old"); recipients_save; }
    fi
}

recipients_save() {
    ensure_mgr_dir || return 1
    local tmp old="" new; [[ -f "$RECIPIENTS_FILE" ]] && old=$(sha256sum "$RECIPIENTS_FILE" | awk '{print $1}')
    tmp=$(mktemp) || return 1
    if (( ${#RCPT[@]} )); then printf '%s\n' "${RCPT[@]}" > "$tmp"; else : > "$tmp"; fi
    mv "$tmp" "$RECIPIENTS_FILE" || return 1
    chmod 600 "$RECIPIENTS_FILE"
    new=$(sha256sum "$RECIPIENTS_FILE" | awk '{print $1}')
    [[ "$old" != "$new" ]] && log_change "получатели уведомлений: ${#RCPT[@]} адрес(ов)"
    return 0
}

mail_valid_addr() {
    [[ "$1" =~ ^[^@[:space:],]+@[^@[:space:],]+\.[^@[:space:],]+$ ]]
}

recipients_print() {
    local i=0 a
    if (( ${#RCPT[@]} == 0 )); then ui_info "Получателей нет."; return 0; fi
    for a in "${RCPT[@]}"; do i=$((i + 1)); printf ' %s%2d)%s %s\n' "$GREEN" "$i" "$NC" "$a"; done
}

recipients_pick() {
    local v
    if (( ${#RCPT[@]} == 0 )); then ui_info "Получателей нет."; return 1; fi
    printf '%s' "${CYAN}Номер получателя (пусто — отмена): ${NC}"
    read_line v
    RCPT_PICK=""
    [[ -z "$v" ]] && return 1
    if ! [[ "$v" =~ ^[0-9]+$ ]] || (( 10#$v < 1 || 10#$v > ${#RCPT[@]} )); then
        ui_err "Нет такого номера."; sleep 1; return 1
    fi
    RCPT_PICK=$((10#$v))
    return 0
}

recipients_add() {
    local v
    ui_title "Уведомления — получатели: добавление"
    printf '%s' "${CYAN}Адрес почты: ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Отменено."; ui_pause; return 0; }
    if ! mail_valid_addr "$v"; then ui_err "Похоже, это не адрес почты."; ui_pause; return 0; fi
    RCPT+=("$v"); recipients_save; ui_ok "Добавлен: $v"; ui_pause
}

recipients_edit() {
    local n v old
    ui_title "Уведомления — получатели: изменение"
    if ! recipients_pick; then ui_pause; return 0; fi
    n="$RCPT_PICK"; old="${RCPT[$((n - 1))]}"
    printf '%s' "${CYAN}Новый адрес [$old]: ${NC}"
    read_line v
    [[ -z "$v" ]] && { ui_warn "Без изменений."; ui_pause; return 0; }
    if ! mail_valid_addr "$v"; then ui_err "Похоже, это не адрес почты."; ui_pause; return 0; fi
    RCPT[$((n - 1))]="$v"; recipients_save; ui_ok "Сохранено."; ui_pause
}

recipients_delete() {
    local n old
    ui_title "Уведомления — получатели: удаление"
    if ! recipients_pick; then ui_pause; return 0; fi
    n="$RCPT_PICK"; old="${RCPT[$((n - 1))]}"
    unset 'RCPT[n-1]'; RCPT=("${RCPT[@]}")
    recipients_save; ui_ok "Удалён: $old"; ui_pause
}

recipients_menu() {
    local c
    recipients_load
    while :; do
        ui_title "Уведомления — получатели"
        printf ' %sВсего: %s\n\n' "$CYAN" "${#RCPT[@]}"
        recipients_print
        echo
        ui_item 1 "Добавить"
        ui_item 2 "Редактировать"
        ui_item 3 "Удалить"
        echo
        ui_item 0 "Назад"
        ui_ask 3
        read_line c
        case "$c" in
            1) recipients_add ;;
            2) recipients_edit ;;
            3) recipients_delete ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ── Сервер ──

mail_test_send() {
    local rc addr from
    ui_title "Уведомления — тест отправки"
    if [[ -z "$(mail_get host '')" ]]; then
        ui_err "Сервер не настроен — отправлять некуда."
        ui_pause
        return 0
    fi
    if [[ -n "$(mail_pkgs_missing)" ]]; then
        ui_err "msmtp не установлен — сначала «Проверить пакеты»."
        ui_pause
        return 0
    fi
    printf '%s' "${CYAN}Адрес для теста (пусто — всем настроенным получателям): ${NC}"
    read_line addr
    if [[ -n "$addr" ]] && ! mail_valid_addr "$addr"; then
        ui_err "Похоже, это не адрес почты."
        ui_pause
        return 0
    fi
    if [[ -z "$addr" ]] && { [[ ! -f "$RECIPIENTS_FILE" ]] || ! awk 'NF{found=1} END{exit !found}' "$RECIPIENTS_FILE" 2>/dev/null; }; then
        ui_err "Получателей нет — введите адрес вручную."
        ui_pause
        return 0
    fi
    from=$(mail_get from "$(mail_get user '')")
    rc=0
    if [[ -n "$addr" ]]; then
        if mail_write_msmtprc; then
            mail_send_conf "$MSMTPRC" "$from" "rsnapshot: TEST" \
                "$(mail_body TEST "Проверка отправки из rsnapshot.sh")" "$addr" || rc=$?
        else
            rc=3
        fi
    else
        mail_send "rsnapshot: TEST" "$(mail_body TEST "Проверка отправки из rsnapshot.sh")" || rc=$?
    fi
    case "$rc" in
        0) ui_ok "Письмо отправлено: ${addr:-все получатели}." ;;
        2) ui_err "Нет получателей — добавьте адрес." ;;
        3) ui_err "Не задан SMTP-сервер." ;;
        4) ui_err "msmtp не установлен — «Проверить пакеты»." ;;
        *) ui_err "Ошибка отправки, код $rc. Подробности в $MAIL_LOG." ;;
    esac
    ui_pause
}

mail_server_menu() {
    local c v host port user pass from tls testconf rc miss checkaddr configured
    miss=$(mail_pkgs_missing)
    if [[ -n "$miss" ]]; then
        ui_title "Уведомления — почтовый сервер"
        ui_warn "Не хватает пакетов: $miss"
        ui_info "Без msmtp и сертификатов настройка невозможна."
        ui_info "Сначала выполните пункт «Проверить пакеты»."
        ui_pause
        return 0
    fi
    while :; do
        configured=0
        [[ -f "$MAIL_FILE" && -n "$(mail_get host '')" ]] && configured=1
        ui_title "Уведомления — почтовый сервер"
        ui_kv "Сервер" "$(mail_server_line)"
        ui_kv "Пользователь" "$(mail_get user '—')"
        ui_kv "Пароль" "$([[ -n "$(mail_get pass '')" ]] && echo задан || echo 'не задан')"
        ui_kv "Отправитель" "$(mail_get from "$(mail_get user '—')")"
        echo
        ui_item 1 "Настроить доставку почты"
        (( configured )) && ui_item 2 "Отправить тестовое письмо"
        (( configured )) && ui_item 3 "Удалить настройки сервера"
        echo
        ui_item 0 "Назад"
        echo
        if (( configured )); then ui_ask 3; else ui_ask 1; fi
        read_line c
        case "$c" in
            1)
                ui_title "Уведомления — параметры SMTP"
                host=$(mail_get host ''); port=$(mail_get port '587')
                user=$(mail_get user ''); from=$(mail_get from "$user"); tls=$(mail_get tls starttls)
                pass=$(mail_get pass '')
                printf '%s' "${CYAN}SMTP-сервер [${host:-не задан}]: ${NC}"
                read_line v; [[ -n "$v" ]] && host="$v"
                printf '%s' "${CYAN}Порт [${port}]: ${NC}"
                read_line v; [[ -n "$v" ]] && port="$v"
                printf '%s' "${CYAN}Пользователь [${user:-без авторизации}]: ${NC}"
                read_line v; [[ -n "$v" ]] && user="$v"
                printf '%s' "${CYAN}Пароль (не отображается; пусто — оставить прежний): ${NC}"
                IFS= read -rs v; printf '\n'
                [[ -n "$v" ]] && pass="$v"
                printf '%s' "${CYAN}Адрес отправителя [${from:-$user}]: ${NC}"
                read_line v; [[ -n "$v" ]] && from="$v"
                printf '%s' "${CYAN}Шифрование: 1) STARTTLS  2) SSL  3) без шифрования [$(mail_tls_label)]: ${NC}"
                read_line v
                case "$v" in
                    1) tls=starttls ;;
                    2) tls=ssl; [[ "$port" == "587" ]] && port=465 ;;
                    3) tls=none ;;
                esac
                if [[ -z "$host" ]]; then
                    ui_err "Без SMTP-сервера сохранять нечего."
                    ui_pause
                    continue
                fi
                printf '%s' "${CYAN}Адрес для проверки (куда отправить тестовое письмо): ${NC}"
                read_line checkaddr
                if ! mail_valid_addr "$checkaddr"; then
                    ui_err "Нужен корректный адрес — без проверки настройки не сохраняются."
                    ui_pause
                    continue
                fi
                testconf="$MGR_DIR/msmtprc.test"
                if ! msmtprc_write "$testconf" "$host" "$port" "$user" "$pass" "$from" "$tls"; then
                    ui_err "Не удалось подготовить проверочный конфиг."
                    ui_pause
                    continue
                fi
                ui_info "Проверяю отправку на $checkaddr..."
                rc=0
                mail_send_conf "$testconf" "${from:-$user}" "rsnapshot: TEST" \
                    "$(mail_body TEST "Проверка отправки из rsnapshot.sh")" "$checkaddr" || rc=$?
                rm -f -- "$testconf"
                case "$rc" in
                    0)
                        if msmtprc_write "$MSMTPRC" "$host" "$port" "$user" "$pass" "$from" "$tls"; then
                            mail_set host "$host"; mail_set port "$port"
                            mail_set user "$user"; mail_set from "$from"; mail_set tls "$tls"
                            [[ -n "$pass" ]] && mail_set pass "$pass"
                            log_change "почта: SMTP настроен ($host:$port)"
                            ui_ok "Отправка проверена — настройки сохранены."
                        else
                            ui_err "Проверка прошла, но записать конфиг msmtp не удалось."
                        fi ;;
                    2) ui_err "Нет получателей — настройки не сохранены." ;;
                    4) ui_err "msmtp не установлен — настройки не сохранены." ;;
                    *) ui_err "Проверка не удалась (код $rc) — настройки НЕ сохранены."
                       printf '%s\n' "--- $MAIL_LOG ---"
                       tail -n 3 "$MAIL_LOG" 2>/dev/null ;;
                esac
                ui_pause ;;
            2) mail_test_send ;;
            3) mail_server_forget ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

mail_server_forget() {
    ui_title "Уведомления — удаление настроек сервера"
    if [[ ! -f "$MAIL_FILE" && ! -f "$MSMTPRC" ]]; then
        ui_info "Настроек сервера нет."
        ui_pause
        return 0
    fi
    ui_kv "Сервер" "$(mail_server_line)"
    ui_kv "Пользователь" "$(mail_get user '—')"
    echo
    ui_warn "Будут удалены сервер, логин и пароль. Получатели и условия останутся."
    confirm "Удалить настройки сервера?" || return 0
    rm -f -- "$MAIL_FILE" "$MSMTPRC"
    settings_set notify_channel none
    log_change "почта: настройки сервера удалены"
    ui_ok "Настройки сервера удалены, уведомления выключены."
    ui_pause
}

# ── Условия ──

mail_cond_label() { [[ "$(mail_get "$1" on)" == "on" ]] && printf 'да' || printf 'нет'; }

mail_conditions_menu() {
    local c
    while :; do
        ui_title "Уведомления — условия"
        ui_kv "Успешный бэкап" "$(mail_cond_label notify_on_ok)"
        ui_kv "Предупреждения (код 2)" "$(mail_cond_label notify_on_warn)"
        ui_kv "Ошибки" "$(mail_cond_label notify_on_error)"
        echo
        ui_item 1 "Успешный бэкап"
        ui_item 2 "Предупреждения (код 2)"
        ui_item 3 "Ошибки"
        echo
        ui_item 0 "Назад"
        echo
        ui_ask 3
        read_line c
        case "$c" in
            1|2|3)
                local key
                case "$c" in
                    1) key=notify_on_ok ;;
                    2) key=notify_on_warn ;;
                    *) key=notify_on_error ;;
                esac
                if [[ "$(mail_get "$key" on)" == "on" ]]; then mail_set "$key" off; else mail_set "$key" on; fi
                ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ── Проверка пакетов ──

mail_pkgs_menu() {
    local miss out
    miss=$(mail_pkgs_missing)
    ui_title "Уведомления — пакеты"
    if [[ -z "$miss" ]]; then
        mark_ok "msmtp установлен"
        mark_ok "сертификаты на месте"
        echo
        ui_info "Ничего устанавливать не нужно."
        ui_pause
        return 0
    fi
    ui_warn "Не хватает: $miss"
    echo
    ui_info "Нужны пакеты msmtp и ca-certificates (проверка TLS-сертификатов)."
    if ! confirm "Установить их через apt-get?"; then return 0; fi
    if ! command -v apt-get >/dev/null 2>&1; then
        ui_err "apt-get не найден — установите пакеты вручную."
        ui_pause
        return 0
    fi
    # shellcheck disable=SC2086
    out=$(DEBIAN_FRONTEND=noninteractive apt-get install -y $miss 2>&1)
    if command -v msmtp >/dev/null 2>&1; then
        ui_ok "Установлено."
    else
        ui_err "Установка не удалась. Последние строки:"
        printf '%s\n' "$out" | tail -n 5
    fi
    ui_pause
}

notify_menu() {
    local c miss
    while :; do
        miss=$(mail_pkgs_missing)
        ui_title "Менеджер rsnapshot — уведомления"
        if [[ -n "$miss" ]]; then
            mark_bad "нет пакетов: $miss"
        else
            mark_ok "msmtp и сертификаты на месте"
        fi
        ui_kv "Почта" "$([[ "$(settings_get notify_channel none)" == "mail" ]] && echo включена || echo выключена)"
        ui_kv "Сервер" "$(mail_server_line)"
        ui_kv "Получателей" "$( [[ -f "$RECIPIENTS_FILE" ]] && awk 'NF{c++} END{print c+0}' "$RECIPIENTS_FILE" || echo 0 )"
        ui_kv "Условия" "успех — $(mail_cond_label notify_on_ok), предупреждения — $(mail_cond_label notify_on_warn), ошибки — $(mail_cond_label notify_on_error)"
        echo
        ui_item 1 "Проверить пакеты"
        ui_item 2 "Подключение к серверу"
        ui_item 3 "Получатели"
        ui_item 4 "Условия уведомлений"
        ui_item 5 "Включить / выключить"
        echo
        ui_item 0 "Назад"
        echo
        ui_ask 5
        read_line c
        case "$c" in
            1) mail_pkgs_menu ;;
            2) mail_server_menu ;;
            3) recipients_menu ;;
            4) mail_conditions_menu ;;
            5)
                ui_title "Уведомления — включение"
                if [[ "$(settings_get notify_channel none)" == "mail" ]]; then
                    settings_set notify_channel none; ui_ok "Уведомления выключены."
                else
                    if [[ ! -f "$MAIL_FILE" || -z "$(mail_get host '')" ]]; then
                        ui_err "Сервер не настроен — включать нечего."
                    elif ! awk 'NF{found=1} END{exit !found}' "$RECIPIENTS_FILE" 2>/dev/null; then
                        ui_err "Нет получателей — включать нечего."
                    else
                        settings_set notify_channel mail; ui_ok "Уведомления включены."
                    fi
                fi
                ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Хуки ───────────────


hooks_menu() {
    local c phase cmd
    while :; do
        ui_title "Глобальные хуки"
        ui_info "Действуют на все хосты. Для отдельного хоста хуков нет — только общие."
        if [[ -s "$HOOKS_FILE" ]]; then
            sed -n '1,20p' "$HOOKS_FILE"
        else
            ui_warn "Хуков нет."
        fi
        echo
        ui_item 1 "Добавить pre (перед копированием)"
        ui_item 2 "Добавить post (после копирования)"
        ui_item 3 "Очистить"
        echo
        ui_item 0 "Назад"
        ui_ask 3
        read_line c
        case "$c" in
            1|2)
                ui_title "Глобальные хуки — добавление"
                phase="pre"; [[ "$c" == "2" ]] && phase="post"
                printf '%s' "${CYAN}Команда: ${NC}"
                read_line cmd
                if [[ -n "$cmd" ]]; then
                    ensure_mgr_dir
                    touch "$HOOKS_FILE"; chmod 600 "$HOOKS_FILE"
                    printf '%s:%s\n' "$phase" "$cmd" >> "$HOOKS_FILE"
                    ui_ok "Добавлено."
                fi
                ui_pause ;;
            3) ui_title "Глобальные хуки — очистка"
               confirm "Очистить хуки?" && : > "$HOOKS_FILE" && ui_ok "Очищено."; ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Обслуживание ───────────────

mgr_backup() {
    ui_title "Обслуживание — бэкап конфигурации менеджера"
    local dir="/var/backups/rsnapshot-manager" file
    if [[ "${RSN_MGR_DIR:-}" != "" ]]; then
        dir="$MGR_DIR/backups"
    fi
    mkdir -p "$dir" || return 1
    file="$dir/mgr-$(date +%Y%m%d%H%M%S).tar.gz"
    tar -czf "$file" -C / "${RSN_CONF#/}" "${MGR_DIR#/}" 2>/dev/null || \
        tar -czf "$file" -C / "${MGR_DIR#/}" 2>/dev/null
    if [[ -f "$file" ]]; then
        log_change "бэкап конфигурации менеджера: $file"
        ui_ok "Создан: $file"
    else
        ui_err "Ошибка архива."; return 1
    fi
    return 0
}

mgr_restore() {
    ui_title "Обслуживание — восстановление конфигурации менеджера"
    local dir f
    dir="/var/backups/rsnapshot-manager"
    [[ "${RSN_MGR_DIR:-}" != "" ]] && dir="$MGR_DIR/backups"
    [[ -d "$dir" ]] || { ui_warn "Каталог $dir отсутствует."; return 0; }
    ls -1 "$dir"
    printf '%s' "${CYAN}Имя файла: ${NC}"
    read_line f
    [[ -z "$f" ]] && return 0
    [[ -f "$f" ]] || f="$dir/$f"
    [[ -f "$f" ]] || { ui_err "Файл не найден."; return 1; }
    confirm "Распаковать $f (перезапишет конфиги)?" || return 0
    if tar -xzf "$f" -C /; then
        log_change "восстановление конфигурации менеджера из $f"
        ui_ok "Восстановлено."
    else
        ui_err "Ошибка распаковки."
    fi
    return 0
}

host_backup_paths() {   # id → каталоги хоста во всех уровнях
    local id="$1" root lvl d
    root=$(settings_get snapshot_root /var/backups/rsnapshot/)
    for lvl in "${LEVELS[@]}"; do
        for d in "$root/$lvl".[0-9]*; do
            [[ -d "$d/$id" ]] && printf '%s\n' "$d/$id"
        done
    done
    return 0
}

delete_host_backups() {
    local id name root d rel folder size n f i
    local -a found=() folders=() targets=()
    host_pick "Номер хоста" || return 0
    id="$HOST_PICK_ID"
    name=$(host_info_get "$id" name "$id")
    root=$(settings_get snapshot_root /var/backups/rsnapshot/)
    ui_title "Обслуживание — удаление копий хоста"
    ui_kv "Хост" "$name ($id)"
    ui_kv "Хранилище" "$root"
    if [[ ! -d "$root" ]]; then ui_warn "Хранилище не найдено."; return 0; fi
    mapfile -t found < <(host_backup_paths "$id")
    if (( ${#found[@]} == 0 )); then ui_warn "Копий этого хоста нет."; return 0; fi
    echo
    for d in "${found[@]}"; do
        size=$(du -sh "$d" 2>/dev/null | cut -f1)
        printf ' %s%s%s — %s\n' "$YELLOW" "${d#"$root"/}" "$NC" "$size"
    done
    echo
    ui_item 1 "Удалить все копии хоста (все уровни)"
    ui_item 2 "Удалить папку хоста (все уровни)"
    echo
    ui_item 0 "Отмена"
    ui_ask 2
    read_line f
    case "$f" in
        1)
            size=$(du -sch "${found[@]}" 2>/dev/null | tail -n1 | cut -f1)
            confirm "Удалить ${#found[@]} каталог(ов) на $size без возможности восстановления?" || return 0
            n=0
            for d in "${found[@]}"; do rm -rf -- "$d" && n=$((n + 1)); done
            log_change "удалены все копии хоста $id ($name): каталогов $n, $size"
            ui_ok "Удалено каталогов: $n."
            ;;
        2)
            host_folders_load "$id"
            folders=("${HOST_FOLDERS[@]}")
            if (( ${#folders[@]} == 0 )); then ui_warn "У хоста нет папок."; return 0; fi
            echo
            i=0
            for folder in "${folders[@]}"; do
                i=$((i + 1))
                printf ' %s%d)%s %s\n' "$YELLOW" "$i" "$NC" "$folder"
            done
            printf '%s' "${CYAN}Номер папки (0 — отмена): ${NC}"
            read_line f
            [[ "$f" =~ ^[0-9]+$ ]] || { ui_warn "Нужен номер."; return 0; }
            (( f == 0 )) && return 0
            (( f <= ${#folders[@]} )) || { ui_warn "Нет такой папки."; return 0; }
            folder="${folders[$((f - 1))]}"
            rel="${folder#/}"; rel="${rel%/}"
            if [[ -z "$rel" ]]; then ui_warn "Это корень — удаляйте хост целиком."; return 0; fi
            for d in "${found[@]}"; do
                [[ -e "$d/$rel" ]] && targets+=("$d/$rel")
            done
            if (( ${#targets[@]} == 0 )); then ui_warn "Папки $folder в копиях нет."; return 0; fi
            size=$(du -sch "${targets[@]}" 2>/dev/null | tail -n1 | cut -f1)
            confirm "Удалить $folder из ${#targets[@]} снапшотов на $size?" || return 0
            n=0
            for d in "${targets[@]}"; do rm -rf -- "$d" && n=$((n + 1)); done
            log_change "удалены копии папки $folder хоста $id ($name): каталогов $n, $size"
            ui_ok "Удалено каталогов: $n."
            ;;
        0|"") return 0 ;;
        *) ui_warn "Нет такого пункта." ;;
    esac
}

maintenance_menu() {
    local c logfile root lvl size avail
    while :; do
        ui_title "Менеджер rsnapshot — обслуживание резервных копий"
        root=$(settings_get snapshot_root /var/backups/rsnapshot/)
        ui_kv "хранилище" "$root"
        if [[ -d "$root" ]]; then
            avail=$(free_kb "$root")
            [[ -n "$avail" ]] && ui_kv "свободно" "$(numfmt --to=iec --suffix=B "$((avail * 1024))" 2>/dev/null || echo "${avail}K")"
            for lvl in "${LEVELS[@]}"; do
                if compgen -G "$root/$lvl.[0-9]*" >/dev/null; then
                    size=$(du -sch "$root/$lvl".[0-9]* 2>/dev/null | tail -n1 | cut -f1)
                    ui_kv "$lvl" "$size"
                else
                    ui_kv "$lvl" "нет снапшотов"
                fi
            done
        fi
        echo
        ui_item 1 "Ротация лога"
        ui_item 2 "Проверка целостности"
        ui_item 3 "Удалить все снапшоты уровня"
        ui_item 4 "Бэкап конфигурации менеджера"
        ui_item 5 "Восстановить конфигурацию менеджера"
        ui_item 6 "Удалить копии хоста"
        echo
        ui_item 0 "Назад"
        ui_ask 6
        read_line c
        case "$c" in
            1)
                ui_title "Обслуживание — ротация журнала"
                logfile=$(settings_get logfile /var/log/rsnapshot.log)
                if [[ -f "$logfile" ]]; then
                    confirm "Переименовать $logfile в .old и создать пустой?" || { ui_pause; continue; }
                    mv "$logfile" "${logfile}.old" && : > "$logfile" && chmod 600 "$logfile" && ui_ok "Готово."
                else
                    ui_warn "Лог не найден."
                fi
                ui_pause ;;
            2) diagnostics; ui_pause ;;
            3)
                ui_title "Обслуживание — удаление снапшотов уровня"
                ui_info "Уровни: alpha beta gamma delta"
                printf '%s' "${CYAN}Уровень: ${NC}"
                read_line lvl
                [[ " ${LEVELS[*]} " == *" $lvl "* ]] || { ui_warn "Нет такого уровня."; ui_pause; continue; }
                if ! compgen -G "$root/$lvl.[0-9]*" >/dev/null; then
                    ui_warn "Снапшотов $lvl нет."; ui_pause; continue
                fi
                printf '%s\n' "$root/$lvl".[0-9]* 
                confirm "Удалить весь ряд $lvl (нумерация уровня начнётся заново)?" || { ui_pause; continue; }
                rm -rf "$root/$lvl".[0-9]* && ui_ok "Удалено."
                ui_pause ;;
            4) mgr_backup; ui_pause ;;
            5) mgr_restore; ui_pause ;;
            6) delete_host_backups; ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Управление сервисом ───────────────

cron_active() { systemctl is-active --quiet cron 2>/dev/null; }
cron_enabled() { systemctl is-enabled --quiet cron 2>/dev/null; }


# Пояснения к параметрам rsnapshot.conf
conf_param_desc() {
    case "$1" in
        config_version)   printf 'версия формата файла (обязательный параметр)' ;;
        snapshot_root)    printf 'корневой каталог, где хранятся снапшоты' ;;
        no_create_root)   printf '1 — не создавать корневой каталог автоматически' ;;
        cmd_cp)           printf 'команда копирования файлов' ;;
        cmd_rm)           printf 'команда удаления файлов' ;;
        cmd_rsync)        printf 'команда синхронизации rsync' ;;
        cmd_ssh)          printf 'команда ssh для удалённых хостов' ;;
        cmd_logger)       printf 'команда записи в системный журнал' ;;
        cmd_du)           printf 'команда подсчёта размера каталога' ;;
        link_dest)        printf '1 — неизменённые файлы берутся жёсткими ссылками из прошлого снапшота (экономия места)' ;;
        sync_first)       printf '1 — сначала синхронизация, затем копирование (надёжнее, но нужно два прохода)' ;;
        verbose)          printf 'подробность вывода в консоль (1–5)' ;;
        loglevel)         printf 'подробность записи в журнал (1–5)' ;;
        logfile)          printf 'файл журнала' ;;
        lockfile)         printf 'файл блокировки — не даёт запустить две копии одновременно' ;;
        include_conf)     printf 'подключить ещё один файл конфигурации' ;;
        exclude)          printf 'шаблон: что не копировать' ;;
        include)          printf 'шаблон: что копировать принудительно' ;;
        exclude_file)     printf 'файл со списком исключений' ;;
        include_file)     printf 'файл со списком включений' ;;
        retain)           printf 'сколько копий данного уровня хранить' ;;
        interval)         printf 'имя уровня хранения (alpha, beta, gamma, delta)' ;;
        backup)           printf 'задание: что и куда копировать' ;;
        backup_script)    printf 'скрипт, чей вывод сохраняется как снапшот' ;;
        *)                printf 'неизвестный параметр — rsnapshot может его проигнорировать' ;;
    esac
}

conf_opt_desc() {
    case "$1" in
        ssh_args=*)              printf 'параметры ssh (порт, ключ)' ;;
        +rsync_long_args=*)      printf 'дополнительные параметры rsync к стандартным' ;;
        rsync_long_args=*)       printf 'замена стандартных параметров rsync' ;;
        exclude=*)               printf 'исключение для этого задания' ;;
        include=*)               printf 'принудительное включение для этого задания' ;;
        one_fs=1)                printf 'не выходить за пределы одной файловой системы' ;;
        *)                       printf 'дополнительный параметр задания' ;;
    esac
}

conf_parse() {   # путь к файлу
    local file="$1" raw line key rest val lvl cnt i j opt
    local -a gen=() levels=() jobs=()
    local tabs=0

    [[ -f "$file" ]] || { ui_err "Файл не найден: $file"; return 1; }
    [[ -r "$file" ]] || { ui_err "Нет доступа на чтение: $file"; return 1; }

    ui_title "Разбор конфигурации rsnapshot"
    ui_kv "Файл" "$file"

    while IFS= read -r raw || [[ -n "$raw" ]]; do
        line="${raw#"${raw%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == *$'\t'* ]] && tabs=1

        if [[ "$line" == *$'\t'* ]]; then
            key="${line%%$'\t'*}"
            rest="${line#*$'\t'}"
        else
            key="${line%%[[:space:]]*}"
            rest="${line#"$key"}"
            rest="${rest#"${rest%%[![:space:]]*}"}"
        fi

        case "$key" in
            backup|backup_script) jobs+=("$line") ;;
            retain)
                levels+=("$(printf '%s' "$rest" | tr '\t' ' ')") ;;
            interval) ;;   # уровни и так видны в retain
            *)
                gen+=("$key"$'\t'"$rest") ;;
        esac
    done < "$file"

    echo
    ui_info "Общие параметры"
    if (( ${#gen[@]} == 0 )); then
        ui_warn "Общих параметров нет."
    else
        for i in "${gen[@]}"; do
            key="${i%%$'\t'*}"; val="${i#*$'\t'}"
            printf ' %s%-16s%s %s' "$YELLOW" "$key" "$NC" "${val:-—}"
            printf '  %s(%s)%s\n' "$CYAN" "$(conf_param_desc "$key")" "$NC"
        done
    fi

    echo
    ui_info "Уровни хранения"
    if (( ${#levels[@]} == 0 )); then
        ui_warn "Уровни не заданы — задания не будут выполняться по расписанию."
    else
        for i in "${levels[@]}"; do
            lvl="${i%%[[:space:]]*}"; cnt="${i#"$lvl"}"; cnt="${cnt#"${cnt%%[![:space:]]*}"}"
            printf ' %s%-8s%s копий: %s%s%s — хранить столько снапшотов уровня\n' \
                "$YELLOW" "$lvl" "$NC" "$YELLOW" "${cnt:-0}" "$NC"
        done
    fi

    echo
    ui_info "Задания"
    if (( ${#jobs[@]} == 0 )); then
        ui_warn "Заданий нет — копировать нечего."
    else
        local n=0
        local -a f=()
        for i in "${jobs[@]}"; do
            n=$((n + 1))
            IFS=$'\t' read -r -a f <<< "$i"
            if [[ "$i" == backup_script* ]]; then
                printf ' %s%d) скрипт:%s %s\n' "$YELLOW" "$n" "$NC" "${f[1]:-?}"
                printf '    %sвывод сохраняется в%s %s\n' "$CYAN" "$NC" "${f[2]:-?}"
            else
                printf ' %s%d) %s%s%s  →  %s%s%s\n' "$YELLOW" "$n" "$NC" \
                    "${f[1]:-?}" "$NC" "$CYAN" "${f[2]:-?}" "$NC"
            fi
            for ((j = 3; j < ${#f[@]}; j++)); do
                opt="${f[$j]}"
                printf '    %s%s%s — %s\n' "$CYAN" "$opt" "$NC" "$(conf_opt_desc "$opt")"
            done
        done
    fi

    echo
    if (( tabs == 0 )); then
        ui_warn "В файле не найдено ни одного таба. rsnapshot требует разделять поля табами, а не пробелами."
    fi
    ui_info "Готово. Файл не изменялся."
}

service_state_line() {
    if cron_active; then
        printf ' Сервис cron: %s\n' "${GREEN}активен${NC}"
    else
        printf ' Сервис cron: %s\n' "${RED}не активен${NC}"
    fi
    if [[ -f "$CRON_FILE" ]]; then
        printf ' Задание rsnapshot: %s\n' "${GREEN}настроено${NC}"
    else
        printf ' Задание rsnapshot: %s\n' "${YELLOW}не настроено${NC}"
    fi
}


# ─────────────── Установка ───────────────

install_rsnapshot() {
    local pm
    pm=$(detect_package_manager)
    ui_info "Пакетный менеджер: $pm"
    case "$pm" in
        apt)    apt-get update -qq && apt-get install -y rsnapshot rsync openssh-client curl ;;
        dnf)    dnf install -y epel-release 2>/dev/null || true; dnf install -y rsnapshot rsync openssh-clients curl ;;
        yum)    yum install -y epel-release 2>/dev/null || true; yum install -y rsnapshot rsync openssh-clients curl ;;
        pacman) pacman -Sy --noconfirm rsnapshot rsync openssh curl ;;
        zypper) zypper install -y rsnapshot rsync openssh curl ;;
        *)      ui_err "Пакетный менеджер не определён."; return 1 ;;
    esac
    if [[ -n "$(rsnapshot_bin)" ]]; then
        mark_ok "rsnapshot установлен: $(rsnapshot_bin)"
        return 0
    fi
    ui_err "Установка не удалась."
    return 1
}

# ─────────────── Меню ───────────────

hosts_tree() {
    local id n i folder e conn gen
    gen=$(settings_get exclude_patterns '')
    if [[ -n "$gen" ]]; then
        printf ' %sГлобальные исключения:%s %s\n' "$CYAN" "$NC" "${gen//;/', '}"
    else
        printf ' Глобальные исключения: нет\n'
    fi
    if (( $(host_count) == 0 )); then
        ui_warn "Хостов нет."
        return 0
    fi
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        host_load "$id"
        host_folders_load "$id"
        host_excl_load "$id"
        n=${#HOST_FOLDERS[@]}; e=${#HOST_EXCL[@]}
        if [[ -z "$HOST_ADDR" ]]; then
            conn="локальный"
        else
            conn="${HOST_USER}@${HOST_ADDR}:${HOST_PORT}"
        fi
        printf '\n %s%s%s — %s, папок: %s' "$CYAN" "$HOST_NAME" "$NC" "$conn" "$n"
        (( e > 0 )) && printf ', исключений: %s' "$e"
        printf '\n'
        if (( n == 0 )); then
            printf '   (папок нет)\n'
        fi
        for ((i = 0; i < n; i++)); do
            folder="${HOST_FOLDERS[$i]}"
            if (( i == n - 1 )); then
                printf '   └─ %s\n' "$folder"
            else
                printf '   ├─ %s\n' "$folder"
            fi
        done
        if (( n > 0 && e > 0 )); then
            local exline="" pat
            for pat in "${HOST_EXCL[@]}"; do
                [[ -n "$exline" ]] && exline+=", "
                exline+="$pat"
            done
            printf '   %sисключено:%s %s\n' "$CYAN" "$NC" "$exline"
        fi
    done < <(host_ids)
    return 0
}

total_folders() {
    local id sum=0
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        sum=$((sum + $(host_folder_count "$id")))
    done < <(host_ids)
    printf '%s' "$sum"
}

host_default_pub() {
    local type priv
    type=$(settings_get ssh_key_type ed25519)
    priv=$(key_path "$type" 2>/dev/null) || return 1
    [[ -f "${priv}.pub" ]] || return 1
    printf '%s' "${priv}.pub"
}

# Пробует вход по ключу; при неудаче предлагает установить ключ или показать его.
host_connect_setup() {
    local id="$1" c pub portarg
    [[ -z "$HOST_ADDR" ]] && return 0
    if ssh_try; then
        mark_ok "Соединение с ${HOST_USER}@${HOST_ADDR} работает."
        return 0
    fi

    ui_warn "Войти по ключу не удалось."
    pub=$(host_default_pub 2>/dev/null) || pub=""
    echo
    if [[ -n "$pub" ]]; then
        printf ' %sСвой ключ — установите его на хост:%s\n' "$CYAN" "$NC"
        printf '   %s\n' "$(cat "$pub")"
        printf '   файл: %s\n' "$pub"
        portarg=""
        [[ -n "$HOST_PORT" && "$HOST_PORT" != "22" ]] && portarg="-p $HOST_PORT "
        printf '   команда: ssh-copy-id -i %s %s%s@%s\n' "$pub" "$portarg" "${HOST_USER:-root}" "$HOST_ADDR"
    else
        printf ' %sСвой ключ ещё не создан — его можно создать в разделе SSH-ключи.%s\n' "$CYAN" "$NC"
    fi
    echo
    ui_item 1 "Ввести пароль и установить свой ключ (ssh-copy-id)"
    ui_item 2 "Повторить проверку"
    ui_item 0 "Отмена"
    ui_ask 3
    read_line c
    case "$c" in
        1)
            if [[ -z "$pub" ]]; then
                ensure_key || return 1
                pub=$(host_default_pub 2>/dev/null) || { ui_err "Ключ не создан."; return 1; }
            fi
            ui_info "Подключение по паролю: ${HOST_USER}@${HOST_ADDR}. Введите пароль."
            local -a cp=(ssh-copy-id -i "$pub")
            [[ -n "$HOST_PORT" && "$HOST_PORT" != "22" ]] && cp+=(-p "$HOST_PORT")
            if "${cp[@]}" "${HOST_USER:-root}@${HOST_ADDR}"; then
                if ssh_try; then
                    mark_ok "Ключ установлен, вход без пароля работает."
                else
                    ui_err "Ключ отправлен, но вход без пароля не подтверждён."
                    return 1
                fi
            else
                ui_err "ssh-copy-id не сработал."
            fi ;;
        2)
            if ssh_try; then
                mark_ok "Соединение работает."
                return 0
            fi
            ui_err "По-прежнему нет входа."
            return 1 ;;
        0) return 1 ;;
        *) ui_warn "Пропущено."; return 1 ;;
    esac
    return 0
}

add_host() {
    local name addr user port key id
    ensure_mgr_dir || return 1
    if ! host_default_pub >/dev/null 2>&1; then
        ui_err "Локального SSH-ключа нет."
        ui_info "Создайте его: «Настройки» → «SSH-ключи» → «Создать ключ», затем добавьте хост снова."
        return 1
    fi
    printf '%s' "${CYAN}Имя хоста (латиницей, станет папкой снапшота): ${NC}"
    read_line name
    [[ -z "$name" ]] && { ui_warn "Пусто."; return 1; }
    id=$(host_slug "$name")
    if [[ -d "$HOSTS_DIR/$id" ]]; then
        ui_err "Хост с таким именем уже есть."
        return 1
    fi
    printf '%s' "${CYAN}Адрес (IP или имя): ${NC}"
    read_line addr
    if [[ -z "$addr" ]]; then
        ui_warn "Без адреса нельзя: для этого сервера есть отдельный пункт «Этот сервер»."
        return 1
    fi
    user="root"; port="22"; key=""
    printf '%s' "${CYAN}Пользователь для входа [root]: ${NC}"
    read_line user
    [[ -z "$user" ]] && user="root"
    printf '%s' "${CYAN}Порт SSH [22]: ${NC}"
    read_line port
    [[ -z "$port" ]] && port="22"
    [[ "$port" =~ ^[0-9]+$ ]] || { ui_err "Порт должен быть числом."; return 1; }
    printf '%s' "${CYAN}Ключ (пусто — ключ по умолчанию из раздела SSH): ${NC}"
    read_line key
    HOST_ID="$id"; HOST_NAME="$name"; HOST_ADDR="$addr"
    HOST_USER="$user"; HOST_PORT="$port"; HOST_KEY="$key"
    if ! host_connect_setup "$id"; then
        ui_warn "Хост «$name» не добавлен."
        return 1
    fi
    host_info_set "$id" name "$name" || return 1
    host_info_set "$id" addr "$addr"
    host_info_set "$id" user "$user"
    host_info_set "$id" port "$port"
    host_info_set "$id" key "$key"
    host_folders_load "$id"; host_folders_save "$id"
    host_excl_load "$id"; host_excl_save "$id"
    ui_ok "Хост «$HOST_NAME» добавлен."
    ui_info "Папки — «Управление хостами» → «Редактировать хост» → «Добавить папки»."
}

delete_host() {
    local id n
    host_pick "Номер хоста для удаления" || return 1
    id="$HOST_PICK_ID"
    if [[ "$id" == "$LOCAL_HOST_ID" ]]; then
        ui_err "«Этот сервер» удалить нельзя."
        return 1
    fi
    host_load "$id"
    n=$(host_folder_count "$id")
    confirm "Удалить хост «$HOST_NAME» вместе с $n папками и исключениями?" || return 0
    rm -rf "${HOSTS_DIR:?}/$id" || { ui_err "Не удалось удалить."; return 1; }
    ui_ok "Удалён."
}

host_login_edit() {
    local v
    host_load "$HOST_ID"
    printf '%s' "${CYAN}Адрес [${HOST_ADDR:-локальный}] (пусто — оставить, «-» — очистить): ${NC}"
    read_line v
    if [[ "$v" == "-" ]]; then HOST_ADDR=""; elif [[ -n "$v" ]]; then HOST_ADDR="$v"; fi
    printf '%s' "${CYAN}Пользователь [${HOST_USER}]: ${NC}"
    read_line v
    [[ -n "$v" ]] && HOST_USER="$v"
    printf '%s' "${CYAN}Порт [${HOST_PORT}]: ${NC}"
    read_line v
    if [[ -n "$v" ]]; then
        [[ "$v" =~ ^[0-9]+$ ]] || { ui_err "Порт должен быть числом."; return 1; }
        HOST_PORT="$v"
    fi
    printf '%s' "${CYAN}Ключ [${HOST_KEY:-по умолчанию}] (пусто — оставить, «-» — очистить): ${NC}"
    read_line v
    if [[ "$v" == "-" ]]; then HOST_KEY=""; elif [[ -n "$v" ]]; then HOST_KEY="$v"; fi
    host_info_set "$HOST_ID" addr "$HOST_ADDR"
    host_info_set "$HOST_ID" user "$HOST_USER"
    host_info_set "$HOST_ID" port "$HOST_PORT"
    host_info_set "$HOST_ID" key "$HOST_KEY"
    ui_ok "Сохранено."
    [[ -n "$HOST_ADDR" ]] && host_connect_setup "$HOST_ID"
}

host_folders_add() {
    local p
    host_folders_load "$HOST_ID"
    while :; do
        printf '%s' "${CYAN}Папка на хосте (пусто — закончить): ${NC}"
        read_line p
        [[ -z "$p" ]] && break
        p=$(normalize_dir "$p")
        if host_folder_listed "$p"; then
            ui_warn "Такая папка уже есть."
            continue
        fi
        if host_path_exists "$p"; then mark_ok "Папка доступна."; else mark_warn "Папка не видна — добавлю, но бэкап может упасть."; fi
        if confirm "Добавить $p?"; then
            HOST_FOLDERS+=("$p")
            host_folders_save "$HOST_ID"
            ui_ok "Добавлено."
        fi
    done
}

host_folders_delete() {
    local n i total
    host_folders_load "$HOST_ID"
    total=${#HOST_FOLDERS[@]}
    if (( total == 0 )); then ui_warn "Папок нет."; return 0; fi
    for ((i = 0; i < total; i++)); do
        printf ' %s%2d)%s %s\n' "$GREEN" "$((i + 1))" "$NC" "${HOST_FOLDERS[$i]}"
    done
    printf '%s' "${CYAN}Номер папки для удаления (пусто — отмена): ${NC}"
    read_line n
    [[ -z "$n" ]] && return 0
    if ! [[ "$n" =~ ^[0-9]+$ ]] || (( 10#$n < 1 || 10#$n > total )); then
        ui_err "Нет такого номера."; return 1
    fi
    confirm "Удалить ${HOST_FOLDERS[$((10#$n - 1))]}?" || return 0
    unset 'HOST_FOLDERS[n-1]'
    HOST_FOLDERS=("${HOST_FOLDERS[@]}")
    host_folders_save "$HOST_ID"
    ui_ok "Удалено."
}

host_edit_menu() {
    local id="$1" c local_host=0
    [[ "$id" == "$LOCAL_HOST_ID" ]] && local_host=1
    while :; do
        host_load "$id"
        host_folders_load "$id"
        host_excl_load "$id"
        ui_title "Хост — $HOST_NAME"
        if (( local_host )); then
            ui_kv "Тип" "этот сервер (локальный)"
        else
            ui_kv "Адрес" "$HOST_ADDR"
            ui_kv "Пользователь" "$HOST_USER"
            ui_kv "Порт" "$HOST_PORT"
            ui_kv "Ключ" "${HOST_KEY:-по умолчанию}"
        fi
        ui_kv "Папок" "${#HOST_FOLDERS[@]}"
        ui_kv "Исключений" "${#HOST_EXCL[@]}"
        echo
        if (( local_host )); then
            ui_item 1 "Добавить папки"
            ui_item 2 "Удалить папки"
            ui_item 3 "Управление исключениями"
        else
            ui_item 1 "Изменить данные для входа"
            ui_item 2 "Добавить папки"
            ui_item 3 "Удалить папки"
            ui_item 4 "Управление исключениями"
        fi
        echo
        ui_item 0 "Назад"
        if (( local_host )); then ui_ask 3; else ui_ask 4; fi
        read_line c
        if (( local_host )); then
            case "$c" in
                1) ui_title "Этот сервер — добавить папки"; host_folders_add; ui_pause ;;
                2) ui_title "Этот сервер — удалить папки"; host_folders_delete; ui_pause ;;
                3) EXCL_CTX="host"; EXCL_HOST_ID="$id"; exclude_menu; EXCL_CTX="global"; ui_pause ;;
                0) return 0 ;;
                *) ui_warn "Нет такого пункта."; sleep 1 ;;
            esac
        else
            case "$c" in
                1) ui_title "Хост $HOST_NAME — данные для входа"; host_login_edit; ui_pause ;;
                2) ui_title "Хост $HOST_NAME — добавить папки"; host_folders_add; ui_pause ;;
                3) ui_title "Хост $HOST_NAME — удалить папки"; host_folders_delete; ui_pause ;;
                4) EXCL_CTX="host"; EXCL_HOST_ID="$id"; exclude_menu; EXCL_CTX="global"; ui_pause ;;
                0) return 0 ;;
                *) ui_warn "Нет такого пункта."; sleep 1 ;;
            esac
        fi
    done
}

manage_hosts_menu() {
    local c
    while :; do
        ui_title "Источники — управление хостами"
        ui_kv "Хостов" "$(host_count)"
        echo
        ui_item 1 "Этот сервер"
        ui_item 2 "Добавить хост"
        ui_item 3 "Редактировать хост"
        ui_item 4 "Удалить хост"
        echo
        ui_item 0 "Назад"
        ui_ask 4
        read_line c
        case "$c" in
            1) host_edit_menu "$LOCAL_HOST_ID" ;;
            2) ui_title "Хосты — добавление"; add_host; ui_pause ;;
            3) if host_pick "Номер хоста"; then host_edit_menu "$HOST_PICK_ID"; fi ;;
            4) ui_title "Хосты — удаление"; delete_host; ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

menu_sources() {
    local c
    hosts_migrate
    local_host_ensure
    while :; do
        ui_title "Источники"
        ui_kv "Хостов" "$(host_count)"
        ui_kv "Папок" "$(total_folders)"
        echo
        ui_item 1 "Список хостов"
        ui_item 2 "Управление хостами"
        echo
        ui_item 0 "Назад"
        ui_ask 2
        read_line c
        case "$c" in
            1) ui_title "Источники — список хостов"; hosts_tree; ui_pause ;;
            2) manage_hosts_menu ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}


host_id_by_addr() {
    local a="$1" id
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        host_load "$id"
        [[ -n "$HOST_ADDR" && "$HOST_ADDR" == "$a" ]] && { printf '%s' "$id"; return 0; }
    done < <(host_ids)
    return 1
}

# Считать настройки из готового rsnapshot.conf и влить в редактируемую конфигурацию.
conf_import() {
    local file="$1" raw line key rest
    local root="" logfile="" bw="" sshargs=""
    local id path addr user hm src dst opts ef pat skip p
    local -A ret=()
    local -a backs=() excl=() manual=() f=()
    local i nback=0 add_hosts=0 add_folders=0 add_excl=0 merge_excl=0 nman=0

    [[ -f "$file" ]] || { ui_err "Файл не найден: $file"; return 1; }

    while IFS= read -r raw || [[ -n "$raw" ]]; do
        line="${raw#"${raw%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" == *$'\t'* ]]; then
            key="${line%%$'\t'*}"
            rest="${line#*$'\t'}"
        else
            key="${line%%[[:space:]]*}"
            rest="${line#"$key"}"
            rest="${rest#"${rest%%[![:space:]]*}"}"
        fi
        case "$key" in
            backup) backs+=("$line"); nback=$((nback + 1)) ;;
            backup_script) manual+=("$line") ;;
            retain)
                read -r -a f <<< "$rest"
                (( ${#f[@]} >= 2 )) && ret["${f[0]}"]="${f[1]}" ;;
            exclude) excl+=("$rest") ;;
            snapshot_root) root="$rest" ;;
            logfile) logfile="$rest" ;;
            ssh_args) sshargs="$rest" ;;
            rsync_long_args)
                [[ "$rest" =~ --bwlimit=([0-9]+) ]] && bw="${BASH_REMATCH[1]}" ;;
            include|include_conf|include_file|exclude_file) manual+=("$line") ;;
            config_version|cmd_cp|cmd_rm|cmd_rsync|cmd_ssh|cmd_logger|cmd_du|link_dest|sync_first|verbose|loglevel|lockfile|interval) ;;
            *) manual+=("$line") ;;
        esac
    done < "$file"

    ui_title "Считывание настроек из конфига"
    ui_kv "Файл" "$file"
    ui_kv "Корень снапшотов" "${root:-не задан}"
    ui_kv "Файл журнала" "${logfile:-не задан}"
    if [[ -n "$bw" ]]; then ui_kv "Ограничение скорости" "$bw КБ/с"; else ui_kv "Ограничение скорости" "не задано"; fi
    ui_kv "Заданий" "$nback"

    if (( ${#ret[@]} )); then
        echo
        ui_info "Уровни хранения"
        for p in "${LEVELS[@]}"; do
            [[ -n "${ret[$p]:-}" ]] || continue
            printf ' %s%-8s%s копий: %s%s%s\n' "$YELLOW" "$p" "$NC" "$YELLOW" "${ret[$p]}" "$NC"
        done
    fi

    echo
    ui_info "Задания"
    if (( nback == 0 )); then
        ui_warn "Заданий нет."
    else
        nback=0
        for i in "${backs[@]}"; do
            nback=$((nback + 1))
            IFS=$'\t' read -r -a f <<< "$i"
            (( ${#f[@]} < 2 )) && read -r -a f <<< "$i"
            printf ' %s%d)%s %s → %s\n' "$YELLOW" "$nback" "$NC" "${f[1]:-?}" "${f[2]:-?}"
        done
    fi
    if (( ${#excl[@]} )); then
        echo
        ui_info "Глобальные исключения: ${excl[*]}"
    fi
    if (( ${#manual[@]} )); then
        echo
        ui_warn "Не поддерживается менеджером, будет сохранено в manual.conf как есть — строк: ${#manual[@]}"
    fi

    echo
    confirm "Внести прочитанное в текущую конфигурацию?" || return 0
    ensure_mgr_dir || return 1

    if [[ -n "$root" ]]; then
        settings_set snapshot_root "$(normalize_dir "$root")"
    fi
    [[ -n "$logfile" ]] && settings_set logfile "$logfile"
    [[ -n "$bw" ]] && settings_set bwlimit "$bw"
    [[ -n "$sshargs" ]] && settings_set ssh_args "$sshargs"

    for p in "${!ret[@]}"; do
        if [[ " ${LEVELS[*]} " == *" $p "* ]]; then
            settings_set "retain_$p" "${ret[$p]}"
        else
            conf_manual_add "$(printf 'retain\t%s\t%s' "$p" "${ret[$p]}")"
            nman=$((nman + 1))
        fi
    done

    if (( ${#excl[@]} )); then
        p=$(settings_get exclude_patterns "")
        for pat in "${excl[@]}"; do
            [[ -z "$pat" ]] && continue
            [[ ";$p;" == *";$pat;"* ]] && continue
            [[ -n "$p" ]] && p+=";"
            p+="$pat"
            merge_excl=$((merge_excl + 1))
        done
        settings_set exclude_patterns "$p"
    fi

    for i in "${backs[@]}"; do
        IFS=$'\t' read -r -a f <<< "$i"
        (( ${#f[@]} < 2 )) && read -r -a f <<< "$i"
        src="${f[1]:-}"; dst="${f[2]:-}"; opts="${f[3]:-}"
        [[ -z "$src" ]] && continue
        path="$src"
        if [[ "$src" =~ ^([^:/]+):(/.*)$ ]]; then
            hm="${BASH_REMATCH[1]}"; path="${BASH_REMATCH[2]}"
            user="root"; addr="$hm"
            if [[ "$hm" == *@* ]]; then user="${hm%@*}"; addr="${hm#*@}"; fi
            id=$(host_id_by_addr "$addr" || true)
            if [[ -z "$id" ]]; then
                id=$(host_slug "$addr"); add_hosts=$((add_hosts + 1))
                host_info_set "$id" name "$addr"
            fi
            host_info_set "$id" addr "$addr"
            host_info_set "$id" user "$user"
            host_info_set "$id" port 22
            host_info_set "$id" key ""
            if [[ "$opts" =~ -p[[:space:]]+([0-9]+) ]]; then
                host_info_set "$id" port "${BASH_REMATCH[1]}"
            fi
            if [[ "$opts" =~ -i[[:space:]]+([^[:space:],]+) ]]; then
                host_info_set "$id" key "${BASH_REMATCH[1]}"
            fi
        else
            local_host_ensure
            id="$LOCAL_HOST_ID"
        fi
        host_folders_load "$id"
        if ! host_folder_listed "$path"; then
            HOST_FOLDERS+=("$path")
            host_folders_save "$id"
            add_folders=$((add_folders + 1))
        fi
        if [[ "$opts" =~ --exclude-from=([^,[:space:]]+) ]]; then
            ef="${BASH_REMATCH[1]}"
            if [[ -r "$ef" ]]; then
                host_excl_load "$id"
                while IFS= read -r pat; do
                    [[ -z "$pat" ]] && continue
                    skip=0
                    for p in "${HOST_EXCL[@]}"; do
                        [[ "$p" == "$pat" ]] && { skip=1; break; }
                    done
                    if (( ! skip )); then
                        HOST_EXCL+=("$pat")
                        add_excl=$((add_excl + 1))
                    fi
                done < "$ef"
                host_excl_save "$id"
            fi
        fi
    done

    for i in "${manual[@]}"; do
        conf_manual_add "$i"
        nman=$((nman + 1))
    done

    ui_ok "Внесено: хостов новых — $add_hosts, папок — $add_folders, исключений — $add_excl,$merge_excl глобальных, ручных строк — $nman."
    ui_info "Чтобы применить к rsnapshot: «Сгенерировать rsnapshot.conf»."
}

conf_history_show() {
    ui_title "История конфигурации"
    if [[ ! -s "$HISTORY_INDEX" ]]; then
        ui_warn "История пуста."
        return 0
    fi
    printf ' %s%-19s %-9s %-22s%s\n' "$CYAN" "Время" "Хеш" "Причина" "$NC"
    awk -F'\t' '{printf " %-19s %-9s %-22s\n", $1, substr($2,1,8), $3}' "$HISTORY_INDEX" | tail -30
    echo
    ui_info "Файлы: $HISTORY_DIR"
    ui_info "Данные последней генерации: $LAST_CONF_INFO"
}

conf_menu() {
    local c path
    while :; do
        ui_title "Работа с конфигурацией"
        ui_item 1 "Разобрать имеющийся конфиг"
        ui_item 2 "Считать настройки из конфига"
        ui_item 3 "История конфигурации"
        echo
        ui_item 0 "Назад"
        echo
        ui_ask 3
        read_line c
        case "$c" in
            1)
                ui_title "Сервис — разбор конфигурации"
                printf '%s' "${CYAN}Путь к файлу [$RSN_CONF]: ${NC}"
                read_line path
                [[ -z "$path" ]] && path="$RSN_CONF"
                path="${path/#\~/$HOME}"
                conf_parse "$path"
                if [[ -f "$path" ]] && confirm "Внести эти настройки в текущую конфигурацию?"; then
                    LOG_SUPPRESS=1 conf_import "$path"
                    log_change "импорт настроек из $path"
                fi
                ui_pause ;;
            2)
                ui_title "Сервис — считать настройки"
                printf '%s' "${CYAN}Путь к файлу [$RSN_CONF]: ${NC}"
                read_line path
                [[ -z "$path" ]] && path="$RSN_CONF"
                path="${path/#\~/$HOME}"
                LOG_SUPPRESS=1 conf_import "$path"
                log_change "импорт настроек из $path"
                ui_pause ;;
            3) conf_history_show; ui_pause ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор." ;;
        esac
    done
}

service_menu() {
    local c
    while :; do
        ui_title "Сервис"
        ui_item 1 "Запустить бэкап"
        ui_item 2 "Восстановление"
        ui_item 3 "Работа с конфигурацией"
        echo
        ui_item 0 "Назад"
        echo
        ui_ask 3
        read_line c
        case "$c" in
            1) run_backup; ui_pause ;;
            2) do_restore; ui_pause ;;
            3) conf_menu ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор." ;;
        esac
    done
}

about_menu() {
    ui_title "О скрипте — как он работает"
    cat <<'EOF'
НАЗНАЧЕНИЕ
  Надстройка над rsnapshot: описываете, что и с каких хостов копировать,
  скрипт сам собирает /etc/rsnapshot.conf, ставит расписание и следит
  за запусками. Руками конфиг править не нужно.

КАК РАБОТАЕТ
  1. Настройки менеджера лежат отдельно от rsnapshot — в
     /etc/rsnapshot-manager/ (хосты, папки, исключения, расписание).
  2. Пункт «Сгенерировать rsnapshot.conf» собирает из них рабочий
     /etc/rsnapshot.conf: только табы, прежняя версия — в history/.
  3. Расписание пишется в /etc/cron.d/rsnapshot и запускает уровни
     alpha (частый), beta (день), gamma (неделя), delta (месяц).
  4. Каждый запуск создаёт каталог <хранилище>/<уровень>.<номер>/<хост>/…
     Старшие уровни копируются из младших жёсткими ссылками, поэтому
     место расходуется только на изменения.
  5. Старые поколения удаляются по заданной глубине хранения.

ЧТО СОЗДАЁТ
  /etc/rsnapshot-manager/        настройки менеджера, история конфигов
  /etc/rsnapshot.conf            рабочий конфиг rsnapshot
  /etc/cron.d/rsnapshot          расписание (с маркером скрипта)
  <snapshot_root>/alpha.0/…      сами копии по уровням и хостам
  /var/log/rsnapshot.log         журнал запусков rsnapshot
  /var/log/rsnapshot-manager/     журналы менеджера:
     changes.log                 что и когда менялось в настройках
     mail.log                    отправка писем

ПЕРВИЧНАЯ НАСТРОЙКА
  1) «Установка/состояние» — поставить rsnapshot и rsync.
  2) «Настройки» — папка хранилища, глубина, файл журнала.
  3) «Настройки» → «Источники» — добавить этот сервер и хосты с папками.
  4) «Настройки» → «Расписание» — когда запускать каждый уровень.
  5) «Сгенерировать rsnapshot.conf» — записать конфиг.
  6) «Сервис» → «Запустить бэкап» — первый прогон вручную.
  7) Проверить «Диагностика» и «Сервис» → «Восстановление».

ЕСЛИ НЕ РАБОТАЕТ
  • Бэкап не стартует — «Диагностика»: каталог журнала должен
    существовать (сам файл создаётся), хранилище — быть записываемым.
  • configtest ругается — «Сервис» → «Работа с конфигурацией» →
    «Разобрать имеющийся конфиг» покажет, что не так.
  • «Конфиг изменён вручную» — там же «Считать настройки из конфига»,
    ручные строки переносятся в manual.conf.
  • Хост недоступен — «Настройки» → «SSH-ключи», проверить вход.
  • Письма не уходят — журнал /var/log/rsnapshot-manager/mail.log.
  • Что менялось и когда — /var/log/rsnapshot-manager/changes.log.

ПОДРОБНОЕ ОПИСАНИЕ — README-rsnapshot.md в репозитории проекта.
EOF
    echo
    ui_pause
}

main_menu() {
    local c
    while :; do
        ui_title "Менеджер rsnapshot"
        printf ' %sВерсия %s%s\n' "$CYAN" "$SCRIPT_VERSION" "$NC"
        service_state_line
        echo
        ui_item 1 "О скрипте — как он работает"
        ui_item 2 "Установка / состояние"
        ui_item 3 "Настройки"
        ui_item 4 "Диагностика"
        ui_item 5 "Сгенерировать rsnapshot.conf"
        ui_item 6 "Обслуживание резервных копий"
        ui_item 7 "Сервис"
        echo
        ui_item 0 "Выход"
        echo
        ui_ask 7
        read_line c
        case "$c" in
            1) about_menu ;;
            2)
                ui_title "Менеджер rsnapshot — установка и состояние"
                pkg_state
                echo
                if [[ -n "$(rsnapshot_bin)" ]]; then
                    if confirm "Переустановить/обновить rsnapshot?"; then
                        install_rsnapshot
                        echo
                        pkg_state
                    fi
                else
                    if confirm "Установить rsnapshot и зависимости?"; then
                        install_rsnapshot
                        echo
                        pkg_state
                    fi
                fi
                ensure_mgr_dir
                echo
                ui_info "Прочее состояние"
                show_status --no-pkg
                ui_pause ;;
            3) edit_settings ;;
            4) ui_title "Менеджер rsnapshot — диагностика"; diagnostics; ui_pause ;;
            5) ui_title "Менеджер rsnapshot — генерация конфигурации"; generate_conf; ui_pause ;;
            6) maintenance_menu ;;
            7) service_menu ;;
            0) ui_info "Выход."; exit 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# Блокировка от параллельного запуска: второй экземпляр не должен менять
# конфиги и запускать бэкап одновременно с первым.
if [[ "${RSN_NO_LOCK:-0}" != "1" ]]; then
    ensure_mgr_dir || { ui_err "Не удалось создать $MGR_DIR"; exit 1; }
    exec 9>"$LOCK_FILE" || exit 1
    if ! flock -n 9; then
        ui_err "Уже выполняется другой экземпляр rsnapshot.sh."
        exit 1
    fi
fi

require_root || exit 1
conf_startup_check
main_menu
