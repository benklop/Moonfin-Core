#!/usr/bin/env python3
"""Provision Moonfin on a device so it opens signed in, with nothing typed on it.

Mints a Jellyfin access token for each user, bound to a device ID you choose,
and hands the result to Moonfin in one of three ways:

  print     write the provisioning JSON to stdout
  adb       push it with `adb shell content call` (no MDM needed)
  headwind  save it as Moonfin's managed configuration in Headwind MDM

Tokens are minted with stock Jellyfin (10.9 or later) and an admin API key, by
running Quick Connect as the device and approving it for each user:

  POST /QuickConnect/Initiate                       as the device
  POST /QuickConnect/Authorize?code=..&userId=..    with the API key
  POST /Users/AuthenticateWithQuickConnect          returns the user's token

No password is involved, so LDAP and SSO users work. Quick Connect must be on
(Dashboard > General). Each token is an ordinary session token for that user on
that device ID, listed and revocable under Dashboard > Devices.

Examples:

  export JELLYFIN_API_KEY=...            # Dashboard > API Keys
  moonfin_provision.py --server https://jellyfin.example \\
      --device-id living-room-tv --user alice --user bob --default-user alice \\
      adb --serial 192.168.1.50:5555

  export HEADWIND_PASSWORD=...
  moonfin_provision.py --server https://jellyfin.example \\
      --device-id hmdm-12 --user alice --lock \\
      headwind --url https://mdm.example --login admin --device 12

  # Revoke every token on a device (lost or given away):
  moonfin_provision.py --server https://jellyfin.example --device-id hmdm-12 revoke

Only the Python standard library is used.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

MOONFIN_PACKAGE = "org.moonfin.androidtv"
CLIENT_NAME = "Moonfin"
MANAGED_CONFIG_SETTING = "managedConfig"


class ProvisionError(Exception):
    pass


# --------------------------------------------------------------------------- #
# HTTP
# --------------------------------------------------------------------------- #


def _request(method, url, headers=None, body=None, timeout=30):
    data = None
    headers = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode()
        headers.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace").strip()
        raise ProvisionError(f"{method} {url} failed: HTTP {e.code} {detail[:200]}") from e
    except urllib.error.URLError as e:
        raise ProvisionError(f"{method} {url} failed: {e.reason}") from e
    if not raw:
        return None
    try:
        return json.loads(raw)
    except ValueError:
        return raw.decode(errors="replace")


# --------------------------------------------------------------------------- #
# Jellyfin
# --------------------------------------------------------------------------- #


class Jellyfin:
    def __init__(self, server, api_key):
        self.server = server.rstrip("/")
        self.api_key = api_key

    def _admin_headers(self):
        return {"Authorization": f'MediaBrowser Token="{self.api_key}"'}

    @staticmethod
    def _device_headers(device_id, device_name, version, token=None):
        fields = [
            f'Client="{CLIENT_NAME}"',
            f'Device="{device_name}"',
            f'DeviceId="{device_id}"',
            f'Version="{version}"',
        ]
        if token:
            fields.append(f'Token="{token}"')
        return {"Authorization": "MediaBrowser " + ", ".join(fields)}

    def _url(self, path, **query):
        url = self.server + path
        if query:
            url += "?" + urllib.parse.urlencode(query)
        return url

    def check_quick_connect(self):
        if _request("GET", self._url("/QuickConnect/Enabled")) is not True:
            raise ProvisionError(
                "Quick Connect is off on the server. Turn it on under Dashboard > General."
            )

    def resolve_users(self, names):
        """Maps each name (or user ID) to its user ID, case-insensitively."""
        users = _request("GET", self._url("/Users"), self._admin_headers()) or []
        by_name = {u["Name"].lower(): u for u in users}
        by_id = {u["Id"].lower().replace("-", ""): u for u in users}
        resolved = []
        for name in names:
            user = by_name.get(name.lower()) or by_id.get(name.lower().replace("-", ""))
            if user is None:
                raise ProvisionError(
                    f"No Jellyfin user named {name!r}. An LDAP or SSO user must sign in "
                    "once, or be synced, before a token can be issued for them."
                )
            if (user.get("Policy") or {}).get("IsDisabled"):
                raise ProvisionError(f"Jellyfin user {name!r} is disabled.")
            resolved.append((user["Id"], user["Name"]))
        return resolved

    def mint_token(self, user_id, device_id, device_name, version):
        """Issues a token for user_id on device_id. Re-running replaces the old one."""
        device = self._device_headers(device_id, device_name, version)
        started = _request("POST", self._url("/QuickConnect/Initiate"), device)
        if not isinstance(started, dict) or "Code" not in started:
            raise ProvisionError(f"Unexpected Quick Connect answer: {started!r}")
        approved = _request(
            "POST",
            self._url("/QuickConnect/Authorize", code=started["Code"], userId=user_id),
            self._admin_headers(),
        )
        if approved is not True:
            raise ProvisionError(f"Quick Connect approval for {user_id} was refused.")
        result = _request(
            "POST",
            self._url("/Users/AuthenticateWithQuickConnect"),
            device,
            {"Secret": started["Secret"]},
        )
        token = (result or {}).get("AccessToken")
        if not token:
            raise ProvisionError(f"No token came back for {user_id}.")
        return token

    def revoke_token(self, token, device_id, device_name, version):
        """Ends one session token, leaving other users on the device alone."""
        headers = self._device_headers(device_id, device_name, version, token=token)
        try:
            _request("POST", self._url("/Sessions/Logout"), headers)
        except ProvisionError as e:
            # Already gone (401) is what we wanted anyway.
            if "HTTP 401" not in str(e):
                raise

    def revoke_device(self, device_id):
        """Ends every user's token on the device."""
        _request("DELETE", self._url("/Devices", id=device_id), self._admin_headers())


