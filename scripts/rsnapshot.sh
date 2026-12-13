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
#   - уведомляет об ошибках в Telegram или почтой;
#   - выполняет pre/post-хуки (дампы БД и т. п.);
#   - показывает состояние, диагностику, размеры снапшотов, хвост лога;
#   - делает бэкап и восстановление собственной конфигурации менеджера.
#
# Настройки менеджера: /etc/rsnapshot-manager/
#   settings.conf  — параметры (snapshot_root, retain, logfile, ssh_args, ...)
#   sources.list   — строки «источник<TAB>назначение»
#   hooks.conf     — строки «pre:команда» и «post:команда»
#   state.conf     — последний запуск и его результат
#   telegram.conf  — token= и chat= (права 600)
#   mail.conf      — адрес получателя (права 600)
#
# Требования: bash 4.0+, rsnapshot, rsync, openssh-client, curl (для Telegram).
# Автор: Urdin-at <urdin@yandex.ru>
# Версия: 1.0
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

SCRIPT_VERSION="1.0"
MGR_DIR="${RSN_MGR_DIR:-/etc/rsnapshot-manager}"
SETTINGS_FILE="$MGR_DIR/settings.conf"
SOURCES_FILE="$MGR_DIR/sources.list"
HOOKS_FILE="$MGR_DIR/hooks.conf"
STATE_FILE="$MGR_DIR/state.conf"
TG_FILE="$MGR_DIR/telegram.conf"
MAIL_FILE="$MGR_DIR/mail.conf"
LOCK_FILE="$MGR_DIR/.lock"
RSN_CONF="${RSN_CONF:-/etc/rsnapshot.conf}"
CRON_FILE="${RSN_CRON:-/etc/cron.d/rsnapshot}"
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

# ─────────────── Служебные файлы ───────────────

ensure_mgr_dir() {
    [[ -d "$MGR_DIR" ]] || mkdir -p "$MGR_DIR" || return 1
    chmod 700 "$MGR_DIR" 2>/dev/null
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

src_is_remote() {
    [[ "$1" =~ ^[^:]+@[^:]+: ]]
}

# Проверка источника: локальный путь или SSH-доступ к каталогу.
source_check() {
    local src="$1" host path
    if src_is_remote "$src"; then
        host="${src%%:*}"
        path="${src#*:}"
        ssh -n -o BatchMode=yes -o ConnectTimeout=8 "$host" "test -e '$path'" 2>/dev/null
        return
    fi
    [[ -e "$src" ]]
}

# ─────────────── Источники ───────────────

sources_count() {
    [[ -f "$SOURCES_FILE" ]] || { echo 0; return; }
    grep -cve '^[[:space:]]*$' "$SOURCES_FILE" 2>/dev/null || echo 0
}

list_sources() {
    local i=1 src dst
    if [[ ! -s "$SOURCES_FILE" ]]; then
        ui_warn "Источники не заданы."
        return 0
    fi
    while IFS=$'\t' read -r src dst; do
        [[ -z "$src" ]] && continue
        printf ' %s%2d)%s %s → %s\n' "$GREEN" "$i" "$NC" "$src" "$dst"
        i=$((i + 1))
    done < "$SOURCES_FILE"
    return 0
}

add_source() {
    local src dst
    ensure_mgr_dir || return 1
    touch "$SOURCES_FILE" || return 1

    printf '%s' "${CYAN}Источник (путь или user@host:/path/): ${NC}"
    read_line src
    [[ -z "$src" ]] && { ui_warn "Пусто."; return 1; }

    printf '%s' "${CYAN}Назначение внутри снапшота (алиас, например localhost/): ${NC}"
    read_line dst
    [[ -z "$dst" ]] && { ui_warn "Пусто."; return 1; }
    dst=$(normalize_dir "$dst")

    if grep -qF "$src"$'\t' "$SOURCES_FILE" 2>/dev/null; then
        ui_warn "Такой источник уже есть."
        return 1
    fi

    ui_info "Проверка источника..."
    if source_check "$src"; then
        mark_ok "Источник доступен."
    else
        mark_warn "Источник недоступен — добавлю, но бэкап может упасть."
    fi

    confirm "Добавить источник?" || return 0
    printf '%s\t%s\n' "$src" "$dst" >> "$SOURCES_FILE"
    ui_ok "Добавлено."
    return 0
}

# Выбор источника по номеру. Результат — в SOURCE_PICK_N (не через stdout,
# иначе в него попадает весь вывод списка).
source_pick() {
    local prompt="$1" n total
    SOURCE_PICK_N=""
    list_sources
    total=$(sources_count)
    (( total > 0 )) || return 1
    printf '%s' "${CYAN}${prompt} (0 — отмена): ${NC}"
    read_line n
    [[ "$n" == "0" || -z "$n" ]] && return 1
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= total )) || { ui_err "Нет такого номера."; return 1; }
    SOURCE_PICK_N="$n"
    return 0
}

