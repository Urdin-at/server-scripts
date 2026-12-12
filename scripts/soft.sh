#!/bin/bash
# =============================================================================
# soft.sh — установка базового набора программ.
#
# Что делает:
#   - определяет пакетный менеджер (apt / yum / dnf);
#   - обновляет список пакетов и ставит программы из набора PROGRAMS
#     либо из списка, введённого вручную.
#
# Настройки:
#   PROGRAMS=(...) — список устанавливаемых программ (ниже в файле).
#   По умолчанию: curl, mc, ncdu, htop, bat, ripgrep, btop.
#
# Требования: bash; права root (установка пакетов), доступ в интернет/репозитории.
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

# Описание скрипта
ui_title "УСТАНОВКА ПРОГРАММ"
ui_info "Скрипт для установки программ на Linux системы"
ui_info "Скрипт автоматически определяет тип пакетного менеджера"
ui_info "(apt, yum или dnf) и устанавливает набор программ из списка."
ui_info "Список программ: curl, mc, ncdu, htop, bat, ripgrep, btop."
ui_pause

# Список программ для установки
PROGRAMS=("curl" "mc" "ncdu" "htop" "bat" "ripgrep" "btop")

# Определение типа пакетного менеджера
if command -v apt &> /dev/null; then
    UPDATE_CMD=(apt update)
    INSTALL_CMD=(apt install -y)
elif command -v yum &> /dev/null; then
    UPDATE_CMD=(yum check-update)
    INSTALL_CMD=(yum install -y)
elif command -v dnf &> /dev/null; then
    UPDATE_CMD=(dnf check-update)
    INSTALL_CMD=(dnf install -y)
else
    ui_err "Не удалось определить пакетный менеджер. Поддерживаются только apt, yum и dnf."
    exit 1
fi

install_packages() {
    local -a pkgs=("$@")

    ui_info "Обновление списка пакетов..."
    "${UPDATE_CMD[@]}"

    for PROGRAM in "${pkgs[@]}"; do
        ui_info "Установка $PROGRAM..."
        if "${INSTALL_CMD[@]}" "$PROGRAM"; then
            ui_ok "$PROGRAM успешно установлен."
        else
            ui_err "Ошибка при установке $PROGRAM."
        fi
    done

    echo
    ui_ok "Установка завершена."
}

while true; do
    ui_title "УСТАНОВКА ПРОГРАММ"
    ui_item 1 "Установить набор"
    ui_item 2 "Добавить свой список"
    printf '\n'
    ui_item 0 "Выход"
    echo
    ui_ask 2
    read -r choice

    case "$choice" in
        1)
            install_packages "${PROGRAMS[@]}"
            ui_pause
            ;;
        2)
            clear 2>/dev/null || true
            ui_info "Введите пакеты через пробел:"
            read -r custom
            if [[ -z "${custom// /}" ]]; then
                ui_err "Список пуст."
            else
                read -ra custom_arr <<< "$custom"
                install_packages "${custom_arr[@]}"
            fi
            ui_pause
            ;;
        0)
            clear 2>/dev/null || true
            ui_ok "Выход."
            exit 0
            ;;
        *)
            ui_err "Неверный выбор."
            ;;
    esac
done
