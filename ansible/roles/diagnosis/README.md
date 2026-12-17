# diagnosis

This role gives a server the `diagnosis` account, which a diagnosis agent on the laptop uses to
read a server's logs and state without my own key or a Tailscale SSH approval. The account logs
in only with its own key, reads the journal and `/var/log` through its groups, and runs five
read-only commands through sudo without a password. It changes nothing on the server.

It is its own role, not part of `access`, because `access` has never run on `web` and `mail`, and
this account must reach every server. On the four tailnet servers it comes in on port 2222, from
the laptop's tailnet address only. On `web` and `mail`, which aren't on the tailnet, it comes in on
port 22 by way of `control`.

## What it does, in order

1. Reads `files/diagnosis.pub` on the controller and refuses to go on unless it is exactly one
   `ssh-ed25519` line. It is the public half of the Vaultwarden SSH key item
   "diagnosis ed25519"; the private half never enters this repository.
2. Creates the `diagnosis` system account with a home folder, `/bin/bash`, a locked password,
   and the supplementary groups `systemd-journal` and `adm`, nothing else.
3. Installs the key as `/etc/ssh/authorized_keys/diagnosis` (root, `0644`), as `hub_export` does.
   Every key line carries `restrict`. On `control` it also carries `port-forwarding` and a
   `permitopen` for port 22 on `web` and on `mail`, so the account can go through the jump server
   and nowhere else.
4. Writes the main sshd's drop-in `13-diagnosis.conf`, checked with `sshd -t -f` before it is
   written. On `control`, `web` and `mail` it points the account at its key file. On `hub`,
   `vaultserv` and `engineserv` it sets `AuthorizedKeysFile none`, so port 22 refuses the key
   there: port 22 on those three is reached from the house network too. The merged configuration
   is checked with `sshd -t` before sshd reloads.
5. Writes `/etc/sudoers.d/diagnosis` (root, `0440`, checked with `visudo -cf`) from
   `diagnosis_sudo_commands`: one rule, as root, without a password, each command with its exact
   arguments.
6. On the `tailnet` group only, runs a second sshd as `sshd-diagnosis.service`, so the main sshd
   and its port 22 are never touched. It installs `policycoreutils-python-utils` if it is absent,
   labels port 2222 `ssh_port_t` for SELinux, and writes `/etc/ssh/sshd_config_diagnosis`: port
   2222, only the `diagnosis` account, key login only, no forwarding, PAM on (sshd without PAM
   refuses an account with a locked password), the system crypto policy, the main sshd's host keys
   and no PID file. The unit checks the file with `sshd -t -f` before each start and starts the
   same way the main `sshd.service` does on that server. A rich rule in firewalld's `public` zone
   admits TCP 2222 from `diagnosis_client_address` only, permanent and immediate, with no reload.
   Then it starts the service and enables it at boot.
7. Outside check mode, checks what it left behind: `sudo -l` lists exactly the commands; sudo
   refuses `firewall-cmd --list-all-zones` without a password; the account is in exactly its two
   groups; `sshd -T` reports the right key file for the account on port 22; on the tailnet servers,
   the port 2222 sshd reports its port, `AllowUsers`, `DisableForwarding` and `UsePAM`, and
   something listens on 2222. Last, it runs the `access` role's decision 38 check of passwordless
   sudo (`tasks_from: nopasswd`), which allows the account's rule only when it matches
   `diagnosis_sudo_commands` exactly. On `web` and `mail` it also allows `hub_export`'s rule for
   the export account, and only there. That runs the check alone; it doesn't run `access`.

## Inputs

| Variable | Default | What it is |
| --- | --- | --- |
| `diagnosis_public_key_file` | `files/diagnosis.pub` | The account's one `ssh-ed25519` public key line |
| `diagnosis_port` | set in `group_vars/all.yml` | The port of the diagnosis sshd on the tailnet servers |
| `diagnosis_crypto_policy` | `/etc/crypto-policies/back-ends/opensshserver.config` | The crypto policy's sshd file, included by the port 2222 sshd |
| `diagnosis_client_address` | set in `group_vars/all.yml` | The one address firewalld lets reach port 2222: the laptop's tailnet address |
| `diagnosis_sudo_commands` | set in `group_vars/all.yml` | The exact commands the account runs as root without a password |

`diagnosis_sudo_commands` lives in `group_vars/all.yml`, not here, because the `access` role's
decision 38 check reads the same list, through `sudo_nopasswd_allow_list` beside it. The sudoers
file and the check can't disagree. `diagnosis_port` lives there too, because the
`diagnosis_client` role writes the laptop's `ssh_config` and `known_hosts` for the same port.