edit_source() {
    local n cur_src cur_dst src dst tmp
    source_pick "Номер для изменения" || return 1
    n="$SOURCE_PICK_N"
    cur_src=$(sed -n "${n}p" "$SOURCES_FILE" | cut -f1)
    cur_dst=$(sed -n "${n}p" "$SOURCES_FILE" | cut -f2)

    printf '%s' "${CYAN}Источник [${cur_src}]: ${NC}"
    read_line src
    [[ -z "$src" ]] && src="$cur_src"
    printf '%s' "${CYAN}Назначение [${cur_dst}]: ${NC}"
    read_line dst
    [[ -z "$dst" ]] && dst="$cur_dst"
    dst=$(normalize_dir "$dst")

    confirm "Сохранить изменения?" || return 0
    backup_file "$SOURCES_FILE"
    tmp=$(mktemp) || return 1
    awk -F'\t' -v n="$n" -v s="$src" -v d="$dst" 'NR==n{printf "%s\t%s\n", s, d; next} {print}' "$SOURCES_FILE" > "$tmp"
    mv "$tmp" "$SOURCES_FILE"
    ui_ok "Изменено."
    return 0
}

delete_source() {
    local n tmp
    source_pick "Номер для удаления" || return 1
    n="$SOURCE_PICK_N"
    confirm "Удалить источник #$n?" || return 0
    backup_file "$SOURCES_FILE"
    tmp=$(mktemp) || return 1
    awk -v n="$n" 'NR!=n' "$SOURCES_FILE" > "$tmp"
    mv "$tmp" "$SOURCES_FILE"
    ui_ok "Удалено."
    return 0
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
        ui_item 4 "Проверить вход на всех удалённых источниках"
        ui_item 0 "Назад"
        ui_ask 4
        read_line c
        case "$c" in
            1) ensure_key; ui_pause ;;
            2) copy_key; ui_pause ;;
            3)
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
                if [[ ! -s "$SOURCES_FILE" ]]; then
                    ui_warn "Источников нет."
                else
                    while IFS=$'\t' read -r src _; do
                        [[ -z "$src" ]] && continue
                        if ! src_is_remote "$src"; then
                            mark_ok "$src — локальный"
                        elif source_check "$src"; then
                            mark_ok "$src — вход и путь доступны"
                        else
                            mark_bad "$src — нет доступа"
                        fi
                    done < "$SOURCES_FILE"
                fi
                ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Настройки ───────────────

show_settings() {
    ui_kv "snapshot_root" "$(settings_get snapshot_root /var/backups/rsnapshot/)"
    ui_kv "retain" "alpha=$(settings_get retain_alpha 6) beta=$(settings_get retain_beta 7) gamma=$(settings_get retain_gamma 4) delta=$(settings_get retain_delta 3)"
    ui_kv "logfile" "$(settings_get logfile /var/log/rsnapshot.log)"
    ui_kv "ssh_args" "$(settings_get ssh_args '-p 22')"
    ui_kv "bwlimit" "$(settings_get bwlimit '' | sed 's/^$/—/')"
    ui_kv "исключения" "$(settings_get exclude_patterns '' | sed 's/^$/—/')"
    ui_kv "уведомления" "$(settings_get notify_channel none)"
    ui_kv "тип ключа" "$(settings_get ssh_key_type ed25519)"
    ui_kv "cron" "alpha: $(settings_get cron_alpha '0 */4 * * *'); beta: $(settings_get cron_beta '30 3 * * *'); gamma: $(settings_get cron_gamma '0 4 * * 0'); delta: $(settings_get cron_delta '0 5 1 * *')"
}