# --------------------------------------------------------------------------- #
# Headwind MDM
# --------------------------------------------------------------------------- #


class Headwind:
    def __init__(self, url, login, password):
        self.base = url.rstrip("/") + "/rest"
        answer = _request(
            "POST",
            self.base + "/public/jwt/login",
            body={
                "login": login,
                "password": hashlib.md5(password.encode()).hexdigest().upper(),
            },
        )
        token = (answer or {}).get("id_token") if isinstance(answer, dict) else None
        if not token:
            raise ProvisionError("Headwind login failed.")
        self.headers = {"Authorization": f"Bearer {token}"}

    def _call(self, method, path, body=None):
        answer = _request(method, self.base + path, self.headers, body)
        if not isinstance(answer, dict) or answer.get("status") != "OK":
            message = answer.get("message") if isinstance(answer, dict) else answer
            raise ProvisionError(f"Headwind {method} {path} failed: {message}")
        return answer.get("data")

    def device_id(self, number):
        device = self._call("GET", f"/private/devices/number/{urllib.parse.quote(number)}")
        if not device or "id" not in device:
            raise ProvisionError(f"Headwind has no device numbered {number!r}.")
        return device["id"]

    def application_id(self, package):
        apps = self._call("GET", f"/private/applications/search/{urllib.parse.quote(package)}")
        for app in apps or []:
            if app.get("pkg") == package:
                return app["id"]
        raise ProvisionError(
            f"Add {package} to Headwind's applications before provisioning it."
        )

    def settings(self, device):
        return self._call("GET", f"/private/devices/{device}/applicationSettings") or []

    def save_settings(self, device, settings):
        self._call("POST", f"/private/devices/{device}/applicationSettings", settings)
        self._call("POST", f"/private/devices/{device}/applicationSettings/notify")


def _moonfin_setting(settings, package):
    for setting in settings:
        if (
            setting.get("applicationPkg") == package
            and setting.get("name") == MANAGED_CONFIG_SETTING
        ):
            return setting
    return None


# --------------------------------------------------------------------------- #
# Provisioning
# --------------------------------------------------------------------------- #


def build_config(args, users):
    config = {
        "server_url": args.server.rstrip("/"),
        "device_id": args.device_id,
        "users": [{"user_id": uid, "access_token": token} for uid, _, token in users],
        "config_revision": args.revision if args.revision is not None else int(time.time()),
        "lock_server": bool(args.lock),
    }
    if args.default_user:
        wanted = args.default_user.lower()
        match = [uid for uid, name, _ in users if name.lower() == wanted or uid.lower() == wanted]
        if not match:
            raise ProvisionError(f"--default-user {args.default_user!r} is not one of --user.")
        config["default_user_id"] = match[0]
    return config


def mint_all(jellyfin, args):
    jellyfin.check_quick_connect()
    users = []
    for user_id, name in jellyfin.resolve_users(args.user):
        token = jellyfin.mint_token(user_id, args.device_id, args.device_name, args.client_version)
        print(f"Issued a token for {name} on {args.device_id}", file=sys.stderr)
        users.append((user_id, name, token))
    return users


def deliver_adb(args, config):
    adb = [args.adb]
    if args.serial:
        adb += ["-s", args.serial]
    # `adb shell` runs its arguments through the device's shell, so the JSON
    # goes in as one quoted word.
    remote = " ".join(
        [
            "content", "call",
            "--uri", shlex.quote(f"content://{args.package}.provisioning"),
            "--method", "apply",
            "--arg", shlex.quote(json.dumps(config, separators=(",", ":"))),
        ]
    )
    result = subprocess.run(adb + ["shell", remote], capture_output=True, text=True)
    output = (result.stdout + result.stderr).strip()
    if result.returncode != 0 or "Exception" in output or "ok=true" not in output:
        raise ProvisionError(f"adb provisioning failed: {output or result.returncode}")
    print(f"Provisioned {args.package} over adb. Launch Moonfin to apply.", file=sys.stderr)


