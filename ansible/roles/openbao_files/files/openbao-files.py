#!/usr/bin/env python3
"""Fetch one AppRole's values into private files on a memory filesystem."""

from http.client import HTTPException
import json
import os
from pathlib import Path
import pwd
import secrets
import shutil
import stat
import subprocess
import sys
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

SUBUID_PATH = "/etc/subuid"
SELINUX_ENFORCE = "/sys/fs/selinux/enforce"
HTTP_TIMEOUT = 10


class FetchError(Exception):
    """A safe message about a failed fetch or check."""


def account_uid(account):
    try:
        return pwd.getpwnam(account).pw_uid
    except KeyError:
        return None


def mapped_owner(config):
    account = config["account"]
    mapped = config["mapped_uid"]
    container = config["container_uid"]
    uid = account_uid(account)
    if uid is None or type(mapped) is not int or not 0 <= mapped <= 65535:
        raise FetchError("account or uid mapping is missing")
    if type(container) is not int or container < mapped or container > 65536:
        raise FetchError("container uid is outside the mapping")
    if container == mapped:
        return uid
    try:
        lines = Path(SUBUID_PATH).read_text().splitlines()
    except OSError:
        raise FetchError("account or uid mapping is missing") from None
    for line in lines:
        parts = line.split(":")
        if len(parts) != 3 or parts[0] != account:
            continue
        try:
            start, length = int(parts[1]), int(parts[2])
        except ValueError:
            break
        if container <= length:
            return start + container - 1
        break
    raise FetchError("account or uid mapping is missing")


def credential(config, suffix):
    folder = os.environ.get("CREDENTIALS_DIRECTORY")
    if not folder:
        raise FetchError("systemd credentials are missing")
    try:
        value = (
            (Path(folder) / f"{config['approle']}-{suffix}").read_text().rstrip("\n")
        )
    except OSError:
        raise FetchError("systemd credentials are missing") from None
    if not value:
        raise FetchError("systemd credentials are missing")
    return value


def call(address, path, *, body=None, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["X-Vault-Token"] = token
    request = Request(
        address.rstrip("/") + "/v1/" + path,
        data=json.dumps(body).encode() if body is not None else None,
        headers=headers,
        method="POST" if body is not None else "GET",
    )
    try:
        with urlopen(request, timeout=HTTP_TIMEOUT) as response:
            status, payload = response.status, response.read()
    except HTTPError as error:
        raise FetchError(f"answered {error.code}") from None
    except (URLError, HTTPException, OSError):
        raise FetchError("OpenBao could not be reached") from None
    if status >= 400:
        raise FetchError(f"answered {status}")
    if path == "auth/token/revoke-self":
        return None
    try:
        return json.loads(payload)
    except (ValueError, UnicodeDecodeError):
        raise FetchError("answered invalid JSON") from None


def revoke(address, token):
    try:
        call(address, "auth/token/revoke-self", body={}, token=token)
    except FetchError as error:
        return f"token revoke failed: {error}"
    return None


def read_values(config):
    role_id = credential(config, "role-id")
    secret_id = credential(config, "secret-id")
    address = config["address"]
    response = call(
        address, "auth/approle/login", body={"role_id": role_id, "secret_id": secret_id}
    )
    try:
        token = response["auth"]["client_token"]
        if not isinstance(token, str) or not token:
            raise KeyError("token")
    except (KeyError, TypeError):
        raise FetchError("sign-in answered without a token") from None
    values = []
    try:
        for item in config["files"]:
            path = item["secret"]
            try:
                answer = call(address, "secret/data/" + path, token=token)
            except FetchError as error:
                raise FetchError(f"{path} {error}") from None
            try:
                value = answer["data"]["data"]["value"]
            except (KeyError, TypeError):
                raise FetchError(f"{path} has no value") from None
            if (
                not isinstance(value, str)
                or not value
                or "\n" in value
                or "\r" in value
            ):
                raise FetchError(f"{path} has an invalid value")
            line = item.get("line")
            if line is not None:
                if not isinstance(line, str) or ":" in value or "\\" in value:
                    raise FetchError(f"{path} has an invalid password-file value")
                value = line + value
            values.append((item["name"], (value + "\n").encode()))
    finally:
        revoke_failure = revoke(address, token)
    return values, revoke_failure


def chcon(path):
    subprocess.run(
        ["chcon", "-t", "container_file_t", "-l", "s0", str(path)],
        check=True,
        capture_output=True,
    )


def write_values(config, values, uid):
    folder = Path(config["folder"])
    pending = []
    try:
        if Path(SELINUX_ENFORCE).exists():
            chcon(folder)
        for name, content in values:
            temporary = folder / (".new." + secrets.token_hex(12))
            fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
            pending.append(temporary)
            with os.fdopen(fd, "wb") as stream:
                stream.write(content)
                stream.flush()
                os.fsync(stream.fileno())
                os.fchown(stream.fileno(), uid, -1)
            if Path(SELINUX_ENFORCE).exists():
                chcon(temporary)
        for (name, _), temporary in zip(values, pending):
            os.replace(temporary, folder / name)
        wanted = {name for name, _ in values}
        for path in folder.iterdir():
            if path.name in wanted:
                continue
            if path.is_dir() and not path.is_symlink():
                shutil.rmtree(path)
            else:
                path.unlink()
    finally:
        for temporary in pending:
            temporary.unlink(missing_ok=True)


def file_status(path):
    return os.lstat(path)


def check(config, uid):
    for item in config["files"]:
        name = item["name"]
        try:
            details = file_status(Path(config["folder"]) / name)
        except OSError:
            raise FetchError(f"{name} is missing") from None
        if not stat.S_ISREG(details.st_mode):
            raise FetchError(f"{name} is missing")
        if details.st_uid != uid:
            raise FetchError(f"{name} has the wrong owner")
        if stat.S_IMODE(details.st_mode) != 0o400:
            raise FetchError(f"{name} has the wrong mode")


def main(action, config_path):
    approle = "unknown"
    try:
        config = json.loads(Path(config_path).read_text())
        approle = config["approle"]
        uid = mapped_owner(config)
        if action == "check":
            check(config, uid)
            return 0
        if action != "fetch":
            raise FetchError("unknown action")
        values, revoke_failure = read_values(config)
        write_values(config, values, uid)
        if revoke_failure:
            raise FetchError(revoke_failure)
        print(f"openbao-files: {approle}: {len(values)} files written")
        return 0
    except (FetchError, OSError, ValueError, KeyError, subprocess.CalledProcessError):
        error = sys.exc_info()[1]
        reason = (
            str(error)
            if isinstance(error, FetchError)
            else "could not prepare the secret files"
        )
        print(f"openbao-files: {approle}: {reason}")
        return 1


if __name__ == "__main__":  # pragma: no branch - importing does not run the CLI
    if len(sys.argv) != 3:
        print("openbao-files: unknown: expected fetch or check and a JSON file")
        raise SystemExit(1)
    raise SystemExit(main(*sys.argv[1:]))
