import paramiko
client = paramiko.SSHClient()
client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
client.connect('10.64.1.191', username='admin', password='admin', timeout=15)

for cmd in [
    'systemctl status caddy 2>&1 | head -30',
    'journalctl -u caddy --no-pager -n 30 2>&1',
    'sudo -S systemctl status caddy 2>&1 <<< "admin" | head -30',
]:
    stdin, stdout, stderr = client.exec_command(cmd, get_pty=True)
    stdin.write("admin\n")
    stdin.flush()
    import time; time.sleep(2)
    print(f"=== {cmd} ===")
    out = stdout.read().decode('utf-8', errors='replace')
    with open('caddy_status.txt', 'w', encoding='utf-8') as f:
        f.write(out)
    print("written")
    print("STDERR:", stderr.read().decode())

client.close()
