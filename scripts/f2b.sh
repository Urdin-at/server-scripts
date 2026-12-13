#!/bin/bash
# =============================================================================
# f2b.sh — управление fail2ban.
#
# Что делает:
#   - проверяет наличие и состояние fail2ban;
#   - устанавливает fail2ban подходящим пакетным менеджером (если нет);
#   - работает с фильтрами: стандартные, дополнительные (с веб-сервера), включённые;
#   - перезапускает сервис и показывает статистику по jail'ам.
#
# Настройки:
#   Адрес каталога со скриптами передаёт загрузчик scr.sh (SCR_SERVER_URL).
#   При ручном запуске задайте переменную окружения:
#       SCR_SERVER_URL=https://ваш-домен/scripts ./f2b.sh
#
# Требования: bash, curl; права root; fail2ban (устанавливается по выбору).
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

# ─────────────── Конфигурация ───────────────
WEB_SERVER="${SCR_SERVER_URL:-}"      # адрес каталога скриптов: передаёт scr.sh
EXTRA_FILTER_PATH="/f2b"              # Подпапка с дополнительными фильтрами и индексом
F2B_FILTER_DIR="/etc/fail2ban/filter.d"
F2B_JAIL_DIR="/etc/fail2ban/jail.d"

# Функция для проверки наличия fail2ban
check_fail2ban() {
    command -v fail2ban-server &> /dev/null
}

# Функция проверки и установки curl
check_curl() {
    if ! command -v curl &> /dev/null; then
        ui_warn "curl не установлен. Устанавливаем..."
        local pkg_manager
        pkg_manager=$(detect_package_manager)

        case "$pkg_manager" in
            yum|dnf)
                "$pkg_manager" install -y curl
                ;;
            apt)
                apt update
                apt install -y curl
                ;;
            zypper)
                zypper install -y curl
                ;;
            pacman)
                pacman -Sy --noconfirm curl
                ;;
            *)
                ui_err "Не удалось определить менеджер пакетов. Установите curl вручную."
                return 1
                ;;
        esac

        local rc=$?
        if [[ $rc -eq 0 ]]; then
            ui_ok "curl успешно установлен"
        else
            ui_err "Ошибка при установке curl"
            return 1
        fi
    fi
    return 0
}

# Функция установки fail2ban для разных ОС
install_fail2ban() {
    ui_warn "Начинаем установку fail2ban..."

    local pkg_manager
    pkg_manager=$(detect_package_manager)

    case "$pkg_manager" in
        yum)
            ui_info "Обнаружен CentOS/RHEL. Устанавливаем EPEL и fail2ban..."
            yum install -y epel-release
            yum install -y fail2ban
            ;;
        dnf)
            ui_info "Обнаружен Fedora/RHEL 8+. Устанавливаем EPEL и fail2ban..."
            dnf install -y epel-release
            dnf install -y fail2ban
            ;;
        apt)
            ui_info "Обнаружен Debian/Ubuntu. Устанавливаем fail2ban..."
            apt update
            apt install -y fail2ban
            ;;
        zypper)
            ui_info "Обнаружен openSUSE. Устанавливаем fail2ban..."
            zypper install -y fail2ban
            ;;
        pacman)
            ui_info "Обнаружен Arch Linux. Устанавливаем fail2ban..."
            pacman -Sy --noconfirm fail2ban
            ;;
        *)
            ui_err "Не удалось определить менеджер пакетов. Установите fail2ban вручную."
            return 1
            ;;
    esac

    local rc=$?
    if [[ $rc -eq 0 ]]; then
        ui_ok "fail2ban успешно установлен"

        # Создание файла логов
        touch /var/log/fail2ban.log
        chmod 640 /var/log/fail2ban.log
        ui_ok "Файл логов создан: /var/log/fail2ban.log"

        # Запуск сервиса
        systemctl start fail2ban
        systemctl enable fail2ban
    else
        ui_err "Ошибка при установке fail2ban"
        return 1
    fi
}

# ─────────────── Работа с фильтрами ───────────────
# Индекс дополнительных фильтров (скачивается с веб-сервера)
declare -a XF_NAME=() XF_SHORT=() XF_DETAIL=() XF_LOG=() XF_PORT=()

# Русские описания стандартных фильтров (для остальных — комментарий из .conf)
declare -A FILTER_RU=(
    [3proxy]="Прокси 3proxy: неудачная авторизация"
    [apache-auth]="Apache: ошибки аутентификации"
    [apache-badbots]="Apache: поддельные поисковые боты"
    [apache-botsearch]="Apache: сканирование несуществующих URL"
    [apache-fakegooglebot]="Apache: поддельный Googlebot"
    [apache-modsecurity]="Apache+ModSecurity: срабатывания правил"
    [apache-nohome]="Apache: доступ к домашним каталогам"
    [apache-noscript]="Apache: скрипты на статическом сайте"
    [apache-overflows]="Apache: переполнение запроса"
    [apache-pass]="Apache: вход в защищённую область"
    [apache-shellshock]="Apache: эксплойт Shellshock"
    [assp]="ASSP: спам-письма"
    [asterisk]="Asterisk: неудачная регистрация"
    [bitrix]="Bitrix: подбор пароля"
    [bitwarden]="Bitwarden: неудачный вход"
    [centreon]="Centreon: неудачная авторизация"
    [counter-strike]="Counter-Strike: флуд подключений"
    [courier-auth]="Courier: неудачная аутентификация"
    [courier-smtp]="Courier SMTP: спам и релей"
    [cyrus-imap]="Cyrus IMAP: неудачный вход"
    [dante]="Dante SOCKS: неудачная аутентификация"
    [directadmin]="DirectAdmin: подбор пароля"
    [domino-smtp]="Lotus Domino SMTP: спам"
    [dovecot]="Dovecot: неудачная аутентификация"
    [dropbear]="Dropbear SSH: перебор паролей"
    [drupal-auth]="Drupal: неудачный вход"
    [ejabberd-auth]="ejabberd: неудачная аутентификация"
    [exim]="Exim: отказы SMTP"
    [exim-spam]="Exim: признаки спама"
    [freeswitch]="FreeSWITCH: неудачная регистрация"
    [froxlor-auth]="Froxlor: неудачный вход"
    [gitlab]="GitLab: неудачная аутентификация"
    [grafana]="Grafana: неудачный вход"
    [groupoffice]="Group-Office: неудачный вход"
    [gssftpd]="gssftpd: неудачная аутентификация"
    [guacamole]="Guacamole: неудачный вход"
    [haproxy-http-auth]="HAProxy: ошибки HTTP-аутентификации"
    [horde]="Horde: неудачный вход"
    [kerio]="Kerio: неудачная аутентификация"
    [lighttpd-auth]="lighttpd: ошибки аутентификации"
    [mongodb-auth]="MongoDB: неудачная аутентификация"
    [monit]="Monit: неудачная авторизация"
    [monitorix]="Monitorix: неудачная авторизация"
    [mssql-auth]="MSSQL: неудачная аутентификация"
    [murmur]="Murmur/Mumble: неудачный вход"
    [mysqld-auth]="MySQL: неудачная аутентификация"
    [nagios]="Nagios: неудачная авторизация"
    [named-refused]="BIND: отказы в запросах"
    [nginx-bad-request]="nginx: некорректные запросы"
    [nginx-badbots]="nginx: поддельные поисковые боты"
    [nginx-botsearch]="nginx: сканирование несуществующих URL"
    [nginx-forbidden]="nginx: ответы 403 на запрещённые пути"
    [nginx-http-auth]="nginx: ошибки HTTP-аутентификации"
    [nginx-limit-req]="nginx: превышение лимита запросов"
    [nsd]="NSD: отказы в запросах"
    [openhab]="openHAB: неудачный вход"
    [openwebmail]="OpenWebMail: неудачный вход"
    [oracleims]="Oracle IM&S: неудачная аутентификация"
    [pam-generic]="PAM: неудачная аутентификация"
    [perdition]="Perdition: неудачный вход"
    [php-url-fopen]="PHP: подключение по URL (fopen)"
    [phpmyadmin-syslog]="phpMyAdmin: неудачный вход"
    [portsentry]="PortSentry: обнаружено сканирование"
    [postfix]="Postfix: отказы SMTP"
    [postfixadmin]="PostfixAdmin: неудачный вход"
    [proftpd]="ProFTPD: неудачная аутентификация"
    [proxmox]="Proxmox: неудачный вход"
    [pure-ftpd]="Pure-FTPd: неудачная аутентификация"
    [qmail]="qmail: отказы SMTP"
    [recidive]="Рецидивисты: повторные баны"
    [roundcube]="Roundcube: неудачный вход"
    [roundcube-auth]="Roundcube: неудачная аутентификация"
    [routeros-auth]="RouterOS: неудачный вход"
    [scanlogd]="Scanlogd: сканирование портов"
    [screensharingd]="Screen Sharing: неудачный вход"
    [selinux-ssh]="SELinux: блокировки SSH"
    [sendmail-auth]="Sendmail: неудачная аутентификация"
    [sendmail-reject]="Sendmail: отказы SMTP"
    [sieve]="Sieve: неудачная аутентификация"
    [slapd]="OpenLDAP slapd: неудачный bind"
    [softethervpn]="SoftEther VPN: неудачная аутентификация"
    [sogo-auth]="SOGo: неудачный вход"
    [solid-pop3d]="solid-pop3d: неудачная аутентификация"
    [squid]="Squid: ошибки аутентификации"
    [squirrelmail]="SquirrelMail: неудачный вход"
    [sshd]="SSH: перебор паролей (openssh)"
    [stunnel]="stunnel: ошибки аутентификации"
    [suhosin]="Suhosin: блокировка PHP-запросов"
    [tine20]="Tine 2.0: неудачный вход"
    [traefik-auth]="Traefik: ошибки аутентификации"
    [uwimap-auth]="UW IMAP: неудачная аутентификация"
    [vsftpd]="vsftpd: неудачная аутентификация"
    [webmin-auth]="Webmin: неудачный вход"
    [wuftpd]="wu-ftpd: неудачная аутентификация"
    [xinetd-fail]="xinetd: отказы подключений"
    [znc-adminlog]="ZNC: неудачный вход в админку"
    [zoneminder]="ZoneMinder: неудачный вход"
)

