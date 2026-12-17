# Provisioning Moonfin on a device

`moonfin_provision.py` sets Moonfin up on a device for someone else, so that
it opens on their account with nothing typed on it, and without any secret
ever reaching the device. Python 3.8+, standard library only.

## How it works

1. The script arms a one-shot **Quick Connect grant** on the server for each
   user. A grant names the device ID, the networks the device calls from, and
   one user. It needs the Moonbase server plugin.
2. It hands Moonfin its configuration: the server URL, the device ID to use,
   and how many users to sign in. This goes through Headwind MDM (managed
   configuration) or `adb`. Nothing in it is secret.
3. Moonfin starts one ordinary Jellyfin Quick Connect request per missing
   user. The server approves each one with the next grant as soon as it's
   made, and Moonfin stores the user.

A grant is used up by one request and lapses after Jellyfin's 10-minute Quick
Connect timeout. When no grant matches, for example because it lapsed, Moonfin
does nothing special: the person sees the usual sign-in screen with a Quick
Connect code, approved the normal way from any signed-in Jellyfin client.

## What the server needs

- Jellyfin 10.10 or later with Quick Connect on (Dashboard > General).
- The Moonbase plugin, which approves requests against armed grants.
- An admin API key (Dashboard > API Keys), in `JELLYFIN_API_KEY`. It stays
  with you and never goes to the device.
- Every user to provision must already exist in Jellyfin. LDAP and SSO users
  exist once they have signed in once or been synced.
- If Jellyfin sits behind a reverse proxy, that proxy must be in Jellyfin's
  Known Proxies (Dashboard > Networking). Otherwise the device's real address
  is unknown, and grants never approve anything.

## Modes

```sh
export JELLYFIN_API_KEY=...

# Arm grants, then print the configuration, to check it or deliver it yourself
./moonfin_provision.py --server https://jellyfin.example --device-id tv-1 \
    --user alice --network 100.101.102.103 print

# No MDM: push over adb (wireless debugging on, then off afterwards).
# Moonfin signs in on its next launch, within the 10 minutes.
./moonfin_provision.py --server https://jellyfin.example --device-id tv-1 \
    --user alice --user bob --network 192.168.8.0/24 adb --serial 192.168.1.50:5555

# Headwind MDM: saved as Moonfin's managed configuration; the device applies it at once
export HEADWIND_PASSWORD=...
./moonfin_provision.py --server https://jellyfin.example --device-id hmdm-12 \
    --user alice --user bob --network 100.101.102.103 --lock \
    headwind --url https://mdm.example --login admin --device 12

# Device already configured, a user signed out: arm again, then relaunch Moonfin
./moonfin_provision.py --server https://jellyfin.example --device-id hmdm-12 \
    --user alice --user bob --network 100.101.102.103 arm

# Lost or given-away device: sign everyone out of it
./moonfin_provision.py --server https://jellyfin.example --device-id hmdm-12 revoke
```

Options shared by every mode:

| Option | Meaning |
| --- | --- |
| `--server` | Jellyfin URL, exactly as the device should reach it |
| `--device-id` | Device ID Moonfin uses. Keep it stable per device. |
| `--user` | User name or ID; repeat for each person on the device, in sign-in order |
| `--network` | IP or CIDR range the device reaches Jellyfin from (tailnet IP, or the subnet behind a site-to-site VPN); repeat for more |
| `--label` | Label for the grants on Moonbase's Quick Connect page |
| `--no-arm` | Send the configuration without arming grants, leaving sign-in to the normal code flow |
| `--lock` | Hide sign out, add user and server changes in Moonfin |
| `--revision` | `config_revision`; defaults to the current time, so every run counts as a change |
| `--package` | Moonfin's application ID, for a beta or test build |

Users already signed in on the device are skipped when arming.

## Security

- The device configuration holds no credentials, so it doesn't matter who
  can read it. (Headwind's stock launcher fetches configuration with a
  signature built from a secret compiled into its APK, so treat Headwind
  configuration as readable.)
- A grant is only as specific as its device ID and networks. Device IDs are
  chosen by the client, so make the networks as narrow as you can: a single
  tailnet address is best. Grants last 10 minutes at most and approve one
  request each.
- The adb path accepts configuration only from the shell or root user. Turn
  wireless debugging off afterwards.
