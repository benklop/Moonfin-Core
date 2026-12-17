#!/usr/bin/env python3
"""Provision Moonfin on a device so it opens signed in, with nothing typed on it.

Nothing secret is sent to the device. Moonfin gets the server URL, the device
ID to use, and how many users to sign in, and signs each one in with Jellyfin's
own Quick Connect. This script arms a one-shot grant for each user on the
server first (Moonbase plugin), so those requests are approved the moment the
device makes them. A grant is used up by one request and lapses after
Jellyfin's 10 minute Quick Connect timeout. Without a grant, the device shows
an ordinary Quick Connect code and is approved the normal way.

Modes:

  print     arm grants, then write Moonfin's configuration to stdout
  adb       arm grants, then push the configuration over adb (no MDM needed)
  headwind  arm grants, then save it as Moonfin's managed configuration in
            Headwind MDM, which tells the device to apply it
  arm       only arm grants (for a device already configured)
  revoke    sign every user out of the device

Needs Jellyfin 10.10 or later with Quick Connect on (Dashboard > General), the
Moonbase plugin for grants, and an admin API key (Dashboard > API Keys).

Examples:

  export JELLYFIN_API_KEY=...
  moonfin_provision.py --server https://jellyfin.example \\
      --device-id living-room-tv --user alice --user bob \\
      --network 100.101.102.103 adb --serial 192.168.1.50:5555

  export HEADWIND_PASSWORD=...
  moonfin_provision.py --server https://jellyfin.example \\
      --device-id hmdm-12 --user alice --network 192.168.8.0/24 --lock \\
      headwind --url https://mdm.example --login admin --device 12

  # Sign everyone out of a device (lost or given away):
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
                    "once, or be synced, before they can be provisioned."
                )
            if (user.get("Policy") or {}).get("IsDisabled"):
                raise ProvisionError(f"Jellyfin user {name!r} is disabled.")
            resolved.append((user["Id"], user["Name"]))
        return resolved

    def device_users(self, device_id):
        """IDs of users already signed in on device_id."""
        answer = _request("GET", self._url("/Devices"), self._admin_headers()) or {}
        return {
            (d.get("LastUserId") or "").lower().replace("-", "")
            for d in answer.get("Items", [])
            if d.get("Id") == device_id and d.get("LastUserId")
        }

    def arm_grants(self, device_id, networks, user_ids, label):
        """Arms one Moonbase grant per user, approved in the order given."""
        try:
            answer = _request(
                "POST",
                self._url("/Moonfin/Admin/QuickConnect/Grants"),
                self._admin_headers(),
                {"deviceId": device_id, "networks": networks, "userIds": user_ids, "label": label},
            )
        except ProvisionError as e:
            if "HTTP 404" in str(e):
                raise ProvisionError(
                    "The server has no Quick Connect grants. Install or update the Moonbase plugin."
                ) from e
            raise
        return (answer or {}).get("grants", [])

    def revoke_device(self, device_id):
        """Ends every user's token on the device. False when none was signed in."""
        try:
            _request("DELETE", self._url("/Devices", id=device_id), self._admin_headers())
        except ProvisionError as e:
            if "HTTP 404" in str(e):
                return False
            raise
        return True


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


def build_config(args, user_count):
    return {
        "server_url": args.server.rstrip("/"),
        "device_id": args.device_id,
        "user_count": user_count,
        # A new revision is a change, so a running app applies it right away.
        "config_revision": args.revision if args.revision is not None else int(time.time()),
        "lock_server": bool(args.lock),
    }