load_extra_index() {
    local data name short detail logpath port

    XF_NAME=(); XF_SHORT=(); XF_DETAIL=(); XF_LOG=(); XF_PORT=()

    if [[ -z "$WEB_SERVER" ]]; then
        ui_warn "Адрес каталога скриптов не задан."
        ui_info "Запускайте через scr.sh или задайте SCR_SERVER_URL."
        return 1
    fi

    if ! data=$(curl -fsS --max-time 10 "$WEB_SERVER$EXTRA_FILTER_PATH/index.txt" 2>/dev/null); then
        ui_err "Не удалось получить список фильтров: $WEB_SERVER$EXTRA_FILTER_PATH/index.txt"
        return 1
    fi

    while IFS='|' read -r name short detail logpath port; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        XF_NAME+=("$name")
        XF_SHORT+=("$short")
        XF_DETAIL+=("$detail")
        XF_LOG+=("$logpath")
        XF_PORT+=("$port")
    done <<< "$data"

    return 0
}

extra_index_of() {
    local name=$1 i
    for i in "${!XF_NAME[@]}"; do
        if [[ "${XF_NAME[$i]}" == "$name" ]]; then
            printf '%s' "$i"
            return 0
        fi
    done
    return 1
}

is_extra() { extra_index_of "$1" >/dev/null 2>&1; }

filter_installed() { [[ -f "$F2B_FILTER_DIR/$1.conf" ]]; }

jail_exists() { fail2ban-client status "$1" >/dev/null 2>&1; }

filter_on() {
    local name=$1
    jail_exists "$name" && return 0
    [[ -f "$F2B_JAIL_DIR/$name.local" ]] || return 1
    grep -Eq '^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true' "$F2B_JAIL_DIR/$name.local"
}

filter_state_str() {
    if filter_on "$1"; then
        printf '%s' "${GREEN}включён${NC}"
    else
        printf '%s' "${RED}выключен${NC}"
    fi
}

filter_short_desc() {
    local name=$1 file="$F2B_FILTER_DIR/$1.conf" line="" i

    if is_extra "$name"; then
        i=$(extra_index_of "$name")
        printf '%s' "${XF_SHORT[$i]}"
        return 0
    fi

    if [[ -n "${FILTER_RU[$name]:-}" ]]; then
        printf '%s' "${FILTER_RU[$name]}"
        return 0
    fi

    [[ -f "$file" ]] && line=$(grep -m1 '^#' "$file" | sed 's/^# *//')
    printf '%s' "${line:-стандартный фильтр fail2ban}"
}

filter_detail() {
    local name=$1 file="$F2B_FILTER_DIR/$1.conf" i

    if is_extra "$name"; then
        i=$(extra_index_of "$name")
        printf '%s' "${XF_DETAIL[$i]}"
        return 0
    fi

    if [[ -f "$file" ]]; then
        grep '^#' "$file" | sed 's/^# *//' | grep -v '^fail2ban filter' | head -2 | tr '\n' ' '
    fi
}

