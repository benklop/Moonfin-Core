# Provisioning Moonfin on a device

`moonfin_provision.py` signs Moonfin in on a device set up for someone else, so
it opens on their account with nothing typed on it. It mints a Jellyfin token
per user and hands them to Moonfin through managed configuration (Headwind MDM)
or `adb`. Python 3.8+, standard library only.

## What the server needs

- Jellyfin 10.9 or later with Quick Connect on (Dashboard > General).
- An admin API key (Dashboard > API Keys), in `JELLYFIN_API_KEY`. It can issue
  tokens for any user, so keep it off the devices.
- Every user to provision must already exist in Jellyfin. LDAP and SSO users
  exist once they have signed in once or been synced.

## Modes

```sh
export JELLYFIN_API_KEY=...

# Print the JSON Moonfin reads, to check it or deliver it yourself
./moonfin_provision.py --server https://jellyfin.example --device-id tv-1 --user alice print

# No MDM: push over adb (wireless debugging on, then turn it off afterwards)
./moonfin_provision.py --server https://jellyfin.example --device-id tv-1 \
    --user alice --user bob --default-user alice adb --serial 192.168.1.50:5555

# Headwind MDM: saved as Moonfin's managed configuration for one device
export HEADWIND_PASSWORD=...
./moonfin_provision.py --server https://jellyfin.example --device-id hmdm-12 \
    --user alice --user bob --lock headwind --url https://mdm.example --login admin --device 12

# Lost or given-away device: end every token on it
./moonfin_provision.py --server https://jellyfin.example --device-id hmdm-12 revoke
```

Options shared by every mode:

| Option | Meaning |
| --- | --- |
| `--server` | Jellyfin URL, exactly as the device should reach it |
| `--device-id` | Jellyfin device ID the tokens are bound to. Keep it stable per device. |
| `--device-name` | Name in Dashboard > Devices (default: the device ID) |
| `--user` | User name or ID; repeat for each person on the device |
| `--default-user` | User Moonfin opens on |
| `--lock` | Hide sign out, add user and server changes in Moonfin |
| `--revision` | `config_revision`; defaults to the current time, so every run applies |
| `--package` | Moonfin's application ID, for a beta or test build |

## Changing who is on a device

Run the script again with the new list of users. Moonfin adds the new ones and
signs out the ones no longer listed. Each run issues fresh tokens, and Jellyfin
ends the previous token for the same user and device ID.

In Headwind mode the script also ends, on the server, the tokens of users that
the previous configuration held and this one drops. In adb mode it can't read
the old configuration back, so end a removed user's token yourself under
Dashboard > Devices, or run `revoke` and provision the remaining users again.

## Security

The tokens are full sign-ins for their users. Whoever can read Moonfin's
configuration can use them.

- **Headwind:** the stock launcher fetches its configuration with a signature
  built from a secret compiled into the APK, `changeme-C3z9vi54` unless you
  build your own launcher. Treat the configuration as readable by anyone who
  can reach the Headwind server and knows a device number. Keep the server on
  a private network (a tailnet with an ACL limited to your devices) rather
  than the public internet.
- **adb:** the configuration is accepted only from the shell or root user and
  stored in Moonfin's private storage. Turn wireless debugging off afterwards.
