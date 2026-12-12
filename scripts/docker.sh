#!/bin/bash
# =============================================================================
# docker.sh — обслуживание Docker: контейнеры, образы, тома, очистка.
#
# Меню:
#   1. Обзор — версия, состояние демона, счётчики и занятое место;
#   2. Контейнеры — список и действия: старт, стоп, перезапуск, логи;
#   3. Образы — список и удаление;
#   4. Тома и сети — список, удаление неиспользуемых томов;
#   5. Очистка — prune по категориям с подтверждением;
#   6. Compose — проекты, статус, логи, up/down.
#
# Настройки: не требуются. Удаляющие действия выполняются с подтверждением.
#
# Требования: bash; docker (или docker-compose v2). root или член группы docker.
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

check_docker() {
    if ! command -v docker &>/dev/null; then
        ui_title "DOCKER"
        ui_err "Docker не установлен"
        ui_info "Установка: apt install docker.io  (или docker-ce из репозитория Docker)"
        ui_pause
        return 1
    fi
    if ! docker info &>/dev/null; then
        ui_title "DOCKER"
        ui_err "Демон Docker недоступен"
        ui_info "Проверьте: systemctl status docker"
        ui_info "Если вы не root — добавьте пользователя в группу docker"
        ui_pause
        return 1
    fi
    return 0
}

# Список контейнеров в массив
load_containers() {
    CONTAINERS=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && CONTAINERS+=("$line")
    done < <(docker ps -a --format '{{.ID}}|{{.Names}}|{{.Status}}|{{.Image}}' 2>/dev/null)
}