edit_settings() {
    local c v
    while :; do
        ui_title "Менеджер rsnapshot — настройки"
        show_settings
        echo
        ui_item 1 "Изменить snapshot_root"
        ui_item 2 "Изменить retain"
        ui_item 3 "Изменить logfile"
        ui_item 4 "Изменить ssh_args"
        ui_item 5 "Изменить bwlimit"
        ui_item 6 "Изменить исключения"
        ui_item 7 "Изменить расписание cron"
        ui_item 0 "Назад"
        ui_ask 7
        read_line c
        case "$c" in
            1)
                printf '%s' "${CYAN}snapshot_root [$(settings_get snapshot_root /var/backups/rsnapshot/)]: ${NC}"
                read_line v
                [[ -n "$v" ]] || { ui_warn "Без изменений."; ui_pause; continue; }
                settings_set snapshot_root "$(normalize_dir "$v")"
                ui_ok "Сохранено."; ui_pause ;;
            2)
                local lvl key cur
                for lvl in "${LEVELS[@]}"; do
                    key="retain_$lvl"; cur=$(settings_get "$key" "$(retain_default "$lvl")")
                    printf '%s' "${CYAN}retain $lvl [${cur}]: ${NC}"
                    read_line v
                    [[ -n "$v" ]] || continue
                    if [[ "$v" =~ ^[0-9]+$ ]]; then settings_set "$key" "$v"; else ui_warn "$lvl: не число, пропущено."; fi
                done
                ui_ok "Сохранено."; ui_pause ;;
            3)
                printf '%s' "${CYAN}logfile [$(settings_get logfile /var/log/rsnapshot.log)]: ${NC}"
                read_line v
                [[ -n "$v" ]] && { settings_set logfile "$v"; ui_ok "Сохранено."; }
                ui_pause ;;
            4)
                printf '%s' "${CYAN}ssh_args [$(settings_get ssh_args '-p 22')]: ${NC}"
                read_line v
                if [[ -n "$v" ]]; then
                    settings_set ssh_args "$v"; ui_ok "Сохранено."
                fi
                ui_pause ;;
            5)
                printf '%s' "${CYAN}bwlimit, КБ/с (пусто — без лимита) [$(settings_get bwlimit '')]: ${NC}"
                read_line v
                if [[ -z "$v" || "$v" =~ ^[0-9]+$ ]]; then
                    settings_set bwlimit "$v"; ui_ok "Сохранено."
                else
                    ui_err "Нужно число."
                fi
                ui_pause ;;
            6)
                printf '%s' "${CYAN}Шаблоны через ; (например /proc/*;/sys/*;*.tmp) [$(settings_get exclude_patterns '')]: ${NC}"
                read_line v
                settings_set exclude_patterns "$v"; ui_ok "Сохранено."; ui_pause ;;
            7)
                local lvl key cur
                for lvl in "${LEVELS[@]}"; do
                    key="cron_$lvl"; cur=$(settings_get "$key" "$(cron_default "$lvl")")
                    printf '%s' "${CYAN}cron $lvl [${cur}]: ${NC}"
                    read_line v
                    [[ -n "$v" ]] && settings_set "$key" "$v"
                done
                ui_ok "Сохранено."; ui_pause ;;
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

generate_conf() {
    local root bwlimit excl tmp diff_out src dst
    root=$(normalize_dir "$(settings_get snapshot_root /var/backups/rsnapshot/)")
    bwlimit=$(settings_get bwlimit "")
    excl=$(settings_get exclude_patterns "")
    tmp=$(mktemp) || return 1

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
        if [[ -s "$SOURCES_FILE" ]]; then
            while IFS=$'\t' read -r src dst; do
                [[ -z "$src" ]] && continue
                printf 'backup\t%s\t%s\n' "$src" "$dst"
            done < "$SOURCES_FILE"
        else
            printf '# источники не заданы\n'
        fi
    } > "$tmp"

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
    backup_file "$RSN_CONF" >/dev/null
    mkdir -p "$(dirname "$RSN_CONF")" 2>/dev/null
    mv "$tmp" "$RSN_CONF" || { ui_err "Не удалось записать $RSN_CONF"; return 1; }
    chmod 600 "$RSN_CONF"
    ui_ok "Записано: $RSN_CONF"

    ui_info "configtest:"
    config_test
    return $?
}

# ─────────────── Состояние и диагностика ───────────────

