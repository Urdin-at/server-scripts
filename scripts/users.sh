#!/bin/bash
# =============================================================================
# users.sh — управление пользователями Linux-хоста.
#
# Меню:
#   1. Список пользователей — UID, домашний каталог, оболочка, статус пароля;
#   2. Создать пользователя — имя, sudo, SSH-ключ, пароль;
#   3. Заблокировать / разблокировать — usermod -L / -U;
#   4. Пароль и срок действия — passwd и chage;
#   5. Группы и sudo — состав групп, добавление в группу;
#   6. Последние входы — last.
#
# Настройки: не требуются. Изменяющие действия выполняются с подтверждением.
#
# Требования: bash; useradd, usermod, passwd, chage; root.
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

# Список обычных пользователей (UID 1000+)
load_users() {
    USERS=()
    while IFS= read -r u; do
        USERS+=("$u")
    done < <(awk -F: '$3>=1000 && $3<65534 {print $1}' /etc/passwd | sort)
}

# Меню выбора пользователя; 0 — назад
choose_user() {
    local i choice

    load_users
    if [[ ${#USERS[@]} -eq 0 ]]; then
        ui_warn "Обычных пользователей нет"
        return 1
    fi

    ui_info "Пользователи:"
    for i in "${!USERS[@]}"; do
        printf ' %s%2d)%s %s\n' "$GREEN" "$((i + 1))" "$NC" "${USERS[$i]}"
    done
    printf ' %s 0)%s Назад\n' "$GREEN" "$NC"
    echo
    printf '%s' "${GREEN}Выберите пользователя [0-${#USERS[@]}]: ${NC}"
    read -r choice

    [[ "$choice" == "0" || -z "$choice" ]] && return 1
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#USERS[@]} )); then
        ui_err "Неверный выбор"
        return 1
    fi

    SELECTED_USER=${USERS[$((choice - 1))]}
    return 0
}

# ─────────────── 1. Список ───────────────
list_users() {
    local uid user home shell status

    ui_title "ПОЛЬЗОВАТЕЛИ"

    printf '%s\n' "${CYAN}$(printf '%-16s' 'ПОЛЬЗОВАТЕЛЬ') $(printf '%-6s' 'UID') $(printf '%-8s' 'ПАРОЛЬ') $(printf '%-22s' 'ДОМАШНИЙ КАТАЛОГ') ОБОЛОЧКА${NC}"
    while IFS=: read -r user _ uid _ _ home shell; do
        [[ "$uid" -ge 1000 && "$uid" -lt 65534 ]] || continue
        status=$(passwd -S "$user" 2>/dev/null | awk '{print $2}')
        case "$status" in
            P) status="задан" ;;
            L) status="${RED}заблокирован${NC}" ;;
            NP) status="${RED}пустой${NC}" ;;
            *) status="${status:-—}" ;;
        esac
        printf '%-16s %-6s %-8b %-22s %s\n' "$user" "$uid" "$status" "$home" "$shell"
    done < /etc/passwd

    echo
    ui_info "Всего обычных пользователей: $(awk -F: '$3>=1000 && $3<65534' /etc/passwd | wc -l)"
    ui_info "В группе sudo: $(getent group sudo | cut -d: -f4 | tr ',' ' ' | sed 's/^$/ — /')"
    ui_pause
}