choose_container() {
    local i choice

    load_containers
    if [[ ${#CONTAINERS[@]} -eq 0 ]]; then
        ui_warn "Контейнеров нет"
        return 1
    fi

    for i in "${!CONTAINERS[@]}"; do
        IFS='|' read -r id name status image <<< "${CONTAINERS[$i]}"
        printf ' %s%2d)%s %-20s %-28s %s\n' "$GREEN" "$((i + 1))" "$NC" "$name" "$status" "$image"
    done
    printf ' %s 0)%s Назад\n' "$GREEN" "$NC"
    echo
    printf '%s' "${GREEN}Выберите контейнер [0-${#CONTAINERS[@]}]: ${NC}"
    read -r choice

    [[ "$choice" == "0" || -z "$choice" ]] && return 1
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#CONTAINERS[@]} )); then
        ui_err "Неверный выбор"
        return 1
    fi

    IFS='|' read -r _ SEL_NAME _ _ <<< "${CONTAINERS[$((choice - 1))]}"
    return 0
}

# ─────────────── 1. Обзор ───────────────
show_overview() {
    local ver running total images

    check_docker || return 1
    ui_title "DOCKER: ОБЗОР"

    ver=$(docker version --format '{{.Server.Version}}' 2>/dev/null)
    ui_kv "Версия сервера" "${ver:-неизвестно}"

    running=$(docker ps -q 2>/dev/null | wc -l)
    total=$(docker ps -aq 2>/dev/null | wc -l)
    images=$(docker images -q 2>/dev/null | wc -l)
    ui_kv "Контейнеры" "запущено $running из $total"
    ui_kv "Образы" "$images"
    ui_kv "Тома" "$(docker volume ls -q 2>/dev/null | wc -l)"
    ui_kv "Сети" "$(docker network ls -q 2>/dev/null | wc -l)"

    echo
    ui_info "Занятое место:"
    docker system df 2>/dev/null | sed 's/^/  /'
    ui_pause
}

# ─────────────── 2. Контейнеры ───────────────
show_containers() {
    local choice

    check_docker || return 1
    ui_title "КОНТЕЙНЕРЫ"

    load_containers
    if [[ ${#CONTAINERS[@]} -eq 0 ]]; then
        ui_warn "Контейнеров нет"
        ui_pause
        return 0
    fi

    printf '%s\n' "${CYAN}$(printf '%-20s' 'ИМЯ') $(printf '%-32s' 'СОСТОЯНИЕ') ОБРАЗ${NC}"
    while IFS='|' read -r id name status image; do
        printf '%-20s %-32s %s\n' "$name" "$status" "$image"
    done < <(printf '%s\n' "${CONTAINERS[@]}")

    echo
    ui_item 1 "Запустить"
    ui_item 2 "Остановить"
    ui_item 3 "Перезапустить"
    ui_item 4 "Логи"
    ui_item 5 "Удалить"
    ui_item 0 "Назад"
    echo
    ui_ask 5
    read -r choice
    [[ "$choice" == "0" || -z "$choice" ]] && return 0

    choose_container || { ui_pause; return 0; }

    case "$choice" in
        1)
            docker start "$SEL_NAME" >/dev/null 2>&1 && ui_ok "Запущен: $SEL_NAME" || ui_err "Ошибка запуска"
            ;;
        2)
            docker stop "$SEL_NAME" >/dev/null 2>&1 && ui_ok "Остановлен: $SEL_NAME" || ui_err "Ошибка остановки"
            ;;
        3)
            docker restart "$SEL_NAME" >/dev/null 2>&1 && ui_ok "Перезапущен: $SEL_NAME" || ui_err "Ошибка перезапуска"
            ;;
        4)
            ui_title "ЛОГИ: $SEL_NAME"
            docker logs --tail 40 "$SEL_NAME" 2>&1 | sed 's/^/  /'
            ;;
        5)
            if confirm "Удалить контейнер $SEL_NAME? Данные в томах сохранятся."; then
                docker rm -f "$SEL_NAME" >/dev/null 2>&1 && ui_ok "Удалён: $SEL_NAME" || ui_err "Ошибка удаления"
            fi
            ;;
    esac
    ui_pause
}

# ─────────────── 3. Образы ───────────────
show_images() {
    local data choice line i
    local -a imgs=()

    check_docker || return 1
    ui_title "ОБРАЗЫ"

    data=$(docker images --format '{{.Repository}}:{{.Tag}}|{{.ID}}|{{.Size}}' 2>/dev/null)
    if [[ -z "$data" ]]; then
        ui_warn "Образов нет"
        ui_pause
        return 0
    fi

    i=0
    while IFS= read -r line; do
        imgs+=("$line")
        i=$((i + 1))
        IFS='|' read -r name id size <<< "$line"
        printf ' %s%2d)%s %-40s %-8s %s\n' "$GREEN" "$i" "$NC" "$name" "$size" "$id"
    done <<< "$data"

    echo
    ui_item 1 "Удалить образ"
    ui_item 0 "Назад"
    echo
    ui_ask 1
    read -r choice
    [[ "$choice" == "0" || -z "$choice" ]] && return 0

    printf '%s' "${GREEN}Номер образа [0-${#imgs[@]}]: ${NC}"
    read -r i
    if ! [[ "$i" =~ ^[0-9]+$ ]] || (( i < 1 || i > ${#imgs[@]} )); then
        ui_err "Неверный выбор"
        ui_pause
        return 1
    fi

    IFS='|' read -r name id size <<< "${imgs[$((i - 1))]}"
    if confirm "Удалить образ $name ($size)?"; then
        if docker rmi "$id" >/dev/null 2>&1; then
            ui_ok "Удалён: $name"
        else
            ui_err "Не удалось: образ используется контейнером"
        fi
    fi
    ui_pause
}

# ─────────────── 4. Тома и сети ───────────────
show_volumes() {
    local choice

    check_docker || return 1
    ui_title "ТОМА И СЕТИ"

    ui_info "Тома:"
    docker volume ls 2>/dev/null | sed 's/^/  /'
    echo
    ui_info "Сети:"
    docker network ls 2>/dev/null | sed 's/^/  /'

    echo
    ui_item 1 "Удалить неиспользуемые тома"
    ui_item 0 "Назад"
    echo
    ui_ask 1
    read -r choice
    [[ "$choice" == "0" || -z "$choice" ]] && return 0

    if confirm "Удалить все тома, не используемые контейнерами?"; then
        docker volume prune -f 2>&1 | sed 's/^/  /'
        ui_ok "Готово"
    fi
    ui_pause
}

# ─────────────── 5. Очистка ───────────────
cleanup_menu() {
    local choice

    check_docker || return 1

    while true; do
        ui_title "ОЧИСТКА"
        ui_info "Занято сейчас:"
        docker system df 2>/dev/null | sed 's/^/  /'
        echo
        ui_item 1 "Остановленные контейнеры"
        ui_item 2 "Неиспользуемые образы (все)"
        ui_item 3 "Неиспользуемые тома"
        ui_item 4 "Кэш сборки"
        ui_item 5 "Всё неиспользуемое (system prune -a)"
        ui_item 0 "Назад"
        echo
        ui_ask 5
        read -r choice

        case "$choice" in
            1)
                confirm "Удалить остановленные контейнеры?" || continue
                docker container prune -f 2>&1 | sed 's/^/  /'
                ;;
            2)
                confirm "Удалить все образы, не используемые контейнерами?" || continue
                docker image prune -a -f 2>&1 | sed 's/^/  /'
                ;;
            3)
                confirm "Удалить неиспользуемые тома? Данные будут потеряны." || continue
                docker volume prune -f 2>&1 | sed 's/^/  /'
                ;;
            4)
                confirm "Очистить кэш сборки?" || continue
                docker builder prune -f 2>&1 | sed 's/^/  /'
                ;;
            5)
                confirm "Удалить все остановленные контейнеры, неиспользуемые образы и сети?" || continue
                docker system prune -a -f 2>&1 | sed 's/^/  /'
                ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1; continue ;;
        esac
        ui_pause
    done
}