show_status() {
    local bin root last free
    bin=$(rsnapshot_bin)
    if [[ -n "$bin" ]]; then
        mark_ok "rsnapshot: $bin"
        ui_kv "версия" "$("$bin" 2>&1 | head -n1)"
    else
        mark_bad "rsnapshot не установлен"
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
    local root logfile src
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
    ui_info "== Источники =="
    if [[ -s "$SOURCES_FILE" ]]; then
        while IFS=$'\t' read -r src _; do
            [[ -z "$src" ]] && continue
            if source_check "$src"; then mark_ok "$src доступен"; else mark_bad "$src недоступен"; fi
        done < "$SOURCES_FILE"
    else
        mark_warn "источников нет"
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
    [[ -f "$HOOKS_FILE" ]] || return 0
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        [[ "${line%%:*}" != "$phase" ]] && continue
        cmd="${line#*:}"
        [[ -z "$cmd" ]] && continue
        ui_info "Хук [$phase]: $cmd"
        bash -c "$cmd" || ui_warn "Хук завершился с ошибкой."
    done < "$HOOKS_FILE"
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
            [[ -n "$sched" ]] && printf '%s root %s -c %s %s\n' "$sched" "$bin" "$RSN_CONF" "$lvl"
        done
    } > "$tmp"
    backup_file "$CRON_FILE" >/dev/null
    if mv "$tmp" "$CRON_FILE"; then
        chmod 644 "$CRON_FILE"
        ui_ok "Записано: $CRON_FILE"
    else
        ui_err "Не удалось записать $CRON_FILE"
        rm -f "$tmp"
        return 1
    fi
    return 0
}

cron_menu() {
    local c
    while :; do
        ui_title "Менеджер rsnapshot — планировщик"
        cron_show
        echo
        ui_item 1 "Записать задачи по настройкам"
        ui_item 2 "Изменить расписание"
        ui_item 3 "Выключить (удалить задачу)"
        ui_item 0 "Назад"
        ui_ask 3
        read_line c
        case "$c" in
            1) confirm "Записать $CRON_FILE?" && cron_write; ui_pause ;;
            2) edit_settings; ui_pause ;;
            3)
                if [[ -f "$CRON_FILE" ]]; then
                    confirm "Удалить $CRON_FILE?" && rm -f "$CRON_FILE" && ui_ok "Удалено."
                else
                    ui_warn "Нечего удалять."
                fi
                ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Уведомления ───────────────

notify_send() {
    local status="$1" msg="$2" ch token chat to
    ch=$(settings_get notify_channel none)
    case "$ch" in
        telegram)
            [[ -f "$TG_FILE" ]] || return 0
            token=$(awk -F= '$1=="token"{sub(/^[^=]*=/,""); print; exit}' "$TG_FILE")
            chat=$(awk -F= '$1=="chat"{sub(/^[^=]*=/,""); print; exit}' "$TG_FILE")
            [[ -n "$token" && -n "$chat" ]] || return 0
            curl -s -m 10 "https://api.telegram.org/bot${token}/sendMessage" \
                --data-urlencode "chat_id=${chat}" \
                --data-urlencode "text=[$status] $msg" >/dev/null 2>&1 || true
            ;;
        mail)
            [[ -f "$MAIL_FILE" ]] || return 0
            to=$(head -n1 "$MAIL_FILE")
            [[ -n "$to" ]] && command -v mail >/dev/null 2>&1 && \
                printf '[%s] %s\n' "$status" "$msg" | mail -s "rsnapshot: $status" "$to" 2>/dev/null || true
            ;;
    esac
    return 0
}

notify_menu() {
    local c token chat to
    while :; do
        ui_title "Менеджер rsnapshot — уведомления"
        ui_kv "канал" "$(settings_get notify_channel none)"
        [[ -f "$TG_FILE" ]] && mark_ok "telegram.conf есть" || mark_warn "telegram.conf нет"
        [[ -f "$MAIL_FILE" ]] && mark_ok "mail.conf есть" || mark_warn "mail.conf нет"
        echo
        ui_item 1 "Настроить Telegram"
        ui_item 2 "Настроить почту"
        ui_item 3 "Отключить"
        ui_item 4 "Отправить тестовое"
        ui_item 0 "Назад"
        ui_ask 4
        read_line c
        case "$c" in
            1)
                printf '%s' "${CYAN}Токен бота: ${NC}"
                read_line token
                printf '%s' "${CYAN}Chat ID: ${NC}"
                read_line chat
                if [[ -n "$token" && -n "$chat" ]]; then
                    ensure_mgr_dir
                    ( umask 077; printf 'token=%s\nchat=%s\n' "$token" "$chat" > "$TG_FILE" )
                    chmod 600 "$TG_FILE"
                    settings_set notify_channel telegram
                    ui_ok "Сохранено."
                else
                    ui_warn "Пусто — не сохранено."
                fi
                ui_pause ;;
            2)
                printf '%s' "${CYAN}Адрес: ${NC}"
                read_line to
                if [[ -n "$to" ]]; then
                    ensure_mgr_dir
                    ( umask 077; printf '%s\n' "$to" > "$MAIL_FILE" )
                    chmod 600 "$MAIL_FILE"
                    settings_set notify_channel mail
                    ui_ok "Сохранено."
                fi
                ui_pause ;;
            3) settings_set notify_channel none; ui_ok "Отключено."; ui_pause ;;
            4) notify_send TEST "Проверка rsnapshot.sh"; ui_ok "Отправлено."; ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Хуки ───────────────