def deliver_headwind(args, config, jellyfin):
    password = args.password or os.environ.get("HEADWIND_PASSWORD")
    if not password:
        raise ProvisionError("Set HEADWIND_PASSWORD or pass --password.")
    headwind = Headwind(args.url, args.login, password)
    device = headwind.device_id(args.device)
    app_id = headwind.application_id(args.package)
    settings = headwind.settings(device)

    # Tokens of users this run no longer lists are ended on the server, so a
    # person taken off a shared TV can't keep using it.
    previous = _moonfin_setting(settings, args.package)
    if previous:
        try:
            old = json.loads(previous.get("value") or "{}")
        except ValueError:
            old = {}
        kept = {u["user_id"] for u in config["users"]}
        for entry in old.get("users", []):
            if entry.get("user_id") not in kept and entry.get("access_token"):
                jellyfin.revoke_token(
                    entry["access_token"], config["device_id"], args.device_name, args.client_version
                )
                print(f"Revoked the token of withdrawn user {entry.get('user_id')}", file=sys.stderr)

    # Saving replaces every device-level setting, so the others go back as they were.
    others = [s for s in settings if s is not previous]
    for s in others:
        s.pop("id", None)
    others.append(
        {
            "applicationId": app_id,
            "name": MANAGED_CONFIG_SETTING,
            "type": "STRING",
            "value": json.dumps(config, separators=(",", ":")),
            "readonly": True,
            "lastUpdate": int(time.time() * 1000),
        }
    )
    headwind.save_settings(device, others)
    print(f"Saved Moonfin's configuration on Headwind device {args.device}.", file=sys.stderr)


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__.split("\n\n")[0],
        epilog="Run `%(prog)s <mode> -h` for each mode's options.",
    )
    parser.add_argument("--server", required=True, help="Jellyfin base URL, as Moonfin should use it")
    parser.add_argument(
        "--api-key",
        default=os.environ.get("JELLYFIN_API_KEY"),
        help="Jellyfin admin API key (default: $JELLYFIN_API_KEY)",
    )
    parser.add_argument("--device-id", required=True, help="Jellyfin device ID the tokens are bound to")
    parser.add_argument("--device-name", help="Name shown in Dashboard > Devices (default: the device ID)")
    parser.add_argument("--user", action="append", default=[], help="Jellyfin user name or ID; repeat for more")
    parser.add_argument("--default-user", help="User Moonfin opens on")
    parser.add_argument("--revision", type=int, help="config_revision (default: current Unix time)")
    parser.add_argument("--lock", action="store_true", help="Hide sign out, add user and server changes")
    parser.add_argument("--client-version", default="1.0.0", help="Version reported while minting tokens")
    parser.add_argument("--package", default=MOONFIN_PACKAGE, help="Moonfin's application ID")

    modes = parser.add_subparsers(dest="mode", required=True)
    modes.add_parser("print", help="Print the provisioning JSON")
    adb = modes.add_parser("adb", help="Push the provisioning over adb")
    adb.add_argument("--serial", help="adb device serial, such as 192.168.1.50:5555")
    adb.add_argument("--adb", default="adb", help="adb executable")
    hw = modes.add_parser("headwind", help="Save it as managed configuration in Headwind MDM")
    hw.add_argument("--url", required=True, help="Headwind server URL")
    hw.add_argument("--login", required=True, help="Headwind admin login")
    hw.add_argument("--password", help="Headwind password (default: $HEADWIND_PASSWORD)")
    hw.add_argument("--device", required=True, help="Headwind device number")
    modes.add_parser("revoke", help="End every token on --device-id")

    args = parser.parse_args(argv)
    args.device_name = args.device_name or args.device_id

    try:
        if not args.api_key:
            raise ProvisionError("Set JELLYFIN_API_KEY or pass --api-key.")
        jellyfin = Jellyfin(args.server, args.api_key)

        if args.mode == "revoke":
            jellyfin.revoke_device(args.device_id)
            print(f"Ended every token on {args.device_id}.", file=sys.stderr)
            return 0

        if not args.user:
            raise ProvisionError("Name at least one --user.")
        if args.default_user and args.default_user.lower() not in {
            u.lower() for u in args.user
        }:
            raise ProvisionError(f"--default-user {args.default_user!r} is not one of --user.")
        config = build_config(args, mint_all(jellyfin, args))

        if args.mode == "print":
            json.dump(config, sys.stdout, indent=2)
            print()
        elif args.mode == "adb":
            deliver_adb(args, config)
        elif args.mode == "headwind":
            deliver_headwind(args, config, jellyfin)
        return 0
    except ProvisionError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
