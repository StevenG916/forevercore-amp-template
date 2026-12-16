# ForeverCore AMP template

A [CubeCoders AMP](https://cubecoders.com/AMP) template that builds and runs
[ForeverCore](https://github.com/Karrz1/ForeverCore) (branch `forever-bots`), a TrinityCore fork for the
World of Warcraft Forever client, with optional AI bot players. One instance runs everything:
MySQL (local socket only), the Battle.net login server and the world server, whose console is AMP's console.

Not included: a game client, the map data extracted from it, and the login server's TLS certificate.

## Add it to AMP

In ADS, Configuration → Instance Deployment → Configuration Repositories, add
`StevenG916/forevercore-amp-template:main`, fetch the latest templates, then create an instance of
**ForeverCore (WoW Forever)**. Run it in a container (the default on Linux): the container gets the compiler,
Boost and MySQL server packages.

## First setup

1. **Update** fetches the source, compiles it (about 1-2 hours the first time; later builds reuse a compile
   cache), creates the configs in `forever/server/etc`, creates the databases and downloads ForeverCore's world
   database release. The world server imports it on its first start, which takes a while.
2. **Map data**: copy your own WoW Forever client (the folder holding `Data` and `_forever_`) to
   `forever/client/` and run `forever-amp.sh extract` in the instance (this takes hours for the movement maps).
   Or copy existing `dbc gt maps vmaps mmaps cameras` folders into `forever/server/data/`.
3. **Login certificate**: the client logs in over HTTPS to a host name it trusts. Put the certificate chain and
   key in `forever/local/certs/bnetserver.cert.pem` and `bnetserver.key.pem`, set **Login Host Name** to the
   name in the certificate, and make that name resolve to this machine (for example a hosts-file line on each
   player's PC and on the AMP host).
4. **Start**. On the first start the realm row is created; restart once so the realm address is applied.
5. Create accounts in the console: `bnetaccount create <email> <password>` (the console log shows the password).

## Settings

Realm name and address, login host name, extra client builds to accept, map threads, database cache, compile
jobs, and the repository and branch to build. Everything else is in the config files under
`forever/server/etc` (`worldserver.conf`, `worldserver.conf.d/*.conf` for the bots, `bnetserver.conf`), which
belong to you: Update creates them only when missing. Each start rewrites only the database, folder and port
lines.

## Your own changes

- `forever/local/patches/core.patch`: changes to the source. Update resets the source to upstream, applies the
  patch, and stops with a clear message if it no longer fits.
- `forever/local/run.d/`: executable helper programs started next to the world server and stopped with it
  (they get `FOREVER_ROOT`, `FOREVER_BIN`, `FOREVER_SRC`). Good for a bot chat bridge.
- `FOREVER_NO_FETCH=1 forever-amp.sh update` rebuilds the current source plus the patch without fetching.

## Backups

Every start writes a database dump to `forever/backups/` first (the player databases: `playerbot`,
`characters`, `auth`), keeping 14. `forever-amp.sh dump` does the same while the server runs.
`forever-amp.sh import <folder>` loads `<db>.sql.gz` files into a stopped server, after a full restore point.
Point AMP's own backups at a copy of the newest dump rather than at `forever/mysql`, whose files are not
consistent while MySQL runs.

## Ports

TCP 8085 (world), 1119 (Battle.net), 8081 (login page). The realm address is the LAN address; play from
outside your network needs those forwarded plus a public login host name.
