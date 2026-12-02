#!/usr/bin/env bash
# EC2 "user data": runs once as root at first boot on Ubuntu 24.04. Prepares the server only;
# the application itself is delivered by the GitHub Actions deploy job.
#   - Docker + Compose, UFW (22/80/443 only), key-only SSH, 2 GB swap, unattended security updates
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
exec > >(tee /var/log/quicknotes-bootstrap.log) 2>&1

apt-get update
apt-get install -y docker.io docker-compose-v2 ufw rsync curl unattended-upgrades
systemctl enable --now docker

# deploy user: SSH key copied from the default "ubuntu" user, allowed to run docker
id deploy >/dev/null 2>&1 || useradd --create-home --shell /bin/bash deploy
usermod -aG docker deploy
install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
cp /home/ubuntu/.ssh/authorized_keys /home/deploy/.ssh/authorized_keys
chown deploy:deploy /home/deploy/.ssh/authorized_keys; chmod 600 /home/deploy/.ssh/authorized_keys

# SSH: keys only, no root login (same hardening as the Linux/Nginx task; 00- prefix so it wins)
cat > /etc/ssh/sshd_config.d/00-hardening.conf <<'CONF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AllowUsers deploy ubuntu
MaxAuthTries 3
CONF
sshd -t && systemctl reload ssh

# Firewall: only 22, 80, 443. (Prometheus/Alertmanager bind to 127.0.0.1; Grafana is served via Caddy on 443/80.)
ufw default deny incoming
ufw default allow outgoing
ufw limit 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

# Swap: the full stack (app + DB + monitoring) is tight on a 1 GB t3.micro
if [ ! -f /swapfile ]; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

install -d -o deploy -g deploy /opt/quicknotes
echo "bootstrap finished $(date -u)" > /var/log/quicknotes-bootstrap.done
