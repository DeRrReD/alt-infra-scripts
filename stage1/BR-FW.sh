#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_RTR="ens8"             # Внешний интерфейс в сторону маршрутизатора BR-RTR (сеть 192.168.0.0/30)
IFACE_TO_SRV="ens9"             # Внутренний интерфейс в сторону сервера BR-SRV (сеть 192.168.1.16/28)
TIMEZONE="Europe/Moscow"        # Часовой пояс согласно месту проведения экзамена
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "    СТАРТ АВТОМАТИЧЕСКОЙ НАСТРОЙКИ BR-FW          "
echo "=================================================="

# 1. ИМЯ ХОСТА И ЧАСОВОЙ ПОЯС
echo "[*] Настройка hostname и часового пояса ($TIMEZONE)..."
hostnamectl hostname br-fw.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

# 2. СЕТЕВЫЕ ИНТЕРФЕЙСЫ И АДРЕСАЦИЯ (ETCNET)
echo "[*] Очистка старых папок и настройка интерфейсов ($IFACE_TO_RTR, $IFACE_TO_SRV)..."
rm -rf "/etc/net/ifaces/$IFACE_TO_RTR" "/etc/net/ifaces/$IFACE_TO_SRV"
mkdir -p "/etc/net/ifaces/$IFACE_TO_RTR" "/etc/net/ifaces/$IFACE_TO_SRV"

# Настройка интерфейса $IFACE_TO_RTR (в сторону BR-RTR) с временным внешним DNS для скачивания пакетов
cat << EOF > "/etc/net/ifaces/$IFACE_TO_RTR/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo '192.168.0.2/30' > "/etc/net/ifaces/$IFACE_TO_RTR/ipv4address"
echo 'default via 192.168.0.1' > "/etc/net/ifaces/$IFACE_TO_RTR/ipv4route"
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > "/etc/net/ifaces/$IFACE_TO_RTR/resolv.conf"

# Настройка интерфейса $IFACE_TO_SRV (в сторону BR-SRV)
cat << EOF > "/etc/net/ifaces/$IFACE_TO_SRV/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo '192.168.1.17/28' > "/etc/net/ifaces/$IFACE_TO_SRV/ipv4address"

echo "[*] Перезапуск сетевой службы ETCnet..."
systemctl restart network

# 3. МАРШРУТИЗАЦИЯ ТРАФИКА (IP FORWARD)
echo "[*] Включение маршрутизации IPv4 в ядре..."
echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf

# 4. УСТАНОВКА НЕОБХОДИМОГО ПО
echo "[*] Обновление репозиториев и установка пакетов (sudo, frr, nftables)..."
apt-get update && apt-get install sudo frr nftables -y

# 5. ДИНАМИЧЕСКАЯ МАРШРУТИЗАЦИЯ OSPF (FRR)
echo "[*] Конфигурация FRR OSPF..."
sed -i 's/^zebra=.*/zebra=yes/' /etc/frr/daemons
sed -i 's/^ospfd=.*/ospfd=yes/' /etc/frr/daemons

cat << EOF > /etc/frr/frr.conf
frr defaults traditional
hostname br-fw.au-team.irpo
!
interface $IFACE_TO_RTR
 ip ospf area 0
 ip ospf network point-to-point
exit
!
router ospf
 ospf router-id 3.3.3.3
 passive-interface default
 no passive-interface $IFACE_TO_RTR
 redistribute connected
exit
!
line vty
!
EOF

chown frr:frr /etc/frr/frr.conf
chmod 640 /etc/frr/frr.conf

systemctl enable --now frr
systemctl restart frr

# 6. ПЕРЕКЛЮЧЕНИЕ НА КОРПОРАТИВНЫЙ DNS
echo "[*] Переключение на корпоративный DNS-сервер HQ-SRV (192.168.100.2)..."
cat << 'EOF' > "/etc/net/ifaces/$IFACE_TO_RTR/resolv.conf"
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF
resolvconf -u 2>/dev/null || systemctl restart network

# 7. МЕЖСЕТЕВОЙ ЭКРАН (NFTABLES)
echo "[*] Запись базовой таблицы фильтрации nftables..."
cat << 'EOF' > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset

table ip filter {
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
}
EOF

systemctl enable --now nftables
systemctl restart nftables

# 8. НАСТРОЙКА ПОЛЬЗОВАТЕЛЯ NET_ADMIN
echo "[*] Создание пользователя net_admin и настройка sudo..."
useradd -m net_admin 2>/dev/null || true
echo "net_admin:P@ssw0rd" | chpasswd
usermod -aG wheel net_admin

mkdir -p /etc/sudoers.d
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 440 /etc/sudoers.d/net_admin

# 9. АВТОЗАПУСК СЕТИ И OSPF ПОСЛЕ ПЕРЕЗАГРУЗКИ (CRON)
echo "[*] Добавление задачи @reboot в crontab..."
(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network frr") | crontab -

echo "=================================================="
echo "   НАСТРОЙКА BR-FW УСПЕШНО ЗАВЕРШЕНА! ЧЕК:       "
echo "=================================================="
echo "1. Имя хоста, время и IP-адреса на интерфейсах:"
hostnamectl && timedatectl && ip -br a
echo ""
echo "2. Соседство OSPF с BR-RTR (2.2.2.2 должно быть в состоянии Full):"
vtysh -c "show ip ospf neighbor"
echo ""
echo "3. Маршруты OSPF до головного офиса (192.168.100.0/27 и 192.168.200.0/28):"
ip route show | grep ospf || echo "Маршруты OSPF еще не построились. Проверь статус FRR и BR-RTR."
echo ""
echo "4. Проверка доступность DNS-сервера HQ-SRV (192.168.100.2):"
ping 192.168.100.2 -c 3 || echo "Ошибка: HQ-SRV недоступен (проверь OSPF на BR-RTR)."

# Обновляем окружение консоли для применения нового имени хоста
exec bash

