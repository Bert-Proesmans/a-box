# tests/guests

| File | Description |
| --- | --- |
| `default.nix` | Attrset of the guest VM tests, one attribute per test (`units`); `pkgs` and `guest` are threaded in from the repo root |
| `units.nix` | The `a-box-guests-units` VM test: a node with the guests module and a stand-in proxy, a stub console feeder and a test guest image, running `logger.py` then `guest.py` |
| `logger.py` | Test script: the console logger timestamps, sanitises and rotates the stream into files only it can reach, and flushes the last line when the console ends |
| `guest.py` | Test script: a Firecracker guest boots on nested KVM, its console is recorded, it reaches the proxy over vsock, and stopping it tears down proxy, logger and sockets |
| `proxy-stub.nix` | Test-node module standing in for the real proxy: answers each connection on the guest's vsock 3128 socket with the request line it received |
| `init.sh` | PID 1 of the test guest: the stub image init plus a background job that fetches through the host proxy over vsock |
