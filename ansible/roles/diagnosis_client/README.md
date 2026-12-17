# diagnosis_client

This role sets up the laptop's side of the `diagnosis` account, which the `diagnosis` role
creates on every server. It puts the account's private key, an `ssh_config`, a `known_hosts` and a
small proxy helper in `~/.local/share/diagnosis-ssh`. With those files, a diagnosis agent on the
laptop reads a server's logs with `ssh -F ~/.local/share/diagnosis-ssh/ssh_config <server> ...`.
It never uses my own key, my SSH agent or a Tailscale SSH approval, so the agent can log in while
I'm away from the desk.

The agent runs inside a sandbox whose only way out is an HTTP proxy on a loopback address,
named by `ALL_PROXY`. The sandbox gives `127.0.0.1`. ssh can't speak to such a proxy by itself, so the `ssh_config` runs the helper as
its `ProxyCommand`. Inside the sandbox (`SANDBOX_RUNTIME=1`) the helper opens a tunnel through
that proxy with an HTTP `CONNECT`. If the sandbox names no usable proxy, it refuses rather than
connecting directly. Outside the sandbox it connects directly.

## What it does, in order

1. Refuses to go on unless it has a host key for every server, so a run that missed a server
   writes nothing.
2. Reads the public half of the Vaultwarden SSH key item "diagnosis ed25519" and refuses to go
   on unless it matches `roles/diagnosis/files/diagnosis.pub`, the key the servers trust. The
   comparison is the key type and the key itself; the comment is ignored.
3. Makes the folder, mode `0700`.
4. Writes the private key from the same item as `diagnosis_ed25519`, mode `0600`. The task is
   `no_log`, so the key never shows in Ansible's output, even with `-vvv`.
5. Writes `ssh_config`, mode `0644`. Every host logs in as `diagnosis` with only that key
   (`IdentitiesOnly yes`, `IdentityAgent none`), checks host keys against this folder's
   `known_hosts` only, never shares a connection, and never asks a question (`BatchMode yes`).
   - The four tailnet servers are reached by their MagicDNS names on `diagnosis_port` (2222),
     through the helper.
   - `web` and `mail` are reached at their private addresses on port 22, with `ProxyJump` through
     the `diagnosis-jump` entry. That entry is `control` at its public address, port 22, through
     the helper. So inside the sandbox the proxy only ever sees the tailnet names and the jump
     server's public address, never `10.128.0.x`.
6. Writes `known_hosts`, mode `0644`: each tailnet server as `[name]:2222`, the jump server's
   public address with `control`'s key, and `web`'s and `mail`'s private addresses.
7. Installs the helper as `diagnosis-proxy`, mode `0755`.

A second run changes nothing.

## Running it

The playbook `playbooks/diagnosis-client.yml` reads each server's host key over the usual admin
path, then applies this role on the laptop. Reaching `web` and `mail` goes through the jump
server with my own key, so it needs me at the desk. Every server and the laptop must be in the
run:

```bash
ansible-playbook playbooks/diagnosis-client.yml --limit all:localhost
```

A run without `--limit` is refused by the `become_password` role before it reads anything.
Nothing in the playbook uses sudo, so that play fetches no password; it only keeps the refusal.

## Inputs

| Variable | Default | What it is |
| --- | --- | --- |
| `diagnosis_client_host_keys` | set by the playbook | Each server's `ssh-ed25519` host key line, by inventory name |
| `diagnosis_client_directory` | `~/.local/share/diagnosis-ssh` | The folder for the key, the two files and the helper |
| `diagnosis_client_item` | `diagnosis ed25519` | The Vaultwarden SSH key item holding the key pair |
| `diagnosis_client_public_key_file` | `roles/diagnosis/files/diagnosis.pub` | The public key the servers trust |
| `diagnosis_client_jump_address` | `129.212.184.103` | The jump server's public address |
| `diagnosis_client_jump_name` | `diagnosis-jump` | The name of the jump server's entry in the `ssh_config` |
| `diagnosis_client_jump_host` | `control` | The server behind the jump address, whose host key it presents |
| `diagnosis_client_servers` | every server in the inventory | The servers the two files cover |
| `diagnosis_port` | set in `group_vars/all.yml` | The diagnosis sshd's port on the tailnet servers |
| `tailnet_domain` | set in `group_vars/all.yml` | The tailnet's MagicDNS domain |
