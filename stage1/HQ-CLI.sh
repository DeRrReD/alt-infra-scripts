#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_SW="ens8"              # Физический интерфейс в сторону коммутатора HQ-SW
TIMEZONE="Europe/Moscow"        # Часовой пояс согласно месту проведения экзамена
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "    СТАРТ АВТОМАТИЧЕСКОЙ НАСТРОЙКИ HQ-CLI         "
echo "=================================================="

# 1. ИМЯ ХОСТА И ЧАСОВОЙ ПОЯС
echo "[*] Настройка hostname и часового пояса ($TIMEZONE)..."
hostnamectl hostname hq-cli.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

# 2. НАСТРОЙКА СЕТИ ЧЕРЕЗ VLAN 200 И DHCP (NETWORKMANAGER)
echo "[*] Очистка старых конфигов ETCnet и профилей NetworkManager..."
rm -rf "/etc/net/ifaces/$IFACE_TO_SW" /etc/net/ifaces/vlan200
nmcli -t -f UUID,DEVICE connection show | grep -E ":$IFACE_TO_SW$|:vlan200$" | cut -d: -f1 | xargs -r nmcli connection delete

echo "[*] Создание физического транкового профиля и VLAN 200 (DHCP)..."
nmcli connection add type ethernet con-name "trunk-$IFACE_TO_SW" ifname "$IFACE_TO_SW" ipv4.method disabled ipv6.method ignore autoconnect yes
nmcli connection add type vlan con-name "vlan200" dev "$IFACE_TO_SW" id 200 ipv4.method auto ipv6.method ignore autoconnect yes

echo "[*] Поднятие сетевых соединений..."
nmcli connection up "trunk-$IFACE_TO_SW"
nmcli connection up "vlan200"
sleep 3

echo "=================================================="
echo "   НАСТРОЙКА HQ-CLI УСПЕШНО ЗАВЕРШЕНА! ЧЕК:       "
echo "=================================================="
echo "1. Статус интерфейсов (vlan200 должен получить IP 192.168.200.2-14/28):"
ip -br -c a
echo ""
echo "2. Выданный шлюз, DNS-сервер (192.168.100.2) и DNS-суффикс (au-team.irpo):"
ip route show && cat /etc/resolv.conf
echo ""
echo "3. Разрешение имён корпоративного домена:"
host hq-srv.au-team.irpo || echo "Ошибка DNS (hq-srv)!"
host br-srv.au-team.irpo || echo "Ошибка DNS (br-srv)!"
echo ""
echo "4. Проверка сквозного пинга до BR-SRV и внешнего интернета:"
ping 192.168.1.2 -c 3 || echo "Ошибка: BR-SRV недоступен!"
ping 77.88.8.8 -c 3 || echo "Ошибка: Внешний интернет недоступен!"

# Обновляем окружение консоли для применения нового имени хоста
exec bash

