# Disposable Debian 12 fixture server: systemd PID 1, sshd, Docker Engine,
# Compose plugin, passwordless sudo user `ops`, and disjoint Docker subnets.
FROM mirror.gcr.io/library/debian@sha256:268fb24c39bca92d326dd83ea3abebe4a3f7751c804ffef23bb6d857dd343ff8

ENV container=docker \
    DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus openssh-server sudo iproute2 curl \
      ca-certificates gnupg procps kmod iptables iputils-ping \
 && install -m 0755 -d /etc/apt/keyrings \
 && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
 && chmod a+r /etc/apt/keyrings/docker.asc \
 && printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable\n' \
      "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/docker.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      docker-ce docker-ce-cli containerd.io docker-compose-plugin \
 && rm -rf /var/lib/apt/lists/*

RUN systemctl mask \
      getty.target getty@tty1.service console-getty.service serial-getty@ttyS0.service \
      systemd-remount-fs.service systemd-timesyncd.service \
      sys-kernel-debug.mount sys-kernel-tracing.mount sys-kernel-config.mount \
      dev-hugepages.mount

RUN rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub \
 && printf '%s\n' \
      '[Unit]' \
      'Description=Generate SSH host keys for this server' \
      'Before=ssh.service' \
      'ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key' \
      '[Service]' \
      'Type=oneshot' \
      'ExecStart=/usr/bin/ssh-keygen -A' \
      '[Install]' \
      'WantedBy=ssh.service' \
      > /etc/systemd/system/harness-ssh-hostkeys.service \
 && systemctl enable ssh.service harness-ssh-hostkeys.service docker.service

RUN printf '%s\n' \
      'PermitRootLogin prohibit-password' \
      'PasswordAuthentication no' \
      'KbdInteractiveAuthentication no' \
      > /etc/ssh/sshd_config.d/10-harness.conf \
 && mkdir -p /run/sshd /etc/docker

COPY daemon.json /etc/docker/daemon.json

RUN useradd --create-home --shell /bin/bash ops \
 && usermod -aG docker ops \
 && printf 'ops ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/ops \
 && chmod 0440 /etc/sudoers.d/ops \
 && install -d -m 0700 -o ops -g ops /home/ops/.ssh \
 && install -d -m 0700 /root/.ssh

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