def arm_all(jellyfin, args):
    """Arms grants for the listed users not yet signed in on the device."""
    jellyfin.check_quick_connect()
    users = jellyfin.resolve_users(args.user)
    present = jellyfin.device_users(args.device_id)
    missing = [(uid, name) for uid, name in users if uid.lower().replace("-", "") not in present]
    for uid, name in users:
        if (uid, name) not in missing:
            print(f"{name} is already signed in on {args.device_id}", file=sys.stderr)
    if missing:
        if not args.network:
            raise ProvisionError("Pass --network with the address or range the device calls from.")
        grants = jellyfin.arm_grants(
            args.device_id, args.network, [uid for uid, _ in missing], args.label or args.device_id
        )
        expires = grants[0].get("ExpiresUtc", "") if grants else ""
        names = ", ".join(name for _, name in missing)
        print(f"Armed grants for {names} on {args.device_id} until {expires}", file=sys.stderr)
    return len(users)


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
    print(f"Provisioned {args.package} over adb. Moonfin signs in on its next launch.", file=sys.stderr)


def deliver_headwind(args, config):
    password = args.password or os.environ.get("HEADWIND_PASSWORD")
    if not password:
        raise ProvisionError("Set HEADWIND_PASSWORD or pass --password.")
    headwind = Headwind(args.url, args.login, password)
    device = headwind.device_id(args.device)
    app_id = headwind.application_id(args.package)
    settings = headwind.settings(device)

    previous = _moonfin_setting(settings, args.package)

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
    parser.add_argument("--device-id", required=True, help="Device ID Moonfin uses on this device")
    parser.add_argument("--user", action="append", default=[], help="Jellyfin user name or ID; repeat for more")
    parser.add_argument(
        "--network",
        action="append",
        default=[],
        help="IP or CIDR range the device calls Jellyfin from; repeat for more",
    )
    parser.add_argument("--label", help="Label for the grants on Moonbase's admin page")
    parser.add_argument("--no-arm", action="store_true", help="Send the configuration without arming grants")
    parser.add_argument("--revision", type=int, help="config_revision (default: current Unix time)")
    parser.add_argument("--lock", action="store_true", help="Hide sign out, add user and server changes")
    parser.add_argument("--package", default=MOONFIN_PACKAGE, help="Moonfin's application ID")

    modes = parser.add_subparsers(dest="mode", required=True)
    modes.add_parser("print", help="Print Moonfin's configuration")
    adb = modes.add_parser("adb", help="Push the configuration over adb")
    adb.add_argument("--serial", help="adb device serial, such as 192.168.1.50:5555")
    adb.add_argument("--adb", default="adb", help="adb executable")
    hw = modes.add_parser("headwind", help="Save it as managed configuration in Headwind MDM")
    hw.add_argument("--url", required=True, help="Headwind server URL")
    hw.add_argument("--login", required=True, help="Headwind admin login")
    hw.add_argument("--password", help="Headwind password (default: $HEADWIND_PASSWORD)")
    hw.add_argument("--device", required=True, help="Headwind device number")
    modes.add_parser("arm", help="Only arm grants, for a device already configured")
    modes.add_parser("revoke", help="Sign every user out of --device-id")

    args = parser.parse_args(argv)

    try:
        if not args.api_key:
            raise ProvisionError("Set JELLYFIN_API_KEY or pass --api-key.")
        jellyfin = Jellyfin(args.server, args.api_key)

        if args.mode == "revoke":
            if jellyfin.revoke_device(args.device_id):
                print(f"Signed every user out of {args.device_id}.", file=sys.stderr)
            else:
                print(f"Nobody is signed in on {args.device_id}.", file=sys.stderr)
            return 0

        if not args.user:
            raise ProvisionError("Name at least one --user.")

        if args.no_arm:
            if args.mode == "arm":
                raise ProvisionError("--no-arm leaves the arm mode nothing to do.")
            user_count = len(jellyfin.resolve_users(args.user))
        else:
            user_count = arm_all(jellyfin, args)
        if args.mode == "arm":
            return 0

        config = build_config(args, user_count)
        if args.mode == "print":
            json.dump(config, sys.stdout, indent=2)
            print()
        elif args.mode == "adb":
            deliver_adb(args, config)
        elif args.mode == "headwind":
            deliver_headwind(args, config)
        return 0
    except ProvisionError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