standard_filter_names() {
    local f n
    for f in "$F2B_FILTER_DIR"/*.conf; do
        [[ -e "$f" ]] || continue
        n=$(basename "$f" .conf)
        case "$n" in
            common|ignorecommands|*-common) continue ;;
        esac
        is_extra "$n" && continue
        printf '%s\n' "$n"
    done | sort
}

# Записать параметр в jail.d/<name>.local
set_jail_param() {
    local name=$1 key=$2 val=$3 esc
    local file="$F2B_JAIL_DIR/$name.local"

    mkdir -p "$F2B_JAIL_DIR"
    [[ -f "$file" ]] || printf '[%s]\n' "$name" > "$file"
    grep -q "^\[$name\]" "$file" || printf '\n[%s]\n' "$name" >> "$file"

    esc=${val//&/\\&}
    if grep -Eq "^[[:space:]]*${key}[[:space:]]*=" "$file"; then
        sed -i -E "s|^[[:space:]]*${key}[[:space:]]*=.*|$key = $esc|" "$file"
    else
        sed -i "/^\[$name\]/a $key = $esc" "$file"
    fi
}

reload_fail2ban() {
    if ! fail2ban-client -t >/dev/null 2>&1; then
        ui_err "Ошибка в конфигурации fail2ban:"
        fail2ban-client -t 2>&1 | tail -5
        return 1
    fi

    if fail2ban-client reload >/dev/null 2>&1; then
        ui_ok "Конфигурация перезагружена"
    elif systemctl restart fail2ban >/dev/null 2>&1; then
        ui_ok "Сервис перезапущен"
    else
        ui_err "Не удалось перезагрузить fail2ban"
        return 1
    fi
}

enable_filter() {
    local name=$1 source=$2 logpath="" port="" ans i
    local file="$F2B_FILTER_DIR/$name.conf"

    if [[ "$source" == extra ]]; then
        if ! i=$(extra_index_of "$name"); then
            ui_err "Фильтр $name отсутствует в индексе"
            return 1
        fi
        logpath="${XF_LOG[$i]}"
        port="${XF_PORT[$i]}"

        if [[ ! -f "$file" ]]; then
            if ! curl -fsS --max-time 10 "$WEB_SERVER$EXTRA_FILTER_PATH/$name.conf" -o "$file"; then
                ui_err "Не удалось скачать фильтр: $WEB_SERVER$EXTRA_FILTER_PATH/$name.conf"
                rm -f "$file"
                return 1
            fi
            chmod 644 "$file"
            ui_ok "Фильтр $name скачан в $F2B_FILTER_DIR"
        fi
    fi

    printf '%s' "${GREEN}Путь к логу [$logpath]: ${NC}"
    read_line ans
    [[ -n "$ans" ]] && logpath="$ans"

    if [[ -z "$logpath" ]]; then
        ui_err "Без logpath фильтр не заработает."
        return 1
    fi

    # logpath может быть шаблоном (например, /var/log/nginx/*access.log):
    # проверяем, что по нему находится хотя бы один файл.
    if [[ "$logpath" == *'*'* || "$logpath" == *'?'* || "$logpath" == *'['* ]]; then
        local found
        found=$(compgen -G "$logpath" 2>/dev/null | wc -l)
        if (( found == 0 )); then
            ui_err "По шаблону не найдено ни одного файла: $logpath"
            ui_warn "Проверьте каталог логов — иначе fail2ban не запустит jail."
            return 1
        fi
        ui_info "Шаблон покрывает файлов: $found"
    elif [[ ! -e "$logpath" ]]; then
        ui_err "Файл лога не найден: $logpath"
        ui_warn "Укажите существующий лог — иначе fail2ban не запустит jail."
        return 1
    fi

    set_jail_param "$name" enabled true
    set_jail_param "$name" filter "$name"
    set_jail_param "$name" logpath "$logpath"
    [[ -n "$port" ]] && set_jail_param "$name" port "$port"

    if ! reload_fail2ban; then
        set_jail_param "$name" enabled false
        ui_err "Фильтр $name не включён: конфигурация не прошла проверку"
        return 1
    fi

    if filter_on "$name"; then
        ui_ok "Фильтр $name включён"
    else
        ui_err "Не удалось включить $name — проверьте logpath и конфиг"
    fi
}

disable_filter() {
    local name=$1

    set_jail_param "$name" enabled false
    reload_fail2ban || return 1

    if filter_on "$name"; then
        ui_err "Не удалось выключить $name"
    else
        ui_ok "Фильтр $name выключен"
    fi
}

# Подробное меню одного фильтра
# ─────────────── Раздел «Работа с фильтрами» ───────────────
filters_menu() {
    local choice

    while true; do
        ui_title "РАБОТА С ФИЛЬТРАМИ"
        printf ' Стандартные — из комплекта fail2ban.\n'
        printf ' Дополнительные — готовые фильтры из папки f2b каталога скриптов.\n\n'
        ui_item 1 "Стандартные фильтры"
        ui_item 2 "Дополнительные фильтры"
        ui_item 3 "Включённые фильтры"
        ui_item 4 "Тест фильтра по логу"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 4
        read_line choice

        case "$choice" in
            1) filters_list standard ;;
            2) filters_list extra ;;
            3) enabled_filters_menu ;;
            4) regex_test ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

enabled_filters_menu() {
    local choice jail i
    local -a jails

    while true; do
        mapfile -t jails < <(enabled_jails)

        ui_title "ВКЛЮЧЁННЫЕ ФИЛЬТРЫ"
        if [[ ${#jails[@]} -eq 0 ]]; then
            ui_warn "Нет включённых фильтров"
            ui_pause
            return 0
        fi

        for i in "${!jails[@]}"; do
            if is_extra "${jails[$i]}"; then
                ui_item $((i + 1)) "${jails[$i]} — $(filter_short_desc "${jails[$i]}") [доп.]"
            else
                ui_item $((i + 1)) "${jails[$i]} — $(filter_short_desc "${jails[$i]}")"
            fi
        done

        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask ${#jails[@]}
        read_line choice

        [[ "$choice" == "0" ]] && return 0
        [[ "$choice" =~ ^[0-9]+$ ]] || { ui_err "Неверный выбор"; sleep 1; continue; }
        (( choice <= ${#jails[@]} )) || { ui_err "Неверный выбор"; sleep 1; continue; }

        jail="${jails[$((choice - 1))]}"
        if is_extra "$jail"; then
            filter_menu "$jail" extra
        else
            filter_menu "$jail" standard
        fi
    done
}

filter_menu() {
    local name=$1 source=$2 choice src

    [[ "$source" == extra ]] && src="дополнительный" || src="стандартный"

    while true; do
        ui_title "ФИЛЬТР: $name"
        printf ' %s: %s\n' "${CYAN}Состояние${NC}" "$(filter_state_str "$name")"
        printf ' %s: %s\n' "${CYAN}Источник${NC}" "$src"
        printf ' %s: %s\n' "${CYAN}Файл фильтра${NC}" "$(filter_installed "$name" && echo "есть" || echo "нет")"
        echo ""
        ui_info "$(filter_detail "$name")"
        echo ""
        ui_item 1 "Включить"
        ui_item 2 "Выключить"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 2
        read_line choice

        case "$choice" in
            1) enable_filter "$name" "$source"; ui_pause ;;
            2) disable_filter "$name"; ui_pause ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# Список фильтров (standard|extra)
filters_list() {
    local source=$1 name choice i idx start end total pages page=0 per=9
    local -a names=()

    if [[ "$source" == standard ]]; then
        mapfile -t names < <(standard_filter_names)
    else
        if (( ${#XF_NAME[@]} == 0 )); then
            load_extra_index || return 1
        fi
        names=("${XF_NAME[@]}")
    fi

    total=${#names[@]}
    if (( total == 0 )); then
        ui_title "СПИСОК ФИЛЬТРОВ"
        ui_warn "Список пуст"
        return 0
    fi

    pages=$(( (total + per - 1) / per ))

    while true; do
        if [[ "$source" == standard ]]; then
            ui_title "СТАНДАРТНЫЕ ФИЛЬТРЫ"
        else
            ui_title "ДОПОЛНИТЕЛЬНЫЕ ФИЛЬТРЫ"
        fi

        start=$(( page * per ))
        end=$(( start + per ))
        (( end > total )) && end=$total

        idx=0
        for (( i = start; i < end; i++ )); do
            idx=$(( idx + 1 ))
            printf ' %s%d)%s %-24s %s\n' "$GREEN" "$idx" "$NC" "${names[$i]}" "$(filter_short_desc "${names[$i]}")"
        done

        printf '\n'
        printf ' %sСтраница %d из %d%s\n' "$CYAN" "$(( page + 1 ))" "$pages" "$NC"
        printf '\n'
        ui_item 0 "Выход"
        printf '%s' "${GREEN}Выберите пункт [0-9] (Enter — далее): ${NC}"
        read_line choice

        # Enter — следующая страница; на последней — выход
        if [[ -z "$choice" ]]; then
            page=$(( page + 1 ))
            if (( page >= pages )); then
                return 0
            fi
            continue
        fi

        [[ "$choice" == "0" ]] && return 0

        if [[ "$choice" =~ ^[1-9]$ ]]; then
            local n=$(( start + choice - 1 ))
            if (( n < end )); then
                filter_menu "${names[$n]}" "$source"
                continue
            fi
        fi

        ui_err "Неверный выбор"
        sleep 1
    done
}

# Меню включённых фильтров
enabled_jails() {
    fail2ban-client status 2>/dev/null \
        | awk -F: '/Jail list/ {gsub(/,/, " "); print $2}' \
        | tr -s '[:space:]' '\n' \
        | sed '/^$/d'
}

jail_menu() {
    local name=$1 choice val banned logpath

    while true; do
        banned=$(fail2ban-client status "$name" 2>/dev/null | grep 'Currently banned' | sed 's/.*:[[:space:]]*//')
        logpath=$(fail2ban-client get "$name" logpath 2>/dev/null | tr '\n' ' ')
        if [[ -z "$logpath" || "$logpath" == *"No file is currently monitored"* ]]; then
            logpath="системный журнал (logpath не задан)"
        fi

        ui_title "ФИЛЬТР: $name"
        printf ' %s: %s\n' "${CYAN}Maxretry${NC}" "$(fail2ban-client get "$name" maxretry 2>/dev/null)"
        printf ' %s: %s\n' "${CYAN}Bantime${NC}" "$(fail2ban-client get "$name" bantime 2>/dev/null) сек"
        printf ' %s: %s\n' "${CYAN}Findtime${NC}" "$(fail2ban-client get "$name" findtime 2>/dev/null) сек"
        printf ' %s: %s\n' "${CYAN}Logpath${NC}" "$logpath"
        printf ' %s: %s\n' "${CYAN}Забанено сейчас${NC}" "${banned:-0}"
        echo ""
        ui_item 1 "Изменить maxretry"
        ui_item 2 "Изменить bantime (секунды)"
        ui_item 3 "Изменить findtime (секунды)"
        ui_item 4 "Изменить logpath"
        ui_item 5 "Выключить фильтр"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 5
        read_line choice

        case "$choice" in
            1)
                printf 'Новое значение Maxretry: '
                read -r val
                if [[ "$val" =~ ^[0-9]+$ ]]; then
                    set_jail_param "$name" maxretry "$val"
                    reload_fail2ban
                else
                    ui_err "Нужно целое число"
                fi
                ui_pause
                ;;
            2)
                printf 'Новое значение Bantime (секунды): '
                read -r val
                if [[ "$val" =~ ^[0-9]+$ ]]; then
                    set_jail_param "$name" bantime "$val"
                    reload_fail2ban
                else
                    ui_err "Нужно целое число"
                fi
                ui_pause
                ;;
            3)
                printf 'Новое значение Findtime (секунды): '
                read -r val
                if [[ "$val" =~ ^[0-9]+$ ]]; then
                    set_jail_param "$name" findtime "$val"
                    reload_fail2ban
                else
                    ui_err "Нужно целое число"
                fi
                ui_pause
                ;;
            4)
                printf 'Новый путь к логу: '
                read -r val
                if [[ -e "$val" ]]; then
                    set_jail_param "$name" logpath "$val"
                    reload_fail2ban
                else
                    ui_err "Файл не найден: $val"
                fi
                ui_pause
                ;;
            5)
                disable_filter "$name"
                return 0
                ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── Диагностика ───────────────
