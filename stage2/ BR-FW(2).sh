#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ПЕРЕМЕННЫХ (ИЗМЕНИТЬ ПРИ НЕОБХОДИМОСТИ)
# ==================================================
BR_SRV_IP="192.168.1.2"         # IP-адрес сервера BR-SRV за межсетевым экраном
NTP_SERVER_IP="172.16.2.1"      # IP-адрес эталонного NTP-сервера ISP (со стороны BR)
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "   СТАРТ НАСТРОЙКИ МОДУЛЯ 2 ДЛЯ МАШИНЫ BR-FW      "
echo "=================================================="

# 1. МЕЖСЕТЕВОЙ ЭКРАН И ПРАВИЛА ФИЛЬТРАЦИИ ТРАФИКА (NFTABLES)
echo "[*] Обновление правил фильтрации nftables для BR-SRV ($BR_SRV_IP)..."
cat << EOF > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset

table ip filter {
    chain forward {
        type filter hook forward priority filter; policy accept;
        
        # Разрешаем установленные и связанные соединения (ускоряет работу сети)
        ct state established,related accept
        
        # Явное разрешение прохождения трафика на порты управления (2027) и веб-приложение (8080)
        ip daddr $BR_SRV_IP tcp dport { 2027, 8080 } accept
    }
}
EOF

echo "[*] Применение правил межсетевого экрана..."
systemctl enable --now nftables
systemctl restart nftables

# 2. СИНХРОНИЗАЦИЯ ВРЕМЕНИ (NTP КЛИЕНТ)
echo "[*] Установка и настройка клиента времени chrony (сервер $NTP_SERVER_IP)..."
apt-get update && apt-get install chrony -y

cat << EOF > /etc/chrony.conf
server $NTP_SERVER_IP iburst
driftfile /var/lib/chrony/drift
rtcsync
EOF

systemctl enable --now chronyd
systemctl restart chronyd
sleep 3
chronyc makestep

echo "=================================================="
echo "   НАСТРОЙКА BR-FW (МОДУЛЬ 2) ЗАВЕРШЕНА! ЧЕК:     "
echo "=================================================="
echo "1. Активные правила фильтрации nftables:"
nft list ruleset
echo ""
echo "2. Источники синхронизации времени (должен быть символ ^* у $NTP_SERVER_IP):"
chronyc sources
echo ""
echo "3. Текущий статус синхронизации:"
chronyc tracking

# Обновляем окружение консоли
exec bash