hooks_menu() {
    local c phase cmd
    while :; do
        ui_title "Менеджер rsnapshot — хуки"
        if [[ -s "$HOOKS_FILE" ]]; then
            sed -n '1,20p' "$HOOKS_FILE"
        else
            ui_warn "Хуков нет."
        fi
        echo
        ui_item 1 "Добавить pre (перед копированием)"
        ui_item 2 "Добавить post (после копирования)"
        ui_item 3 "Очистить"
        ui_item 0 "Назад"
        ui_ask 3
        read_line c
        case "$c" in
            1|2)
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
            3) confirm "Очистить хуки?" && : > "$HOOKS_FILE" && ui_ok "Очищено."; ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

# ─────────────── Обслуживание ───────────────

mgr_backup() {
    local dir="/var/backups/rsnapshot-manager" file
    if [[ "${RSN_MGR_DIR:-}" != "" ]]; then
        dir="$MGR_DIR/backups"
    fi
    mkdir -p "$dir" || return 1
    file="$dir/mgr-$(date +%Y%m%d%H%M%S).tar.gz"
    tar -czf "$file" -C / "${RSN_CONF#/}" "${MGR_DIR#/}" 2>/dev/null || \
        tar -czf "$file" -C / "${MGR_DIR#/}" 2>/dev/null
    [[ -f "$file" ]] && ui_ok "Создан: $file" || { ui_err "Ошибка архива."; return 1; }
    return 0
}

mgr_restore() {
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
    tar -xzf "$f" -C / && ui_ok "Восстановлено." || ui_err "Ошибка распаковки."
    return 0
}

maintenance_menu() {
    local c logfile root lvl size avail
    while :; do
        ui_title "Менеджер rsnapshot — обслуживание"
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
        ui_item 0 "Назад"
        ui_ask 5
        read_line c
        case "$c" in
            1)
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
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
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

menu_sources() {
    local c
    while :; do
        ui_title "Менеджер rsnapshot — источники"
        list_sources
        echo
        ui_item 1 "Добавить"
        ui_item 2 "Изменить"
        ui_item 3 "Удалить"
        ui_item 0 "Назад"
        ui_ask 3
        read_line c
        case "$c" in
            1) add_source; ui_pause ;;
            2) edit_source; ui_pause ;;
            3) delete_source; ui_pause ;;
            0) return 0 ;;
            *) ui_warn "Нет такого пункта."; sleep 1 ;;
        esac
    done
}

main_menu() {
    local c
    while :; do
        ui_title "Менеджер rsnapshot"
        printf ' %sВерсия %s%s\n' "$CYAN" "$SCRIPT_VERSION" "$NC"
        echo
        ui_item 1 "Установка / состояние"
        ui_item 2 "Настройки"
        ui_item 3 "Диагностика"
        ui_item 4 "Источники"
        ui_item 5 "SSH-ключи"
        ui_item 6 "Сгенерировать rsnapshot.conf"
        ui_item 7 "Запустить бэкап"
        ui_item 8 "Восстановление"
        ui_item 9 "Планировщик (cron)"
        ui_item 10 "Уведомления"
        ui_item 11 "Хуки (pre/post)"
        ui_item 12 "Обслуживание"
        ui_item 0 "Выход"
        ui_ask 12
        read_line c
        case "$c" in
            1)
                ui_title "Менеджер rsnapshot — установка и состояние"
                if [[ -n "$(rsnapshot_bin)" ]]; then
                    mark_ok "rsnapshot уже установлен."
                    confirm "Переустановить/обновить?" && install_rsnapshot
                else
                    confirm "Установить rsnapshot и зависимости?" && install_rsnapshot
                fi
                ensure_mgr_dir
                show_status
                ui_pause ;;
            2) edit_settings ;;
            3) ui_title "Менеджер rsnapshot — диагностика"; diagnostics; ui_pause ;;
            4) menu_sources ;;
            5) keys_menu ;;
            6) ui_title "Менеджер rsnapshot — генерация конфигурации"; generate_conf; ui_pause ;;
            7) run_backup; ui_pause ;;
            8) do_restore; ui_pause ;;
            9) cron_menu ;;
            10) notify_menu ;;
            11) hooks_menu ;;
            12) maintenance_menu ;;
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
main_menu