# ─────────────── 2. Создать ───────────────
create_user() {
    local name home shell sudo_choice key_choice pass_choice key

    ui_title "СОЗДАНИЕ ПОЛЬЗОВАТЕЛЯ"

    printf '%s' "${GREEN}Имя пользователя: ${NC}"
    read -r name
    name=${name// /}
    [[ -z "$name" ]] && return 0
    if ! [[ "$name" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        ui_err "Недопустимое имя. Разрешены строчные буквы, цифры, _ и -"
        ui_pause
        return 1
    fi
    if id "$name" &>/dev/null; then
        ui_err "Пользователь $name уже существует"
        ui_pause
        return 1
    fi

    home="/home/$name"
    shell="/bin/bash"

    printf '\n%s\n' "${CYAN}Добавить в группу sudo?${NC}"
    printf ' %s1)%s Да\n' "$GREEN" "$NC"
    printf ' %s2)%s Нет\n' "$GREEN" "$NC"
    printf '%s' "${GREEN}Выберите пункт [1-2]: ${NC}"
    read -r sudo_choice

    printf '\n%s\n' "${CYAN}Добавить SSH-ключ?${NC}"
    printf ' %s1)%s Да\n' "$GREEN" "$NC"
    printf ' %s2)%s Нет\n' "$GREEN" "$NC"
    printf '%s' "${GREEN}Выберите пункт [1-2]: ${NC}"
    read -r key_choice

    key=""
    if [[ "$key_choice" == "1" ]]; then
        printf '%s' "${GREEN}Публичный ключ (ssh-ed25519/ssh-rsa ...): ${NC}"
        read -r key
        if [[ ! "$key" =~ ^(ssh-|ecdsa-) ]]; then
            ui_err "Это не похоже на публичный ключ"
            ui_pause
            return 1
        fi
    fi

    printf '\n%s\n' "${CYAN}Задать пароль сейчас?${NC}"
    printf ' %s1)%s Да (ввод вручную)\n' "$GREEN" "$NC"
    printf ' %s2)%s Нет (вход только по ключу)\n' "$GREEN" "$NC"
    printf '%s' "${GREEN}Выберите пункт [1-2]: ${NC}"
    read -r pass_choice

    echo
    ui_info "Будет создано:"
    ui_kv "Имя" "$name"
    ui_kv "Домашний каталог" "$home"
    ui_kv "Оболочка" "$shell"
    ui_kv "Sudo" "$([[ "$sudo_choice" == "1" ]] && echo да || echo нет)"
    ui_kv "SSH-ключ" "$([[ -n "$key" ]] && echo да || echo нет)"

    if ! confirm "Создать пользователя?"; then
        return 0
    fi

    if ! useradd -m -s "$shell" "$name" 2>&1; then
        ui_err "Не удалось создать пользователя"
        ui_pause
        return 1
    fi

    if [[ "$sudo_choice" == "1" ]]; then
        usermod -aG sudo "$name" 2>/dev/null || ui_warn "Группа sudo не найдена"
    fi

    if [[ -n "$key" ]]; then
        install -d -m 700 -o "$name" -g "$name" "$home/.ssh"
        printf '%s\n' "$key" > "$home/.ssh/authorized_keys"
        chown "$name:$name" "$home/.ssh/authorized_keys"
        chmod 600 "$home/.ssh/authorized_keys"
    fi

    ui_ok "Пользователь $name создан"

    if [[ "$pass_choice" == "1" ]]; then
        echo
        passwd "$name"
    fi
    ui_pause
}

# ─────────────── 3. Блокировка ───────────────
lock_menu() {
    local choice status

    ui_title "БЛОКИРОВКА И РАЗБЛОКИРОВКА"

    choose_user || { ui_pause; return 0; }
    status=$(passwd -S "$SELECTED_USER" 2>/dev/null | awk '{print $2}')

    ui_kv "Пользователь" "$SELECTED_USER"
    ui_kv "Статус" "$([[ "$status" == "L" ]] && echo "заблокирован" || echo "активен")"
    echo
    if [[ "$status" == "L" ]]; then
        if confirm "Разблокировать $SELECTED_USER?"; then
            local out new_status
            out=$(usermod -U "$SELECTED_USER" 2>&1)
            new_status=$(passwd -S "$SELECTED_USER" 2>/dev/null | awk '{print $2}')
            if [[ "$new_status" == "L" ]]; then
                ui_warn "Разблокировать не удалось: у пользователя нет пароля."
                ui_info "Задайте пароль в пункте 4 — после этого блокировка снимется."
                [[ -n "$out" ]] && printf '%s\n' "$out" | sed 's/^/  /'
            else
                ui_ok "Разблокирован"
            fi
        fi
    else
        if confirm "Заблокировать $SELECTED_USER?"; then
            if usermod -L "$SELECTED_USER" 2>&1; then
                ui_ok "Заблокирован"
            else
                ui_err "Не удалось заблокировать"
            fi
        fi
    fi
    ui_pause
}

# ─────────────── 4. Пароль и срок ───────────────
password_menu() {
    local choice days

    ui_title "ПАРОЛЬ И СРОК ДЕЙСТВИЯ"

    choose_user || { ui_pause; return 0; }
    while true; do
        ui_title "ПАРОЛЬ: $SELECTED_USER"
        ui_item 1 "Сменить пароль"
        ui_item 2 "Срок действия пароля"
        ui_item 3 "Показать данные учётной записи"
        ui_item 0 "Назад"
        echo
        ui_ask 3
        read -r choice

        case "$choice" in
            1) passwd "$SELECTED_USER"; ui_pause ;;
            2)
                printf '%s' "${GREEN}Максимальный срок пароля в днях [Enter — 90]: ${NC}"
                read -r days
                days=${days:-90}
                if [[ "$days" =~ ^[0-9]+$ ]]; then
                    chage -M "$days" "$SELECTED_USER" && ui_ok "Срок: $days дней"
                else
                    ui_err "Нужно целое число"
                fi
                ui_pause
                ;;
            3) chage -l "$SELECTED_USER"; ui_pause ;;
            0) return 0 ;;
            *) ui_err "Неверный выбор"; sleep 1 ;;
        esac
    done
}

