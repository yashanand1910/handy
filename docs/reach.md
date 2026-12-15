# Reaching your machine

agentd listens on `127.0.0.1:7787` only. Your phone needs an HTTPS URL that ends there.
Every request carries agentd's token, and the app only ever sends it to the machines you
paired or that belong to their [discovery group](machines.md).

## Tailscale (simplest)

With [Tailscale](https://tailscale.com) on the machine and your phone, and MagicDNS and HTTPS
certificates turned on in the admin console (DNS page); the command below also needs `jq`:

```sh
sudo tailscale serve --bg 7787
agentd setup https://$(tailscale status --json | jq -r .Self.DNSName | sed 's/\.$//')
```

The URL works only inside your tailnet, so the Tailscale app must be connected on the phone.

## Cloudflare tunnel

With a domain on Cloudflare, `cloudflared` and `jq`, a tunnel gives a public HTTPS URL
without opening a port:

```sh
cloudflared tunnel login
cloudflared tunnel create handy-mybox
cloudflared tunnel route dns handy-mybox handy-mybox.example.dev
cat > ~/.cloudflared/handy.yml <<YML
tunnel: handy-mybox
credentials-file: $HOME/.cloudflared/$(cloudflared tunnel list --name handy-mybox --output json | jq -r '.[0].id').json
ingress:
  - hostname: handy-mybox.example.dev
    service: http://127.0.0.1:7787
  - service: http_status:404
YML
cloudflared tunnel --config ~/.cloudflared/handy.yml run   # or as a service
```

Leave the tunnel running. In a second terminal:

```sh
agentd setup https://handy-mybox.example.dev
```

Name tunnels `handy-<machine>`: that's how agentd finds your other machines (see
[Several machines](machines.md)).

## Anything else

Any reverse proxy with a TLS certificate works (Caddy, nginx). Plain HTTP isn't accepted:
the token would travel in the clear.
