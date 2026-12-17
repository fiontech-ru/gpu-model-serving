#!/bin/sh
set -eu
umask 077

for file in /run/ssh_key /run/ssh_config; do
    if [ ! -f "$file" ] || [ ! -s "$file" ] || [ ! -r "$file" ]; then
        echo "Проверь подключение файла $file через docker run --mount" >&2
        exit 1
    fi
done

# Файлы Windows могут иметь слишком широкие права для OpenSSH в Linux.
install -d -m 700 /root/.ssh /var/lib/gpu-ssh
install -m 600 /run/ssh_key /root/.ssh/id_ed25519
install -m 600 /run/ssh_config /root/.ssh/config

# Только доверенные ключи серверов сохраняются в именованном томе.
touch /var/lib/gpu-ssh/known_hosts
ln -sf /var/lib/gpu-ssh/known_hosts /root/.ssh/known_hosts

# Зашифрованный ключ загружаем один раз на время жизни контейнера.
if ! ssh-keygen -y -P '' -f /root/.ssh/id_ed25519 >/dev/null 2>&1; then
    agent_env=$(ssh-agent -s)
    eval "$agent_env" >/dev/null
    ssh-add /root/.ssh/id_ed25519
fi

exec "$@"