# ─────────────── 5. Группы ───────────────
groups_menu() {
    local choice group groups

    ui_title "ГРУППЫ И SUDO"

    choose_user || { ui_pause; return 0; }
    groups=$(id -nG "$SELECTED_USER" 2>/dev/null)
    ui_kv "Пользователь" "$SELECTED_USER"
    ui_kv "Группы" "$groups"
    echo

    ui_item 1 "Добавить в группу"
    ui_item 2 "Убрать из группы"
    ui_item 0 "Назад"
    echo
    ui_ask 2
    read -r choice

    case "$choice" in
        1)
            printf '%s' "${GREEN}Имя группы: ${NC}"
            read -r group
            if [[ -n "$group" ]] && getent group "$group" &>/dev/null; then
                usermod -aG "$group" "$SELECTED_USER" && ui_ok "Добавлен в $group"
            else
                ui_err "Группа не найдена"
            fi
            ;;
        2)
            if [[ "$groups" == *" sudo"* || "$groups" == "sudo"* ]]; then
                if confirm "Убрать $SELECTED_USER из sudo?"; then
                    gpasswd -d "$SELECTED_USER" sudo >/dev/null 2>&1 && ui_ok "Удалён из sudo"
                fi
            else
                ui_warn "Пользователь не входит в sudo"
            fi
            ;;
        0) return 0 ;;
        *) ui_err "Неверный выбор" ;;
    esac
    ui_pause
}

# ─────────────── 6. Входы ───────────────
show_logins() {
    ui_title "ПОСЛЕДНИЕ ВХОДЫ"

    if ! command -v last &>/dev/null; then
        ui_warn "Команда last не найдена"
        ui_pause
        return 0
    fi

    ui_info "Успешные входы (10):"
    last -n 10 2>/dev/null | head -10 | sed 's/^/  /'

    echo
    ui_info "Неудачные попытки:"
    if command -v lastb &>/dev/null; then
        lastb -n 10 2>/dev/null | head -10 | sed 's/^/  /'
    else
        journalctl -u ssh -g 'Failed password' -n 10 --no-pager 2>/dev/null | sed 's/^/  /' \
            || printf '  нет данных\n'
    fi
    ui_pause
}

# ─────────────── Основной цикл ───────────────
while true; do
    ui_title "УПРАВЛЕНИЕ ПОЛЬЗОВАТЕЛЯМИ"
    ui_item 1 "Список пользователей"
    ui_item 2 "Создать пользователя"
    ui_item 3 "Заблокировать / разблокировать"
    ui_item 4 "Пароль и срок действия"
    ui_item 5 "Группы и sudo"
    ui_item 6 "Последние входы"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 6
    read -r choice

    case "$choice" in
        1) list_users ;;
        2) create_user ;;
        3) lock_menu ;;
        4) password_menu ;;
        5) groups_menu ;;
        6) show_logins ;;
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
