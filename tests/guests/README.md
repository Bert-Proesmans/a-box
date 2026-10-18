# tests/guests

| File | Description |
| --- | --- |
| `default.nix` | Attrset of the guest VM tests, one attribute per test (`units`); `pkgs` and `guest` are threaded in from the repo root |
| `units.nix` | The `a-box-guests-units` VM test: a node with the guests module and a stub console feeder, running `logger.py` then `guest.py` |
| `logger.py` | Test script: the console logger timestamps, sanitises and rotates the stream into files only it can reach, and flushes the last line when the console ends |
| `guest.py` | Test script: a Firecracker guest boots on nested KVM, its console is recorded, and stopping it tears down logger and sockets |
