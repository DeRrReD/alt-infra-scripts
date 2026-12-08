#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_INET="ens3"               # Внешний интерфейс в сторону Internet (DHCP)
IFACE_TO_HQ="ens9"              # Внутренний интерфейс в сторону HQ-RTR (172.16.1.0/28)
IFACE_TO_BR="ens8"              # Внутренний интерфейс в сторону BR-RTR (172.16.2.0/28)
TIMEZONE="Europe/Moscow"        # Часовой пояс согласно месту проведения экзамена

# Выбор межсетевого экрана для NAT: "nftables" или "iptables"
FIREWALL_TYPE="nftables"
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "    СТАРТ АВТОМАТИЧЕСКОЙ НАСТРОЙКИ МАШИНЫ ISP     "
echo "=================================================="

# 1. НАСТРОЙКА ИМЕНИ ХОСТА И ВРЕМЕНИ
echo "[*] Настройка hostname и часового пояса ($TIMEZONE)..."
hostnamectl hostname ISP.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

# 2. БАЗОВАЯ НАСТРОЙКА СЕТЕВЫХ ИНТЕРФЕЙСОВ (ETCNET)
echo "[*] Очистка старых папок и настройка внутренних интерфейсов ($IFACE_TO_HQ, $IFACE_TO_BR)..."
rm -rf "/etc/net/ifaces/$IFACE_TO_HQ" "/etc/net/ifaces/$IFACE_TO_BR"
mkdir -p "/etc/net/ifaces/$IFACE_TO_HQ" "/etc/net/ifaces/$IFACE_TO_BR"

# Запись опций работы для внутренних интерфейсов
cat << EOF > "/etc/net/ifaces/$IFACE_TO_HQ/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

cp "/etc/net/ifaces/$IFACE_TO_HQ/options" "/etc/net/ifaces/$IFACE_TO_BR/options"

# Назначение статических IP-адресов согласно топологии и КИМ
echo '172.16.1.1/28' > "/etc/net/ifaces/$IFACE_TO_HQ/ipv4address"
echo '172.16.2.1/28' > "/etc/net/ifaces/$IFACE_TO_BR/ipv4address"

# Настройка внешнего интерфейса на получение адреса по DHCP
echo "[*] Настройка внешнего интерфейса $IFACE_INET на DHCP..."
mkdir -p "/etc/net/ifaces/$IFACE_INET"
cat << EOF > "/etc/net/ifaces/$IFACE_INET/options"
BOOTPROTO=dhcp
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

# Добавление глобальных DNS-серверов (если не получены по DHCP)
if ! grep -q "77.88.8.8" /etc/net/options 2>/dev/null; then
    echo 'NAMESERVERS="77.88.8.8 8.8.8.8"' >> /etc/net/options
fi

echo "[*] Перезапуск сетевой службы ETCnet..."
systemctl restart network

# 3. ВКЛЮЧЕНИЕ МАРШРУТИЗАЦИИ ТРАФИКА (IP FORWARD)
echo "[*] Включение маршрутизации IPv4 в ядре..."
echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf

# 4. НАСТРОЙКА МЕЖСЕТЕВОГО ЭКРАНА И NAT
if [ "$FIREWALL_TYPE" = "nftables" ]; then
    echo "[*] Установка и настройка NAT через nftables..."
    apt-get update && apt-get install nftables -y

    cat << EOF > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset
table ip nat {
  chain postrouting {
    type nat hook postrouting priority srcnat;
    ip saddr { 172.16.1.0/28, 172.16.2.0/28 } oifname "$IFACE_INET" masquerade
  }
}
EOF

    systemctl enable --now nftables

elif [ "$FIREWALL_TYPE" = "iptables" ]; then
    echo "[*] Установка и настройка NAT через iptables..."
    apt-get update && apt-get install iptables -y

    iptables -t nat -F
    iptables -t nat -A POSTROUTING -s 172.16.1.0/28 -o "$IFACE_INET" -j MASQUERADE
    iptables -t nat -A POSTROUTING -s 172.16.2.0/28 -o "$IFACE_INET" -j MASQUERADE

    iptables-save > /etc/sysconfig/iptables
    systemctl enable --now iptables
else
    echo "[!] ОШИБКА: Неверно указан FIREWALL_TYPE. Используйте 'nftables' или 'iptables'."
    exit 1
fi

# 5. ДОБАВЛЕНИЕ ЗАДАЧИ ПЕРЕЗАПУСКА СЕТИ ПРИ СТАРТЕ (CRON)
echo "[*] Добавление задачи @reboot в crontab..."
(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/systemctl restart network") | crontab -

echo "=================================================="
echo "    НАСТРОЙКА УСПЕШНО ЗАВЕРШЕНА! ДИАГНОСТИКА:     "
echo "=================================================="
echo "1. Имя хоста и часовой пояс:"
hostnamectl && timedatectl
echo ""
echo "2. Статус форвардинга (должен быть 1):"
sysctl net.ipv4.ip_forward
echo ""
echo "3. IP-адреса на интерфейсах и таблица маршрутизации (проверь default via на $IFACE_INET):"
ip -br a && ip route show
echo ""
echo "4. Проверка доступности внешнего интернета (ping 77.88.8.8):"
ping 77.88.8.8 -c 3

# Обновляем окружение консоли для применения нового имени хоста
exec bash

