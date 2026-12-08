#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_FW="ens8"              # Физический интерфейс в сторону межсетевого экрана BR-FW (сеть 192.168.1.0/28)
TIMEZONE="Europe/Moscow"        # Часовой пояс согласно месту проведения экзамена
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "    СТАРТ АВТОМАТИЧЕСКОЙ НАСТРОЙКИ BR-SRV         "
echo "=================================================="

# 1. ИМЯ ХОСТА И ЧАСОВОЙ ПОЯС
echo "[*] Настройка hostname и часового пояса ($TIMEZONE)..."
hostnamectl hostname br-srv.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

# 2. НАСТРОЙКА СЕТИ И КОРПОРАТИВНОГО DNS (ETCNET)
echo "[*] Конфигурация интерфейса $IFACE_TO_FW..."
rm -rf "/etc/net/ifaces/$IFACE_TO_FW"
mkdir -p "/etc/net/ifaces/$IFACE_TO_FW"

cat << EOF > "/etc/net/ifaces/$IFACE_TO_FW/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo '192.168.1.2/28' > "/etc/net/ifaces/$IFACE_TO_FW/ipv4address"
echo 'default via 192.168.1.1' > "/etc/net/ifaces/$IFACE_TO_FW/ipv4route"
cat << 'EOF' > "/etc/net/ifaces/$IFACE_TO_FW/resolv.conf"
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF

echo "[*] Перезапуск сетевой службы ETCnet..."
systemctl restart network

# 3. ПОЛЬЗОВАТЕЛЬ УДАЛЕННОГО ДОСТУПА (SSHUSER)
echo "[*] Создание пользователя sshuser (UID 2027) и настройка sudo..."
useradd -u 2027 -m sshuser 2>/dev/null || true
echo "sshuser:P@ssw0rd" | chpasswd
usermod -aG wheel sshuser

mkdir -p /etc/sudoers.d
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 440 /etc/sudoers.d/sshuser

# 4. ЗАЩИТА И ПЕРЕНОС СЛУЖБЫ SSH НА ПОРТ 2027
echo "[*] Настройка безопасности SSHD (порт 2027)..."
echo "Authorized access only" > /etc/openssh/banner

cat << 'EOF' > /etc/openssh/sshd_config
Port 2027
PermitRootLogin no
PasswordAuthentication yes
MaxAuthTries 2
AllowUsers sshuser
Banner /etc/openssh/banner
Subsystem sftp /usr/libexec/openssh/sftp-server
EOF

systemctl enable --now sshd
systemctl restart sshd

echo "=================================================="
echo "   НАСТРОЙКА BR-SRV УСПЕШНО ЗАВЕРШЕНА! ЧЕК:       "
echo "=================================================="
echo "1. Имя хоста, время и IP-адрес 192.168.1.2/28:"
hostnamectl && timedatectl && ip -br -c a
echo ""
echo "2. Проверка порта SSH (должен слушать порт 2027):"
ss -ltnp | grep 2027
echo ""
echo "3. Проверка прав sudo для sshuser:"
su - sshuser -c "sudo id"
echo ""
echo "4. Доступность центрального DNS-сервера (HQ-SRV) и разрешение имён:"
ping 192.168.100.2 -c 3 || echo "Ошибка: Сервер DNS недоступен!"
host hq-srv.au-team.irpo || echo "Ошибка: Разрешение имён через DNS не работает!"

# Обновляем окружение консоли для применения нового имени хоста
exec bash

