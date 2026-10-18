"""Allowlist, credential injection and access log of one guest's proxy, as a mitmproxy addon (see addon.py).

Environment:
  A_BOX_POLICY          JSON file {"instance": "1", "domains": {"<entry>": {"inject": {"<header>": "<credential>"}}}}
  CREDENTIALS_DIRECTORY systemd credentials; <credential> is a file in it holding the header value

Entry: `host`, `*.host` (below it), `.host` (it and below), each optionally `:port`; no port means 80 and 443.
The most specific match wins: exact over wildcard, deeper suffix over shallower, explicit port over default.
Unmatched flows get 403. Any error in a hook blocks the flow.
"""

import json
import logging
import os
import socket
import sys

from mitmproxy import http

# Headers a client sends to the proxy itself; they must not travel on.
HOP_BY_HOP = ("Proxy-Authorization", "Proxy-Connection")

log = logging.getLogger("a_box_proxy")


def normalize_host(host: str) -> str:
    host = host.lower()
    return host[:-1] if host.endswith(".") else host


def parse_entry(key: str) -> tuple[str, bool, bool, tuple[int, ...]]:
    """(host, exact, below, ports). Raises ValueError for IP literals: their last label is numeric."""
    host, below, exact = key, False, True
    if host.startswith("*."):
        host, below, exact = host[2:], True, False
    elif host.startswith("."):
        host, below = host[1:], True

    ports = (80, 443)
    if ":" in host:
        host, port = host.rsplit(":", 1)
        if not (port.isascii() and port.isdigit() and 0 < int(port) < 65536):
            raise ValueError(f"invalid port in policy entry {key!r}")
        ports = (int(port),)

    last = host.rsplit(".", 1)[-1]
    if not host or ":" in host or last.isdigit() or last.startswith("0x"):
        raise ValueError(f"invalid host in policy entry {key!r}")
    return host, exact, below, ports


class Policy:
    def __init__(self, domains: dict[str, dict]):
        # (host, port) -> inject, for the host itself and for its subdomains.
        self.exact: dict[tuple[str, int], dict[str, str]] = {}
        self.below: dict[tuple[str, int], dict[str, str]] = {}

        # Entries without a port first, so an explicit port overwrites them.
        for key in sorted(domains, key=lambda k: ":" in k):
            host, exact, below, ports = parse_entry(key)
            inject = domains[key].get("inject", {})
            for port in ports:
                if exact:
                    self.exact[host, port] = inject
                if below:
                    self.below[host, port] = inject

    def lookup(self, host: str, port: int) -> dict[str, str] | None:
        """The inject map of the entry that allows host:port, or None."""
        host = normalize_host(host)
        if (host, port) in self.exact:
            return self.exact[host, port]
        while "." in host:
            host = host.partition(".")[2]
            if (host, port) in self.below:
                return self.below[host, port]
        return None


def read_secrets(policy: Policy, directory: str) -> dict[str, str]:
    """Credential name -> header value, for every credential the policy names."""
    names = {c for table in (policy.exact, policy.below) for inject in table.values() for c in inject.values()}
    secrets = {}
    for name in names:
        with open(os.path.join(directory, name), encoding="ascii") as f:
            value = f.read().rstrip("\r\n")
        # A header value is one printable ASCII line: anything else would be a bug or an injection.
        if not value or not all(" " <= c <= "~" for c in value):
            raise ValueError(f"credential {name}: empty or not printable ASCII")
        secrets[name] = value
    return secrets


def printable(text: str, limit: int = 200) -> str:
    return "".join(c if "!" <= c <= "~" else "?" for c in text[:limit])


def sd_notify(state: str) -> None:
    path = os.environ.get("NOTIFY_SOCKET")
    if not path:
        return
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
        s.connect("\0" + path[1:] if path.startswith("@") else path)
        s.send(state.encode())


class Guard:
    def __init__(self, instance: str, policy: Policy, secrets: dict[str, str]):
        self.instance = instance
        self.policy = policy
        self.secrets = secrets

    # Hooks ----------------------------------------------------------------------------------

    def running(self):
        # The listening sockets exist: the unit counts as started.
        sd_notify("READY=1")

    def http_connect(self, flow: http.HTTPFlow):
        self.guarded(flow, self.check_connect)

    def request(self, flow: http.HTTPFlow):
        self.guarded(flow, self.check_request)

    def responseheaders(self, flow: http.HTTPFlow):
        # Event streams (LLM APIs) are swallowed until the end unless streamed through.
        if flow.response.headers.get("content-type", "").startswith("text/event-stream"):
            flow.response.stream = True

    def response(self, flow: http.HTTPFlow):
        self.access(flow, flow.response.status_code if flow.response else 0)

    def error(self, flow: http.HTTPFlow):
        self.access(flow, 502)

    # Checks ---------------------------------------------------------------------------------

    def guarded(self, flow, check):
        try:
            reason = check(flow)
        except Exception as e:  # fail closed
            log.error("guest=%s check failed: %s", self.instance, e)
            reason = "internal error"
        if reason:
            flow.response = http.Response.make(
                403,
                f"a-box: {printable(flow.request.host)}:{flow.request.port} is blocked: {reason}\n",
                {"Content-Type": "text/plain", "Connection": "close"},
            )
            flow.metadata["a_box_blocked"] = reason
            self.access(flow, 403)

    def check_connect(self, flow) -> str | None:
        if self.policy.lookup(flow.request.host, flow.request.port) is None:
            return "not on this guest's allowlist"
        return None

    def check_request(self, flow) -> str | None:
        req = flow.request
        inject = self.policy.lookup(req.host, req.port)
        if inject is None:
            return "not on this guest's allowlist"

        # The proxy connects to req.host; a Host header that names something else would let a
        # server route the request elsewhere (domain fronting).
        if normalize_host(req.pretty_host) != normalize_host(req.host):
            return "Host header differs from the destination"

        for header in HOP_BY_HOP:
            req.headers.pop(header, None)

        # The guest's own copy of an injected header is replaced, never forwarded.
        for header, credential in inject.items():
            req.headers[header] = self.secrets[credential]
        if inject:
            flow.metadata["credential_injected"] = True
        return None

    # Log ------------------------------------------------------------------------------------

    def access(self, flow: http.HTTPFlow, status: int):
        """One line per flow; no query string, no header values."""
        if flow.metadata.get("a_box_logged"):
            return
        flow.metadata["a_box_logged"] = True

        req = flow.request
        path = "-" if req.method == "CONNECT" else printable(req.path.split("?", 1)[0])
        log.info(
            "guest=%s method=%s host=%s port=%d path=%s status=%d decision=%s credential_injected=%s",
            self.instance,
            printable(req.method, 16),
            printable(req.host),
            req.port,
            path,
            status,
            "blocked" if "a_box_blocked" in flow.metadata else "allowed",
            "true" if flow.metadata.get("credential_injected") else "false",
        )


def from_environment() -> Guard:
    with open(os.environ["A_BOX_POLICY"], encoding="utf-8") as f:
        config = json.load(f)
    policy = Policy(config["domains"])
    secrets = read_secrets(policy, os.environ.get("CREDENTIALS_DIRECTORY", ""))
    return Guard(config["instance"], policy, secrets)


def setup_logging() -> None:
    # Own handler: mitmproxy's terminal log is kept at warnings and above.
    handler = logging.StreamHandler(sys.stderr)
    handler.setFormatter(logging.Formatter("%(message)s"))
    log.addHandler(handler)
    log.setLevel(logging.INFO)
    log.propagate = False