diagnostics() {
    local problems=0 fw ban backend jail lp jm path out ver total

    ui_title "ДИАГНОСТИКА FAIL2BAN"

    if ! command -v fail2ban-client >/dev/null 2>&1; then
        printf ' %s✗%s fail2ban не установлен\n' "$RED" "$NC"
        printf '\n'
        ui_pause
        return 1
    fi

    ver=$(fail2ban-client --version 2>/dev/null | head -1 | awk '{print $2}')
    printf ' %s✓%s fail2ban установлен (версия %s)\n' "$GREEN" "$NC" "${ver:-?}"

    if systemctl is-active --quiet fail2ban; then
        printf ' %s✓%s сервис запущен\n' "$GREEN" "$NC"
    else
        printf ' %s✗%s сервис не запущен\n' "$RED" "$NC"
        problems=$((problems + 1))
    fi

    if out=$(fail2ban-client -t 2>&1); then
        printf ' %s✓%s конфигурация корректна\n' "$GREEN" "$NC"
    else
        printf ' %s✗%s ошибка конфигурации\n' "$RED" "$NC"
        printf '%s\n' "$out" | tail -3 | sed 's/^/     /'
        problems=$((problems + 1))
    fi

    fw=$(detect_firewall)
    ban=$(f2b_get banaction)

    case "$fw" in
        nftables)
            if [[ "$ban" == *nftables* ]]; then
                printf ' %s✓%s фаервол nftables, banaction %s\n' "$GREEN" "$NC" "$ban"
            else
                printf ' %s✗%s фаервол nftables, а banaction = %s\n' "$RED" "$NC" "${ban:-не задан}"
                problems=$((problems + 1))
            fi
            ;;
        iptables)
            if [[ "$ban" == *iptables* || "$ban" == *ipset* ]]; then
                printf ' %s✓%s фаервол iptables, banaction %s\n' "$GREEN" "$NC" "$ban"
            else
                printf ' %s✗%s фаервол iptables, а banaction = %s\n' "$RED" "$NC" "${ban:-не задан}"
                problems=$((problems + 1))
            fi
            ;;
        ufw)
            if [[ "$ban" == *ufw* ]]; then
                printf ' %s✓%s фаервол ufw, banaction %s\n' "$GREEN" "$NC" "$ban"
            else
                printf ' %s✗%s фаервол ufw, а banaction = %s\n' "$RED" "$NC" "${ban:-не задан}"
                problems=$((problems + 1))
            fi
            ;;
        firewalld)
            if [[ "$ban" == *firewalld* ]]; then
                printf ' %s✓%s фаервол firewalld, banaction %s\n' "$GREEN" "$NC" "$ban"
            else
                printf ' %s✗%s фаервол firewalld, а banaction = %s\n' "$RED" "$NC" "${ban:-не задан}"
                problems=$((problems + 1))
            fi
            ;;
        *)
            printf ' %s!%s активный фаервол не обнаружен\n' "$YELLOW" "$NC"
            problems=$((problems + 1))
            ;;
    esac

    printf '\n'
    printf ' %s\n' "${BOLD}${CYAN}  Правила фаервола (${fw})${NC}"
    case "$fw" in
        iptables|iptables-norules)
            total=$(iptables -S 2>/dev/null | wc -l)
            printf '   всего правил: %s\n' "$total"
            iptables -S 2>/dev/null | head -15 | sed 's/^/   /'
            (( total > 15 )) && printf '   … ещё %s строк\n' "$((total - 15))"
            ;;
        nftables)
            total=$(nft list ruleset 2>/dev/null | wc -l)
            printf '   строк правил: %s\n' "$total"
            nft list ruleset 2>/dev/null | head -15 | sed 's/^/   /'
            (( total > 15 )) && printf '   … ещё %s строк\n' "$((total - 15))"
            ;;
        ufw)
            ufw status numbered 2>/dev/null | head -20 | sed 's/^/   /'
            ;;
        firewalld)
            firewall-cmd --list-all 2>/dev/null | head -20 | sed 's/^/   /'
            ;;
        *)
            printf '   фаервол не обнаружен\n'
            ;;
    esac
    printf '\n'

    backend=$(f2b_get backend)
    printf ' %s•%s backend: %s\n' "$CYAN" "$NC" "${backend:-auto}"

    for jail in $(enabled_jails); do
        # ответ бывает в виде «Current monitored log file(s):\n`- /path»
        lp=$(fail2ban-client get "$jail" logpath 2>/dev/null \
             | grep -oE '/[^[:space:]]+' | paste -sd' ' -)

        if [[ -z "$lp" || "$lp" != /* ]]; then
            # jail на journald: logpath не задаётся, признак — journalmatch
            jm=$(fail2ban-client get "$jail" journalmatch 2>/dev/null \
                 | awk '/Current match filter:/ { getline; print; exit }')
            if [[ -n "$jm" ]]; then
                printf ' %s✓%s %s: журнал systemd (%s)\n' "$GREEN" "$NC" "$jail" "$jm"
            elif [[ "$backend" == "systemd" ]]; then
                printf ' %s✓%s %s: журнал systemd\n' "$GREEN" "$NC" "$jail"
            else
                printf ' %s✗%s %s: лог не задан\n' "$RED" "$NC" "$jail"
                problems=$((problems + 1))
            fi
            continue
        fi

        for path in $lp; do
            if [[ -e "$path" ]]; then
                printf ' %s✓%s %s: %s\n' "$GREEN" "$NC" "$jail" "$path"
            else
                printf ' %s✗%s %s: нет файла %s\n' "$RED" "$NC" "$jail" "$path"
                problems=$((problems + 1))
            fi
        done
    done

    printf '\n'
    if (( problems == 0 )); then
        ui_ok "Проблем не обнаружено"
    else
        ui_warn "Обнаружено проблем: $problems"
    fi
    ui_pause
}

# ─────────────── Служебные действия ───────────────
restart_fail2ban() {
    ui_info "Перезапуск fail2ban..."
    if systemctl restart fail2ban; then
        ui_ok "Сервис перезапущен"
    else
        ui_err "Не удалось перезапустить сервис"
    fi
    if systemctl is-active --quiet fail2ban; then
        ui_ok "Статус: активен"
    else
        ui_err "Статус: не активен"
    fi
}

# ─────────────── Статистика ───────────────
CHOOSEN_JAIL=""

choose_jail() {
    local -a jails
    local i choice

    mapfile -t jails < <(enabled_jails)
    if [[ ${#jails[@]} -eq 0 ]]; then
        ui_warn "Нет включённых jail"
        return 1
    fi

    ui_title "ВЫБОР JAIL"
    for i in "${!jails[@]}"; do
        ui_item $((i + 1)) "${jails[$i]}"
    done
    printf '\n'
    ui_item 0 "Назад"
    echo
    ui_ask ${#jails[@]}
    read_line choice

    [[ "$choice" =~ ^[0-9]+$ ]] || return 1
    (( choice == 0 )) && return 1
    (( choice <= ${#jails[@]} )) || return 1

    CHOOSEN_JAIL="${jails[$((choice - 1))]}"
    return 0
}

stats_overview() {
    local jail banned total=0

    ui_title "ОБЩАЯ СТАТИСТИКА"
    printf ' Версия: %s\n' "$(fail2ban-client --version 2>/dev/null | head -1 | awk '{print $2}')"
    printf ' Jail включено: %s\n' "$(enabled_jails | wc -w)"
    printf '\n'
    printf '   %s\n' "${BOLD}${CYAN}JAIL — ЗАБАНЕНО${NC}"
    printf '   ──────────────────────────────\n'

    for jail in $(enabled_jails); do
        banned=$(fail2ban-client status "$jail" 2>/dev/null | grep 'Currently banned' | sed 's/.*:[[:space:]]*//')
        banned=${banned:-0}
        total=$((total + banned))
        if (( banned > 0 )); then
            printf '   %s — %s\n' "$jail" "${YELLOW}${banned}${NC}"
        else
            printf '   %s — 0\n' "$jail"
        fi
    done

    printf '   ──────────────────────────────\n'
    printf '   Всего забанено: %s\n' "$total"
    printf '\n'
    printf '   %s\n' "${BOLD}${CYAN}ЗАБЛОКИРОВАННЫЕ IP${NC}"
    printf '   ──────────────────────────────\n'

    local found=0 list
    for jail in $(enabled_jails); do
        list=$(fail2ban-client status "$jail" 2>/dev/null | grep 'Banned IP list' | sed 's/.*:[[:space:]]*//')
        if [[ -n "$list" ]]; then
            printf '   %s: %s\n' "$jail" "$list"
            found=1
        fi
    done
    (( found == 0 )) && printf '   нет\n'

    printf '\n'
    ui_pause
}

stats_jail_detail() {
    local name

    choose_jail || return 0
    name=$CHOOSEN_JAIL

    ui_title "JAIL: $name"
    fail2ban-client status "$name" 2>/dev/null | sed 's/^/  /'
    printf '\n'
    ui_pause
}

stats_menu() {
    local choice

    while true; do
        ui_title "СТАТИСТИКА FAIL2BAN"
        ui_item 1 "Общая статистика"
        ui_item 2 "Статистика по jail"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 2
        read_line choice

        case "$choice" in
            1) stats_overview ;;
            2) stats_jail_detail ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── Разблокировка и белый список ───────────────
