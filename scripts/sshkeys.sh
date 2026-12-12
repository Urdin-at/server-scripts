#!/bin/bash
# =============================================================================
# sshkeys.sh — управление авторизацией по SSH-ключам.
#
# Что делает:
#   - проверяет, работает ли вход по ключу (текущий, обычный пользователь и root);
#   - включает авторизацию по ключу (правит sshd_config, создаёт каталоги/ключи);
#   - выводит список зарегистрированных ключей;
#   - добавляет новый ключ (проверяет дубликаты);
#   - показывает ключи сервера, генерирует ключ сервера и устанавливает
#     его публичную часть на удалённый сервер.
#
# Настройки:
#   Вшитый ключ (пункт меню 6) — переменная embedded_key в функции
#   add_embedded_key(). По умолчанию там ЗАГЛУШКА
#   (REPLACE_WITH_YOUR_PUBLIC_KEY): впишите свой публичный ключ одной строкой,
#   иначе скрипт откажется добавлять его и подскажет, что заменить.
#   Пути стандартные: ~/.ssh/authorized_keys для пользователя и
#   /root/.ssh/authorized_keys для root — отдельных настроек не требуют.
#
#   Обычный пользователь для проверки в пункте 1 — переменная REGULAR_USER.
#   Пусто — определяется автоматически: SUDO_USER, иначе первый пользователь
#   с UID 1000–59999 и интерактивным shell.
#
# Требования: bash; права root для изменения настроек sshd и ключей root.
#
# Подключение: lib.sh — общая палитра, оформление меню и помощники.
#
# Автор: Urdin-at <urdin@yandex.ru>
# Версия: 1.0
# =============================================================================

# shellcheck disable=SC2034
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

# Определение обычного пользователя: настройка → SUDO_USER → первый UID 1000+
detect_regular_user() {
    if [[ -n "$REGULAR_USER" ]]; then
        printf '%s\n' "$REGULAR_USER"
        return 0
    fi
    if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        printf '%s\n' "$SUDO_USER"
        return 0
    fi
    awk -F: '$3 >= 1000 && $3 < 60000 && $7 !~ /(nologin|false)$/ {print $1; exit}' /etc/passwd
}

# Функция для проверки возможности доступа по SSH с авторизацией по ключу
check_ssh_key_auth() {
    local user=$1
    local ssh_dir="/home/$user/.ssh"
    if [[ "$user" == "root" ]]; then
        ssh_dir="/root/.ssh"
    fi

    if [[ -f "$ssh_dir/authorized_keys" ]]; then
        ui_ok "Авторизация по ключу для пользователя $user включена."
    else
        ui_warn "Авторизация по ключу для пользователя $user отключена."
    fi
}

# Функция для включения авторизации по ключу
enable_ssh_key_auth() {
    local user=$1
    local ssh_dir="/home/$user/.ssh"
    if [[ "$user" == "root" ]]; then
        ssh_dir="/root/.ssh"
    fi

    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"
    touch "$ssh_dir/authorized_keys"
    chmod 600 "$ssh_dir/authorized_keys"
    chown -R "$user:$user" "$ssh_dir"
    ui_ok "Авторизация по ключу для пользователя $user включена."
}

# Функция для вывода списка зарегистрированных ключей
list_authorized_keys() {
    local user=$1
    local ssh_dir="/home/$user/.ssh"
    if [[ "$user" == "root" ]]; then
        ssh_dir="/root/.ssh"
    fi

    if [[ -f "$ssh_dir/authorized_keys" ]]; then
        ui_info "Зарегистрированные ключи для пользователя $user:"
        awk 'NF { if (n++) print ""; print }' "$ssh_dir/authorized_keys"
    else
        ui_warn "Нет зарегистрированных ключей для пользователя $user."
    fi
}

# Функция для проверки дублирования ключа
is_key_duplicate() {
    local user=$1
    local key=$2
    local ssh_dir="/home/$user/.ssh"
    if [[ "$user" == "root" ]]; then
        ssh_dir="/root/.ssh"
    fi

    if [[ -f "$ssh_dir/authorized_keys" ]] && grep -Fxq "$key" "$ssh_dir/authorized_keys"; then
        return 0  # Ключ уже существует
    else
        return 1  # Ключ не найден
    fi
}

# Функция для добавления нового ключа
add_ssh_key() {
    local user=$1
    local ssh_dir="/home/$user/.ssh"
    if [[ "$user" == "root" ]]; then
        ssh_dir="/root/.ssh"
    fi

    local ssh_key
    ui_info "Введите новый SSH-ключ:"
    read -r ssh_key

    if is_key_duplicate "$user" "$ssh_key"; then
        ui_err "Ошибка: Этот ключ уже добавлен для пользователя $user."
    else
        printf '%s\n' "$ssh_key" >> "$ssh_dir/authorized_keys"
        ui_ok "Ключ добавлен для пользователя $user."
    fi
}



# Функция для добавления ключа, вшитого в скрипт (см. «Настройки» в шапке)
add_embedded_key() {
    local user=$1
    local ssh_dir="/home/$user/.ssh"
    if [[ "$user" == "root" ]]; then
        ssh_dir="/root/.ssh"
    fi

    # ЗАГЛУШКА: впишите сюда свой публичный SSH-ключ одной строкой
    # (содержимое файла ~/.ssh/id_ed25519.pub или аналогичного).
    local embedded_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI REPLACE_WITH_YOUR_PUBLIC_KEY your-name@example.com"

    if [[ "$embedded_key" == *REPLACE_WITH_YOUR_PUBLIC_KEY* ]]; then
        ui_err "Ключ не задан: впишите свой публичный ключ в переменную embedded_key"
        ui_info "Функция add_embedded_key(), строка с REPLACE_WITH_YOUR_PUBLIC_KEY"
        return 1
    fi

    if is_key_duplicate "$user" "$embedded_key"; then
        ui_err "Ошибка: Вшитый ключ уже добавлен для пользователя $user."
    else
        printf '%s\n' "$embedded_key" >> "$ssh_dir/authorized_keys"
        ui_ok "Вшитый ключ добавлен для пользователя $user."
    fi
}