# ─────────────── 6. Compose ───────────────
compose_menu() {
    local choice dir

    check_docker || return 1

    if docker compose version &>/dev/null; then
        COMPOSE="docker compose"
    elif command -v docker-compose &>/dev/null; then
        COMPOSE="docker-compose"
    else
        ui_title "COMPOSE"
        ui_warn "Docker Compose не установлен"
        ui_pause
        return 0
    fi

    while true; do
        ui_title "COMPOSE"
        if ! $COMPOSE ls 2>/dev/null | sed 's/^/  /'; then
            ui_warn "  проектов не найдено"
        fi
        echo
        ui_item 1 "Статус проекта"
        ui_item 2 "Логи проекта"
        ui_item 3 "Запустить (up -d)"
        ui_item 4 "Остановить (down)"
        ui_item 0 "Назад"
        echo
        ui_ask 4
        read -r choice
        [[ "$choice" == "0" || -z "$choice" ]] && return 0

        printf '%s' "${GREEN}Каталог проекта (где docker-compose.yml) [Enter — текущий]: ${NC}"
        read -r dir
        dir=${dir:-.}
        if [[ ! -f "$dir/docker-compose.yml" && ! -f "$dir/compose.yml" ]]; then
            ui_err "Файл compose не найден в $dir"
            ui_pause
            continue
        fi

        case "$choice" in
            1) ( cd "$dir" && $COMPOSE ps ) 2>&1 | sed 's/^/  /'; ui_pause ;;
            2) ( cd "$dir" && $COMPOSE logs --tail 40 ) 2>&1 | sed 's/^/  /'; ui_pause ;;
            3) ( cd "$dir" && $COMPOSE up -d ) 2>&1 | sed 's/^/  /'; ui_pause ;;
            4)
                if confirm "Остановить и удалить контейнеры проекта в $dir?"; then
                    ( cd "$dir" && $COMPOSE down ) 2>&1 | sed 's/^/  /'
                    ui_pause
                fi
                ;;
        esac
    done
}

# ─────────────── Основной цикл ───────────────
while true; do
    ui_title "DOCKER"
    ui_item 1 "Обзор"
    ui_item 2 "Контейнеры"
    ui_item 3 "Образы"
    ui_item 4 "Тома и сети"
    ui_item 5 "Очистка"
    ui_item 6 "Compose"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 6
    read -r choice

    case "$choice" in
        1) show_overview ;;
        2) show_containers ;;
        3) show_images ;;
        4) show_volumes ;;
        5) cleanup_menu ;;
        6) compose_menu ;;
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