unban_ip() {
    local ip jail found list

    ui_title "РАЗБЛОКИРОВКА IP"
    printf ' Забаненные адреса:\n'

    found=0
    for jail in $(enabled_jails); do
        list=$(fail2ban-client status "$jail" 2>/dev/null | grep 'Banned IP list' | sed 's/.*:[[:space:]]*//')
        if [[ -n "$list" ]]; then
            printf '   %s: %s\n' "$jail" "$list"
            found=1
        fi
    done
    (( found == 0 )) && printf '   нет\n'

    printf '\nВведите IP для разблокировки: '
    read -r ip
    [[ -z "$ip" ]] && return 0

    found=0
    for jail in $(enabled_jails); do
        if fail2ban-client set "$jail" unbanip "$ip" >/dev/null 2>&1; then
            ui_ok "Разблокирован в $jail: $ip"
            found=1
        fi
    done

    (( found == 0 )) && ui_warn "IP $ip не найден в бан-листах"
}

whitelist_ip() {
    local ip cur new

    ui_title "БЕЛЫЙ СПИСОК (IGNOREIP)"
    cur=$(main_local_get ignoreip)
    if [[ -z "$cur" ]]; then
        cur=$(grep -hE "^[[:space:]]*ignoreip[[:space:]]*=" /etc/fail2ban/jail.conf 2>/dev/null \
              | tail -1 | cut -d= -f2- | xargs)
    fi

    printf ' Текущий ignoreip: %s\n' "${cur:-не задан}"
    printf '\nВведите IP или подсеть для добавления: '
    read -r ip
    [[ -z "$ip" ]] && return 0

    if [[ " $cur " == *" $ip "* ]]; then
        ui_warn "Уже в белом списке: $ip"
        return 0
    fi

    new="${cur:+$cur }$ip"
    write_main_setting ignoreip "$new"
    reload_fail2ban
}

# ─────────────── Основные настройки fail2ban ───────────────
F2B_MAIN_LOCAL="/etc/fail2ban/jail.d/99-main.local"

main_local_get() {
    local key=$1
    [[ -f "$F2B_MAIN_LOCAL" ]] || return 1

    awk -v k="$key" '
        /^\[/ { sect = $0 }
        sect == "[DEFAULT]" && $0 ~ "^[ \t]*" k "[ \t]*=" {
            sub(/^[^=]*=[ \t]*/, "")
            print
            exit
        }' "$F2B_MAIN_LOCAL"
}

write_main_setting() {
    local key=$1 val=$2 esc

    mkdir -p "$F2B_JAIL_DIR"
    [[ -f "$F2B_MAIN_LOCAL" ]] || printf '[DEFAULT]\n' > "$F2B_MAIN_LOCAL"

    esc=${val//&/\\&}
    if grep -Eq "^[[:space:]]*${key}[[:space:]]*=" "$F2B_MAIN_LOCAL"; then
        sed -i -E "s|^[[:space:]]*${key}[[:space:]]*=.*|$key = $esc|" "$F2B_MAIN_LOCAL"
    else
        sed -i "/^\[DEFAULT\]/a $key = $esc" "$F2B_MAIN_LOCAL"
    fi
}

remove_main_setting() {
    local key=$1
    [[ -f "$F2B_MAIN_LOCAL" ]] || return 0

    sed -i -E "/^[[:space:]]*${key}[[:space:]]*=/d" "$F2B_MAIN_LOCAL"

    # остался только заголовок [DEFAULT] — файл не нужен
    if ! grep -qvE '^[[:space:]]*(\[DEFAULT\])?[[:space:]]*$' "$F2B_MAIN_LOCAL"; then
        rm -f "$F2B_MAIN_LOCAL"
    fi
}

# Значение ключа из секции [DEFAULT] с учётом приоритета файлов fail2ban
default_conf_get() {
    local key=$1 f val last=""

    for f in /etc/fail2ban/jail.conf /etc/fail2ban/jail.d/*.conf \
             /etc/fail2ban/jail.local /etc/fail2ban/jail.d/*.local; do
        [[ -f "$f" ]] || continue
        val=$(awk -v k="$key" '
            /^[[:space:]]*\[/ { sect = $0; gsub(/^[[:space:]]*\[/, "", sect); gsub(/\][[:space:]]*$/, "", sect) }
            sect == "DEFAULT" && $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
                sub(/^[^=]*=[[:space:]]*/, "")
                sub(/[[:space:]]+$/, "")
                v = $0
            }
            END { if (v != "") print v }' "$f")
        [[ -n "$val" ]] && last="$val"
    done

    printf '%s' "$last"
}

f2b_get() {
    local key=$1 val jail

    val=$(main_local_get "$key")
    if [[ -n "$val" ]]; then
        printf '%s' "$val"
        return 0
    fi

    case "$key" in
        banaction|backend|bantime|findtime|maxretry)
            # сначала [DEFAULT] конфигов, потом значение конкретного jail
            val=$(default_conf_get "$key")
            if [[ -n "$val" ]]; then
                printf '%s' "$val"
                return 0
            fi
            ;;
    esac

    case "$key" in
        banaction)
            fail2ban-client -d 2>/dev/null | grep -m1 "'addaction'" | sed "s/.*'addaction', '\([^']*\)'.*/\1/"
            ;;
        backend)
            fail2ban-client -d 2>/dev/null | grep -m1 "'add', '" | sed "s/.*'add', '[^']*', '\([^']*\)'.*/\1/"
            ;;
        *)
            # recidive живёт по своим параметрам — берём обычный jail
            jail=$(enabled_jails | grep -vx 'recidive' | head -1)
            [[ -z "$jail" ]] && jail=$(enabled_jails | head -1)
            if [[ -n "$jail" ]]; then
                val=$(fail2ban-client get "$jail" "$key" 2>/dev/null | head -1)
                [[ "$val" == Sorry* ]] && val=""
                printf '%s' "$val"
            fi
            ;;
    esac
}