# Просмотр ключей сервера (host keys)
show_host_keys() {
    local pub found=0
    for pub in /etc/ssh/ssh_host_*_key.pub; do
        [[ -f "$pub" ]] || continue
        found=1
        ui_kv "Файл" "$pub"
        printf '   %s\n' "$(cat "$pub")"
    done
    [[ $found -eq 0 ]] && ui_warn "Ключи сервера не найдены (/etc/ssh/ssh_host_*_key.pub)."
}

# Генерация ключа сервера (ed25519)
generate_host_key() {
    local key="/etc/ssh/ssh_host_ed25519_key"

    if [[ -f "$key" ]]; then
        ui_warn "Ключ сервера уже существует: $key"
        ui_info "Перегенерация изменит отпечаток — клиенты получат предупреждение."
        printf '\n'
        ui_item 1 "Да, перегенерировать"
        ui_item 2 "Нет"
        echo
        ui_ask 2
        local ans
        read -r ans
        if [[ "$ans" != "1" ]]; then
            ui_info "Отменено."
            return 0
        fi
    fi

    ui_info "Генерация ключа ed25519..."
    if ssh-keygen -t ed25519 -f "$key" -N "" -C "root@$(hostname)"; then
        chmod 600 "$key"
        chmod 644 "$key.pub"
        ui_ok "Ключ сервера создан:"
        ui_kv "Приватный" "$key"
        ui_kv "Публичный" "$key.pub"
    else
        ui_err "Ошибка генерации ключа."
    fi
}

# Установка публичного ключа сервера на удалённый сервер
install_host_key_remote() {
    local pub="/etc/ssh/ssh_host_ed25519_key.pub"
    local target port

    if [[ ! -f "$pub" ]]; then
        ui_err "Публичный ключ сервера не найден: $pub"
        ui_info "Сначала сгенерируйте ключ (пункт 8)."
        return 1
    fi

    ui_info "Куда установить ключ (user@host):"
    read -r target
    if [[ -z "$target" ]]; then
        ui_err "Адрес не задан."
        return 1
    fi

    ui_info "Порт [22]:"
    read -r port
    port=${port:-22}

    ui_info "Установка ключа на $target (порт $port)..."
    if command -v ssh-copy-id >/dev/null 2>&1; then
        ssh-copy-id -i "$pub" -p "$port" "$target" || { ui_err "Не удалось установить ключ."; return 1; }
    else
        ssh -p "$port" "$target" 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys' < "$pub" \
            || { ui_err "Не удалось установить ключ."; return 1; }
    fi

    if ssh -p "$port" -o BatchMode=yes -o ConnectTimeout=8 "$target" 'true' >/dev/null 2>&1; then
        ui_ok "Ключ установлен, вход по ключу работает."
    else
        ui_warn "Ключ отправлен, но проверка входа не прошла."
    fi
}

# Основное меню
while true; do
    ui_title "УПРАВЛЕНИЕ SSH-КЛЮЧАМИ"
    ui_item 1 "Проверить возможность доступа по SSH с авторизацией по ключу"
    ui_item 2 "Включить авторизацию по ключу для обычного пользователя"
    ui_item 3 "Включить авторизацию по ключу для root пользователя"
    ui_item 4 "Вывести список зарегистрированных ключей"
    ui_item 5 "Добавить новый ключ"
    ui_item 6 "Добавить вшитый ключ (задан в настройках скрипта)"
    ui_item 7 "Просмотреть ключи сервера"
    ui_item 8 "Сгенерировать ключ сервера"
    ui_item 9 "Установить ключ сервера на удалённый сервер"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 9
    read -r choice

    case "$choice" in
        1)
            clear 2>/dev/null || true
            CUR_USER=$(whoami)
            check_ssh_key_auth "$CUR_USER"
            REG_USER=$(detect_regular_user)
            if [[ -z "$REG_USER" ]]; then
                ui_warn "Обычный пользователь не найден."
            elif [[ "$REG_USER" != "$CUR_USER" ]]; then
                check_ssh_key_auth "$REG_USER"
            fi
            [[ "$CUR_USER" != "root" ]] && check_ssh_key_auth "root"
            ui_pause
            ;;
        2)
            enable_ssh_key_auth "$(whoami)"
            ui_pause
            ;;
        3)
            enable_ssh_key_auth "root"
            ui_pause
            ;;
        4)
            clear 2>/dev/null || true
            CUR_USER=$(whoami)
            list_authorized_keys "$CUR_USER"
            [[ "$CUR_USER" != "root" ]] && list_authorized_keys "root"
            ui_pause
            ;;
        5)
            add_ssh_key "$(whoami)"
            ui_pause
            ;;
        6)
            add_embedded_key "$(whoami)"
            ui_pause
            ;;
        7)
            clear 2>/dev/null || true
            show_host_keys
            ui_pause
            ;;
        8)
            clear 2>/dev/null || true
            generate_host_key
            ui_pause
            ;;
        9)
            clear 2>/dev/null || true
            install_host_key_remote
            ui_pause
            ;;
        0)
            ui_ok "Выход из программы."
            break
            ;;
        *)
            ui_err "Неверный выбор. Попробуйте снова."
            ;;
    esac
done
