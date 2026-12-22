# Security Policy

## Reporting a vulnerability

Please report security problems privately, not in a public issue or pull request.

Use GitHub's private vulnerability reporting for this repository: open
<https://github.com/lynjsx/lyn-ruby/security/advisories/new> (the **Security** tab, then
**Report a vulnerability**). Include the lyn-ruby version, what an attacker can do, and the smallest `.lynr`
file, request or script that shows it.

We aim to acknowledge a report within 5 working days and to tell you what we plan to do within 14. Once a fix is
released we publish an advisory and credit you, unless you would rather not be named.

## Supported versions

| Version | Supported |
| --- | --- |
| Latest minor release (0.x) | Yes: security fixes |
| Older releases | No: upgrade to the latest release |

Lyn is pre-1.0. Security fixes go into the latest release only.

## Scope

In scope: the `lyn-ruby` gem (the Rack app, Rails integration, compiler, Studio, Admin console, batteries) and
the browser runtime in `runtime/`.

Lyn Studio, the hot-reload endpoint and the Admin console without a password are development tools that answer only the
developer at the same computer. A way in for anyone else is a vulnerability, also with `--host 0.0.0.0` or through a
tunnel or proxy that says who it connects for. What passes on no address can't be told from the developer (`ssh -R`,
`ngrok tcp`, nginx with only `proxy_pass`): see [the Studio guide](docs/studio-lsp-testing.md#tunnels-and-proxies).