apply_setting() {
    local key=$1 val=$2 old

    case "$key" in
        maxretry)
            [[ "$val" =~ ^[0-9]+$ ]] || { ui_err "Нужно целое число"; return 1; }
            ;;
        banaction)
            [[ -f "/etc/fail2ban/action.d/$val.conf" ]] || { ui_err "Нет такого действия: $val"; return 1; }
            ;;
        *)
            [[ "$val" =~ ^[0-9]+[smhdw]?$ ]] || { ui_err "Формат: число и s/m/h/d/w"; return 1; }
            ;;
    esac

    old=$(main_local_get "$key")
    if [[ "$val" == "$(f2b_get "$key")" ]]; then
        ui_warn "Значение уже установлено: $val"
        return 0
    fi

    write_main_setting "$key" "$val"
    if ! reload_fail2ban; then
        if [[ -n "$old" ]]; then
            write_main_setting "$key" "$old"
        else
            remove_main_setting "$key"
        fi
        reload_fail2ban >/dev/null 2>&1
        ui_err "Значение не применено — возвращено прежнее"
        return 1
    fi

    ui_ok "Установлено: $key = $val"
    return 0
}

value_menu() {
    local key=$1 title=$2 info=$3
    shift 3
    local -a items=("$@")
    local choice val cur d mark total i

    total=${#items[@]}

    while true; do
        ui_title "$title"
        printf ' %s\n\n' "$info"

        cur=$(f2b_get "$key")
        if [[ "$key" == "bantime" || "$key" == "findtime" ]]; then
            if [[ "$cur" =~ ^[0-9]+$ ]]; then
                printf ' %s: %s (%s сек.)\n\n' "${CYAN}Текущее значение${NC}" "$(fmt_time "$cur")" "$cur"
            else
                printf ' %s: %s\n\n' "${CYAN}Текущее значение${NC}" "$(fmt_value "$cur")"
            fi
        else
            printf ' %s: %s\n\n' "${CYAN}Текущее значение${NC}" "${cur:-не задано}"
        fi

        for i in "${!items[@]}"; do
            val=${items[$i]%%|*}
            d=${items[$i]#*|}
            mark=""
            [[ "$val" == "$cur" ]] && mark="  (текущее)"
            if [[ "$key" == "banaction" && ! -f "/etc/fail2ban/action.d/$val.conf" ]]; then
                mark="$mark  — нет в системе"
            fi
            ui_item $((i + 1)) "${d} [${val}]${mark}"
        done

        printf '\n'
        ui_item $((total + 1)) "Ввести своё значение"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask $((total + 1))
        read_line choice

        if [[ "$choice" == "0" ]]; then
            return 0
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= total )); then
            val=${items[$((choice - 1))]%%|*}
        elif [[ "$choice" == "$((total + 1))" ]]; then
            printf 'Введите значение: '
            read -r val
            [[ -z "$val" ]] && { ui_err "Пустое значение"; ui_pause; continue; }
        else
            ui_err "Неверный выбор"
            sleep 1
            continue
        fi

        apply_setting "$key" "$val"
        ui_pause
    done
}

backend_menu() {
    local choice cur i
    local -a opts=("auto" "systemd" "pyinotify" "polling")
    local -a desc=(
        "автоматически выбрать способ чтения логов"
        "журнал systemd (journalctl), файлы не нужны"
        "слежение за файлами через inotify"
        "периодическая проверка файлов (без inotify)"
    )

    while true; do
        ui_title "BACKEND — ИСТОЧНИК ЛОГОВ"
        printf ' Backend определяет, откуда fail2ban берёт записи логов.\n'
        printf ' Выберите способ; он будет применён ко всем jail.\n'
        printf '\n'

        cur=$(f2b_get backend)
        for i in 0 1 2 3; do
            if [[ "${opts[$i]}" == "$cur" ]]; then
                ui_item $((i + 1)) "${opts[$i]}  (текущий) — ${desc[$i]}"
            else
                ui_item $((i + 1)) "${opts[$i]} — ${desc[$i]}"
            fi
        done

        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 4
        read_line choice

        case "$choice" in
            1|2|3|4)
                i=$((choice - 1))
                if [[ "${opts[$i]}" == "$cur" ]]; then
                    ui_warn "Уже выбран: ${opts[$i]}"
                else
                    write_main_setting "backend" "${opts[$i]}"
                    reload_fail2ban
                fi
                ui_pause
                ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

recidive_banaction() {
    case "$(detect_firewall)" in
        nftables)
            echo "nftables[type=allports]"
            ;;
        iptables)
            if [[ -f /etc/fail2ban/action.d/iptables-ipset-proto6-allports.conf ]]; then
                echo "iptables-ipset-proto6-allports"
            else
                echo "iptables-allports"
            fi
            ;;
        ufw)
            echo "ufw"
            ;;
        firewalld)
            echo "firewallcmd-allports"
            ;;
        *)
            echo ""
            ;;
    esac
}

recidive_menu() {
    local choice ba

    while true; do
        ui_title "ФИЛЬТР РЕЦИДИВ"
        if filter_on recidive; then
            printf ' Состояние: %s\n' "${GREEN}включён${NC}"
        else
            printf ' Состояние: %s\n' "${RED}выключен${NC}"
        fi
        printf ' Повторно банит IP, которые уже попадали в бан.\n'
        printf '\n'
        printf ' Параметры: bantime 1w, findtime 1d, лог /var/log/fail2ban.log\n'
        printf '\n'
        ui_item 1 "Включить"
        ui_item 2 "Выключить"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 2
        read_line choice

        case "$choice" in
            1)
                if filter_on recidive; then
                    ui_warn "Фильтр рецидив уже включён"
                else
                    ba=$(recidive_banaction)
                    set_jail_param recidive enabled true
                    [[ -n "$ba" ]] && set_jail_param recidive banaction "$ba"
                    if reload_fail2ban && filter_on recidive; then
                        ui_ok "Фильтр рецидив включён"
                    else
                        set_jail_param recidive enabled false
                        reload_fail2ban >/dev/null 2>&1
                        ui_err "Не удалось включить фильтр рецидив"
                    fi
                fi
                ui_pause
                ;;
            2)
                if filter_on recidive; then
                    set_jail_param recidive enabled false
                    reload_fail2ban
                    ui_ok "Фильтр рецидив выключен"
                else
                    ui_warn "Фильтр рецидив уже выключен"
                fi
                ui_pause
                ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

settings_menu() {
    local choice

    while true; do
        ui_title "ОСНОВНЫЕ НАСТРОЙКИ FAIL2BAN"
        printf ' %s: %s  (время бана)\n' "${CYAN}Bantime${NC}" "$(fmt_value "$(f2b_get bantime)")"
        printf ' %s: %s  (окно подсчёта)\n' "${CYAN}Findtime${NC}" "$(fmt_value "$(f2b_get findtime)")"
        printf ' %s: %s  (попыток до бана)\n' "${CYAN}Maxretry${NC}" "$(f2b_get maxretry)"
        printf ' %s: %s  (способ блокировки)\n' "${CYAN}Banaction${NC}" "$(f2b_get banaction)"
        printf ' %s: %s  (источник логов)\n' "${CYAN}Backend${NC}" "$(f2b_get backend)"
        if filter_on recidive; then
            printf ' %s: %s\n' "${CYAN}Рецидив${NC}" "${GREEN}включён${NC}"
        else
            printf ' %s: %s\n' "${CYAN}Рецидив${NC}" "${RED}выключен${NC}"
        fi
        printf '\n'
        ui_item 1 "Изменить bantime"
        ui_item 2 "Изменить findtime"
        ui_item 3 "Изменить maxretry"
        ui_item 4 "Изменить banaction"
        ui_item 5 "Изменить backend"
        ui_item 6 "Фильтр рецидив (вкл/выкл)"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 6
        read_line choice

        case "$choice" in
            1)
                value_menu "bantime" "BANTIME — ВРЕМЯ БЛОКАДКИ" \
                    "На сколько блокируется IP после превышения лимита попыток." \
                    "10m|10 минут" "30m|30 минут" "1h|1 час" \
                    "6h|6 часов" "1d|1 день" "1w|1 неделя"
                ;;
            2)
                value_menu "findtime" "FINDTIME — ОКНО ПОДСЧЁТА" \
                    "За какой период считаются неудачные попытки." \
                    "10m|10 минут" "30m|30 минут" "1h|1 час" \
                    "6h|6 часов" "1d|1 день"
                ;;
            3)
                value_menu "maxretry" "MAXRETRY — ПОПЫТОК ДО БАНА" \
                    "Сколько неудачных попыток допускается за интервал findtime." \
                    "3|3 попытки" "5|5 попыток" "6|6 попыток" "10|10 попыток"
                ;;
            4)
                value_menu "banaction" "BANACTION — СПОСОБ БЛОКИРОВКИ" \
                    "Каким механизмом фаервола fail2ban блокирует адрес." \
                    "nftables-multiport|nftables, multiport (порты сервиса)" \
                    "iptables-multiport|iptables, multiport" \
                    "iptables-ipset-proto6|iptables + ipset" \
                    "ufw|ufw"
                ;;
            5) backend_menu ;;
            6) recidive_menu ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── Главное меню ───────────────
