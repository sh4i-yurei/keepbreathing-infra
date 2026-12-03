#!/usr/bin/python3
"""Sign in with systemd credentials and immediately revoke the test token."""

import json
import os
from pathlib import Path
import sys
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


def emit(value, code):
    print(json.dumps(value))
    return code


def post(url, body, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["X-Vault-Token"] = token
    request = Request(
        url, data=json.dumps(body).encode(), headers=headers, method="POST"
    )
    try:
        with urlopen(request, timeout=10) as response:
            return response.status, response.read()
    except HTTPError as error:
        return error.code, error.read()


def main(address, role_name, secret_name):
    directory = os.environ.get("CREDENTIALS_DIRECTORY")
    for name in (role_name, secret_name):
        if not directory or not (Path(directory) / name).is_file():
            return emit({"error": f"credential {name} is not loaded"}, 2)
    role_id = (Path(directory) / role_name).read_text().removesuffix("\n")
    secret_id = (Path(directory) / secret_name).read_text().removesuffix("\n")
    try:
        status, raw = post(
            address + "/v1/auth/approle/login",
            {"role_id": role_id, "secret_id": secret_id},
        )
        try:
            answer = json.loads(raw)
        except ValueError:
            answer = {}
        if status != 200:
            errors = answer.get("errors")
            reason = (
                errors[0] if isinstance(errors, list) and errors else "no OpenBao error"
            )
            return emit({"error": f"{status} {reason}"}, 1)
        auth = answer.get("auth") or {}
        token = auth.get("client_token")
        policies = auth.get("policies")
        if token:
            revoke_status, _ = post(address + "/v1/auth/token/revoke-self", {}, token)
            if revoke_status != 204:
                return emit({"error": f"revoke-self answered {revoke_status}"}, 1)
        if not isinstance(policies, list):
            return emit({"error": "the sign-in answer has no policies"}, 1)
        return emit({"policies": sorted(policies)}, 0)
    except URLError as error:
        return emit({"error": f"cannot reach {address}: {error.reason}"}, 1)


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
