import paramiko, time, sys

client = paramiko.SSHClient()
client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
client.connect('10.64.1.191', username='admin', password='admin', timeout=15)
print("Connected")

# Git pull
stdin, stdout, stderr = client.exec_command('cd /home/admin/nixlab && git pull origin main 2>&1')
print("GIT PULL:", stdout.read().decode())
print("GIT ERR:", stderr.read().decode())

# Rebuild
cmd = "cd /home/admin/nixlab && echo admin | sudo -S nixos-rebuild switch --flake /home/admin/nixlab#homelab-01 2>&1"
stdin, stdout, stderr = client.exec_command(cmd, get_pty=True)
time.sleep(2)

start = time.time()
timeout = 300
while time.time() - start < timeout:
    if stdout.channel.recv_ready():
        data = stdout.channel.recv(4096).decode('utf-8', errors='replace')
        sys.stdout.write(data)
        sys.stdout.flush()
        start = time.time()
    if stdout.channel.exit_status_ready():
        break
    time.sleep(0.5)

while stdout.channel.recv_ready():
    sys.stdout.write(stdout.channel.recv(4096).decode('utf-8', errors='replace'))
    sys.stdout.flush()

print("\n=== Exit status:", stdout.channel.recv_exit_status())
client.close()