# ─────────────── Управление сервисом ───────────────
service_menu() {
    local choice ans

    while true; do
        ui_title "УПРАВЛЕНИЕ СЕРВИСОМ"
        if systemctl is-active --quiet fail2ban; then
            printf ' Статус: %s\n' "${GREEN}активен${NC}"
        else
            printf ' Статус: %s\n' "${RED}остановлен${NC}"
        fi
        if systemctl is-enabled --quiet fail2ban 2>/dev/null; then
            printf ' Автозапуск: %s\n' "${GREEN}включён${NC}"
        else
            printf ' Автозапуск: %s\n' "${RED}выключен${NC}"
        fi
        printf '\n'
        ui_item 1 "Перезапустить"
        ui_item 2 "Запустить"
        ui_item 3 "Остановить"
        ui_item 4 "Включить автозапуск"
        ui_item 5 "Выключить автозапуск"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 5
        read_line choice

        case "$choice" in
            1) restart_fail2ban; ui_pause ;;
            2)
                if systemctl start fail2ban; then ui_ok "Сервис запущен"; else ui_err "Не удалось запустить"; fi
                ui_pause
                ;;
            3)
                printf 'Остановить fail2ban? Защита перестанет работать. [y/N]: '
                read_line ans
                if [[ "$ans" == "y" || "$ans" == "Y" ]]; then
                    if systemctl stop fail2ban; then ui_ok "Сервис остановлен"; else ui_err "Не удалось остановить"; fi
                else
                    ui_info "Отменено"
                fi
                ui_pause
                ;;
            4)
                if systemctl enable fail2ban >/dev/null 2>&1; then ui_ok "Автозапуск включён"; else ui_err "Ошибка"; fi
                ui_pause
                ;;
            5)
                if systemctl disable fail2ban >/dev/null 2>&1; then ui_ok "Автозапуск выключен"; else ui_err "Ошибка"; fi
                ui_pause
                ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── Снятие банов ───────────────
unban_all() {
    local jail ip list n=0 ans

    printf 'Снять все баны во всех jail? [y/N]: '
    read_line ans
    [[ "$ans" == "y" || "$ans" == "Y" ]] || { ui_info "Отменено"; return 0; }

    for jail in $(enabled_jails); do
        list=$(fail2ban-client get "$jail" banip 2>/dev/null)
        for ip in $list; do
            if fail2ban-client set "$jail" unbanip "$ip" >/dev/null 2>&1; then
                n=$((n + 1))
            fi
        done
    done

    ui_ok "Снято банов: $n"
}

unban_older() {
    local hours jail ip dt tm now epoch n=0

    printf 'Снять баны старше (часов): '
    read -r hours
    [[ "$hours" =~ ^[0-9]+$ ]] || { ui_err "Нужно целое число"; return 1; }

    now=$(date +%s)
    for jail in $(enabled_jails); do
        while read -r ip dt tm _; do
            [[ -z "$ip" ]] && continue
            epoch=$(date -d "$dt $tm" +%s 2>/dev/null) || continue
            if (( now - epoch >= hours * 3600 )); then
                if fail2ban-client set "$jail" unbanip "$ip" >/dev/null 2>&1; then
                    printf '  %s%s%s — снят с %s\n' "$YELLOW" "$ip" "$NC" "$jail"
                    n=$((n + 1))
                fi
            fi
        done < <(fail2ban-client get "$jail" banip --with-time 2>/dev/null)
    done

    ui_ok "Снято банов старше ${hours} ч: $n"
}

unban_menu() {
    local choice

    while true; do
        ui_title "РАЗБЛОКИРОВКА IP"
        ui_item 1 "Разблокировать конкретный IP"
        ui_item 2 "Снять все баны"
        ui_item 3 "Снять баны старше N часов"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 3
        read_line choice

        case "$choice" in
            1) unban_ip; ui_pause ;;
            2) unban_all; ui_pause ;;
            3) unban_older; ui_pause ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── Белый список ───────────────
whitelist_show() {
    local cur

    cur=$(main_local_get ignoreip)
    if [[ -z "$cur" ]]; then
        cur=$(grep -hE "^[[:space:]]*ignoreip[[:space:]]*=" /etc/fail2ban/jail.conf 2>/dev/null \
              | tail -1 | cut -d= -f2- | xargs)
    fi

    ui_title "БЕЛЫЙ СПИСОК (IGNOREIP)"
    if [[ -z "$cur" ]]; then
        printf ' пусто\n'
    else
        local ip
        for ip in $cur; do
            printf '  %s\n' "$ip"
        done
    fi
    printf '\n'
    ui_pause
}

whitelist_remove() {
    local cur ip new t

    cur=$(main_local_get ignoreip)
    if [[ -z "$cur" ]]; then
        ui_warn "Свой белый список пуст (значения из jail.conf не меняются)"
        return 0
    fi

    ui_title "УДАЛЕНИЕ ИЗ БЕЛОГО СПИСКА"
    printf ' Текущий список: %s\n\n' "$cur"
    printf 'Введите IP или подсеть для удаления: '
    read -r ip
    [[ -z "$ip" ]] && return 0

    new=""
    for t in $cur; do
        [[ "$t" == "$ip" ]] || new+="${new:+ }$t"
    done

    if [[ "$new" == "$cur" ]]; then
        ui_warn "Не найдено: $ip"
        return 0
    fi

    if [[ -z "$new" ]]; then
        remove_main_setting ignoreip
    else
        write_main_setting ignoreip "$new"
    fi
    reload_fail2ban
    ui_ok "Удалено: $ip"
}

whitelist_clear() {
    local ans

    printf 'Очистить добавленные адреса? [y/N]: '
    read_line ans
    [[ "$ans" == "y" || "$ans" == "Y" ]] || { ui_info "Отменено"; return 0; }

    remove_main_setting ignoreip
    reload_fail2ban
    ui_ok "Свой белый список очищен"
}

whitelist_menu() {
    local choice

    while true; do
        ui_title "БЕЛЫЙ СПИСОК (IGNOREIP)"
        ui_item 1 "Показать список"
        ui_item 2 "Добавить IP"
        ui_item 3 "Удалить IP"
        ui_item 4 "Очистить добавленные"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 4
        read_line choice

        case "$choice" in
            1) whitelist_show ;;
            2) whitelist_ip; ui_pause ;;
            3) whitelist_remove; ui_pause ;;
            4) whitelist_clear; ui_pause ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── Ручной бан ───────────────
ban_ip() {
    local ip jail

    choose_jail || return 0
    jail=$CHOOSEN_JAIL

    ui_title "БАН IP — $jail"
    printf 'Введите IP для блокировки: '
    read -r ip
    [[ -z "$ip" ]] && return 0

    if fail2ban-client set "$jail" banip "$ip" >/dev/null 2>&1; then
        ui_ok "Забанен $ip в $jail"
    else
        ui_err "Не удалось забанить $ip"
    fi
}

