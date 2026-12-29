# Wax server

Lets devices share a Wax store without iCloud Drive, Dropbox or anything like them. Phones and web pages need one.

It keeps files that are sealed with a key that it never gets, and nothing else. Whoever runs it sees how many files
each store has, about how large they are and when they change, but not what is in them, and not whose they are. All
of it is in one SQLite database.

```sh
cargo build --release -p wax-server          # in v2
target/release/wax-server --key something-long
```

It listens on `127.0.0.1:8787`, where only the same computer reaches it. `--help` lists what can be set, and each has
an environment variable too. The key can have letters from a to z, digits and signs, but no spaces. Without a key, everybody who reaches the server can begin to keep a store on it.
Whoever has the code of a store that is there already needs no key.

Then, on one device and on each of the others:

```sh
wax sync start https://something-long@wax.example.com   # prints a code
wax sync join https://wax.example.com                   # asks for the code
```

## For other devices

The server speaks plain HTTP. Devices use that only within a home network, or one such as Tailscale: start it with
`--listen 0.0.0.0:8787` and give them an address such as `http://192.168.1.20:8787`. For everything else, there has to
be something in front of it that speaks HTTPS. [Caddy](https://caddyserver.com) needs two lines for that, and gets the
certificate by itself:

```
wax.example.com
reverse_proxy 127.0.0.1:8787
```

With Docker, from the folder `v2`:

```sh
docker build -t wax-server -f crates/wax-server/Dockerfile .
docker run -d -p 127.0.0.1:8787:8787 -v wax:/data -e WAX_SERVER_KEY=something-long wax-server
```

## Good to know

- A store may take 1 GB, and all of them 20 GB, unless you say otherwise. 100,000 short
  messages are about 30 MB. When there is no more room, devices say so, and what is forgotten still goes.
- If the server loses its database, or an old copy of it comes back, the devices put there what is missing. So a
  backup saves time, and nothing more. If the server has a key, the device that began to share has to come first,
  because the others do not have the key.
- What is forgotten on one device is deleted here as soon as that device shares, and no trace of it stays in the
  database. A backup of yours may still have it, sealed.
- If the last device stops sharing, everything of the store is deleted. If all devices of a store are lost, its files
  stay, because nobody can tell.
- It takes little memory, also with large files. Those that arrive wait on the disk until they are whole, beside the
  database, and take up to a quarter of what all stores may take, or 512 MB if that is more. Who sends or reads less
  than 17 KB in a second has to try again.
- It answers at most 1,000 connections at the same moment, and ends those on which nothing happens for two minutes. It
  does not count how often somebody asks. If everybody on the Internet can reach it, set a key, and let the server in
  front of it do that.