# ─────────────── Тест фильтра ───────────────
regex_test() {
    local jail filter log ans out nmatched nmissed nrules

    while true; do
        ui_title "ТЕСТ ФИЛЬТРА ПО ЛОГУ"
        printf ' Проверяет, ловит ли правило фильтра строки из лога.\n'
        printf ' Ничего не банит и не меняет.\n\n'

        choose_jail || return 0
        jail=$CHOOSEN_JAIL

        # фильтр обычно называется как jail
        filter=$jail
        if [[ ! -f "/etc/fail2ban/filter.d/$filter.conf" ]]; then
            filter=$(ls -1 /etc/fail2ban/filter.d/ 2>/dev/null | sed 's/\.conf$//' | grep -x "$jail")
            [[ -z "$filter" ]] && filter=$jail
        fi

        # лог берём из настроек jail, если он файловый
        log=$(fail2ban-client get "$jail" logpath 2>/dev/null | grep -oE '/[^[:space:]]+' | head -1)

        ui_title "ТЕСТ: $jail"
        printf ' Фильтр: %s\n' "$filter"

        if [[ -n "$log" ]]; then
            printf ' Лог: %s\n\n' "$log"
            printf 'Enter — этот лог, или введите другой путь: '
            read_line ans
            [[ -n "$ans" ]] && log=$ans
        else
            printf ' Лог: журнал systemd\n\n'
            printf 'Enter — проверить журнал, или введите путь к файлу: '
            read_line ans
            log=${ans:-systemd-journal}
        fi

        if [[ "$log" != "systemd-journal" && ! -r "$log" ]]; then
            ui_err "Файл не найден или нет доступа: $log"
            ui_pause
            continue
        fi

        ui_info "Проверка..."
        out=$(fail2ban-regex "$log" "$filter" 2>&1)

        nmatched=$(printf '%s\n' "$out" | sed -n 's/.*, \([0-9]*\) matched,.*/\1/p' | head -1)
        nmissed=$(printf '%s\n' "$out" | sed -n 's/.*matched, \([0-9]*\) missed.*/\1/p' | head -1)

        ui_title "РЕЗУЛЬТАТ: $filter"
        printf ' Совпало строк: %s\n' "${nmatched:-0}"
        printf ' Не совпало:    %s\n' "${nmissed:-0}"
        printf '\n'

        if [[ "${nmatched:-0}" == "0" ]]; then
            printf ' %sПравило не поймало ни одной строки.%s\n' "$RED" "$NC"
            printf ' Фильтр не подходит к этому логу или формат изменился.\n'
        else
            nrules=$(printf '%s\n' "$out" | grep -cE '^\| +[0-9]+\) \[')
            printf ' %sПравило работает.%s Сработавших выражений: %s\n' "$GREEN" "$NC" "${nrules:-1}"
        fi

        ui_pause
    done
}

# ─────────────── Последние события ───────────────
events_menu() {
    local choice

    while true; do
        ui_title "ПОСЛЕДНИЕ СОБЫТИЯ"
        ui_item 1 "Журнал fail2ban (50 строк)"
        ui_item 2 "Только ошибки"
        ui_item 3 "Файл /var/log/fail2ban.log"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 3
        read_line choice

        case "$choice" in
            1)
                ui_title "ЖУРНАЛ FAIL2BAN"
                journalctl -u fail2ban -n 50 --no-pager 2>/dev/null | tail -50
                ui_pause
                ;;
            2)
                ui_title "ОШИБКИ FAIL2BAN"
                journalctl -u fail2ban -p err -n 50 --no-pager 2>/dev/null | tail -50
                ui_pause
                ;;
            3)
                ui_title "FAIL2BAN.LOG"
                tail -50 /var/log/fail2ban.log 2>/dev/null
                ui_pause
                ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── Бэкап конфигурации ───────────────
F2B_BACKUP_DIR="/root/fail2ban-backups"

backup_create() {
    local ts file

    ts=$(date +%Y%m%d-%H%M%S)
    mkdir -p "$F2B_BACKUP_DIR"
    file="$F2B_BACKUP_DIR/fail2ban-$ts.tar.gz"

    tar czf "$file" -C / \
        etc/fail2ban/jail.local \
        etc/fail2ban/jail.d \
        etc/fail2ban/filter.d 2>/dev/null

    if [[ -s "$file" ]]; then
        ui_ok "Создан: $file"
        printf ' Размер: %s\n' "$(du -h "$file" | cut -f1)"
    else
        ui_err "Не удалось создать архив"
    fi
}

backup_restore() {
    local -a files
    local i choice f ans

    mapfile -t files < <(ls -1t "$F2B_BACKUP_DIR"/*.tar.gz 2>/dev/null)
    if [[ ${#files[@]} -eq 0 ]]; then
        ui_warn "Архивов нет"
        ui_pause
        return 0
    fi

    ui_title "ВОССТАНОВЛЕНИЕ КОНФИГУРАЦИИ"
    for i in "${!files[@]}"; do
        ui_item $((i + 1)) "$(basename "${files[$i]}")"
    done
    printf '\n'
    ui_item 0 "Назад"
    echo
    ui_ask ${#files[@]}
    read_line choice

    [[ "$choice" == "0" ]] && return 0
    [[ "$choice" =~ ^[0-9]+$ ]] || return 0
    (( choice <= ${#files[@]} )) || return 0

    f="${files[$((choice - 1))]}"
    printf '\nПерезаписать текущую конфигурацию из архива? [y/N]: '
    read_line ans
    [[ "$ans" == "y" || "$ans" == "Y" ]] || { ui_info "Отменено"; return 0; }

    if tar xzf "$f" -C /; then
        ui_ok "Конфигурация восстановлена"
        reload_fail2ban
    else
        ui_err "Не удалось распаковать архив"
    fi
    ui_pause
}

backup_menu() {
    local choice

    while true; do
        ui_title "БЭКАП КОНФИГУРАЦИИ"
        printf ' Сохраняются: jail.local, jail.d/, filter.d/\n'
        printf ' Каталог: %s\n\n' "$F2B_BACKUP_DIR"

        local n
        n=$(ls -1 "$F2B_BACKUP_DIR"/*.tar.gz 2>/dev/null | wc -l)
        printf ' Архивов: %s\n\n' "$n"

        ui_item 1 "Создать архив"
        ui_item 2 "Показать архивы"
        ui_item 3 "Восстановить из архива"
        printf '\n'
        ui_item 0 "Назад"
        echo
        ui_ask 3
        read_line choice

        case "$choice" in
            1) backup_create; ui_pause ;;
            2)
                ui_title "АРХИВЫ"
                ls -lh "$F2B_BACKUP_DIR"/*.tar.gz 2>/dev/null | awk '{print "  " $9 "  " $5}'
                ui_pause
                ;;
            3) backup_restore ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

show_menu() {
    ui_title "УПРАВЛЕНИЕ FAIL2BAN"

    if check_fail2ban; then
        printf ' fail2ban: %s\n' "${GREEN}✓ Установлен${NC}"
    else
        printf ' fail2ban: %s\n' "${RED}✗ Не установлен${NC}"
    fi

    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        printf ' Сервис: %s\n' "${GREEN}активен${NC}"
    else
        printf ' Сервис: %s\n' "${RED}не активен${NC}"
    fi

    show_firewall_status
    printf '\n──────────────────────────────────────────────────────\n'
    ui_item 1 "Установить"
    ui_item 2 "Основные настройки"
    ui_item 3 "Диагностика"
    ui_item 4 "Работа с фильтрами"
    ui_item 5 "Сервис"
    ui_item 6 "Просмотр статистики"
    ui_item 7 "Разблокировать IP"
    ui_item 8 "Белый список"
    ui_item 9 "Забанить IP"
    ui_item 10 "Последние события"
    ui_item 11 "Бэкап конфигурации"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 11
}

# Основной цикл программы
while true; do
    show_menu
    read_line choice

    case "$choice" in
        1)
            if check_fail2ban; then
                ui_warn "fail2ban уже установлен"
            else
                install_fail2ban
            fi
            ui_pause
            ;;
        2)
            if check_fail2ban; then settings_menu; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        3)
            diagnostics
            ;;
        4)
            if check_fail2ban; then filters_menu; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        5)
            if check_fail2ban; then service_menu; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        6)
            if check_fail2ban; then stats_menu; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        7)
            if check_fail2ban; then unban_menu; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        8)
            if check_fail2ban; then whitelist_menu; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        9)
            if check_fail2ban; then ban_ip; ui_pause; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        10)
            if check_fail2ban; then events_menu; else ui_err "fail2ban не установлен."; ui_pause; fi
            ;;
        11)
            backup_menu
            ;;
        0)
            exit 0
            ;;
        *)
            ui_err "Неверный выбор. Пожалуйста, выберите 0-11."
            ;;
    esac
done
