{
  self ? (import ./llm-host.nix { }),
  # Version-pinned dependencies, managed through the "lon" CLI.
  # REF; https://github.com/nikstur/lon
  sources ? (import ./lon.nix),
}:
let
  lock = builtins.fromJSON (builtins.readFile ./lon.lock);

  # Collection of helper methods.
  # SEEALSO; https://noogle.dev
  lib = (import (sources.nixos + "/lib")).extend (
    final: _prev: {
      # WARN; Extend by namespacing additional functionality to not clobber symbols used by upstream/downstream code!s

      # Includes runTest and evalModules helpers.
      nixos = import (sources.nixos + "/nixos/lib") { lib = final; };
    }
  );

  _nixosSystemFunc = import (sources.nixos + "/nixos/lib/eval-config.nix");
  # Function that wraps system configuration into something to be eval'ed and built.
  nixosSystem =
    newArgs:
    _nixosSystemFunc (
      {
        inherit lib;
        system = null; # Deprecated
        pkgs = null; # Deprecated
      }
      // newArgs
    );
in
{
  # Setting outPath makes (toString self) work eg, "${self}/functionality.nix"
  outPath = ./.;

  system = nixosSystem {
    specialArgs = { inherit self sources lock; };
    modules = [
      (
        {
          modulesPath,
          sources,
          lock,
          lib,
          utils,
          pkgs,
          config,
          ...
        }:
        {
          system.stateVersion = "26.05";
          nixpkgs.hostPlatform = "x86_64-linux";
          nixpkgs.overlays = [
            (
              let
                latest = (import sources.nixpkgs) {
                  localSystem.system = pkgs.stdenv.hostPlatform.system;
                  config = config.nixpkgs.config // {
                    allowUnfreePredicate =
                      pkg:
                      builtins.elem (lib.getName pkg) [
                        "claude-code"
                      ];
                  };
                };
              in
              (final: prev: {
                inherit latest;
              })
            )
          ];

          imports = [
            (sources.disko + "/module.nix")
            (sources.preservation + "/module.nix")
            # TODO; Remove on completion of hardware config
            (modulesPath + "/installer/scan/not-detected.nix")
            ./systemd-dnssd.nix
            ./agent-vm-host-platform.nix
          ];

          system.requiredKernelConfig = [
            (config.lib.kernelConfig.isEnabled "ZRAM")
          ];
          boot.initrd = {
            enable = true;
            kernelModules = [
              "zram"
              "zstd"
            ];
            supportedFilesystems = [
              "btrfs"
              "ext4"
            ];
            systemd = {
              # DEBUG; Remove after succesful boot
              emergencyAccess = true;
              services.init-zram-root = {
                enable = true;
                description = "Initialize ZRAM Root Device";
                wantedBy = [ "initrd-root-device.target" ];
                before = [
                  "sysroot.mount"
                  "shutdown.target"
                ];
                after = [ "systemd-modules-load.service" ];
                conflicts = [
                  "initrd-switch-root.target"
                  "shutdown.target"
                ];

                unitConfig.FailureAction = "none";
                unitConfig.OnFailure = [ "emergency.target" ];
                unitConfig.DefaultDependencies = false;

                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  TimeoutStartSec = "15";
                  UMask = "0077";
                };

                script = ''
                  #!/bin/bash
                  set -euo pipefail

                  BACKING_DEV="/dev/disk/by-partlabel/zram-backing-device"
                  ZRAM_DEV="/dev/zram0"
                  SYS_BLOCK="/sys/block/$(basename "$ZRAM_DEV")"

                  while [ ! -b "$BACKING_DEV" ]; do
                    sleep 0.5
                  done

                  while [ ! -d "$SYS_BLOCK" ]; do
                    sleep 0.5
                  done

                  echo 'zstd' > "$SYS_BLOCK/comp_algorithm"
                  echo "$BACKING_DEV" > "$SYS_BLOCK/backing_dev"

                  # Set memory size (50% of RAM)
                  read _ total_kb _ < /proc/meminfo
                  echo $(( total_kb * 512 )) > "$SYS_BLOCK/disksize"

                  # Format partition
                  ${pkgs.e2fsprogs}/bin/mkfs.ext4 -F -L root -O ^has_journal "$ZRAM_DEV"
                '';
              };
            };
          };
          boot.kernelParams = [
            "zswap.enabled=0" # Using ZRAM
            "psi=1" # Send memory stats to userspace, used by systemd.oomd
          ];
          boot.kernel.sysctl = { };
          boot.kernel.sysfs = {
            kernel.mm.lru_gen = {
              enabled = "y";
              # If the kernel sees pages faulted back in within X milliseconds (aka thrashing), it will start
              # OOM killing instead!
              min_ttl_ms = "1000";
            };
          };

          # DO NOT setup another ZRAM device!
          zramSwap.enable = lib.mkForce false;
          services.zram-generator.enable = lib.mkForce false;
          virtualisation.hypervGuest.enable = true;

          fileSystems."/" = {
            device = "/dev/zram0";
            fsType = "ext4";
            # fsType = "tmpfs";
            neededForBoot = false;
            noCheck = true;
          };
          fileSystems."/nix".neededForBoot = true;
          fileSystems."/persistent".neededForBoot = true;
          boot.tmp.useTmpfs = false;

          # disko.devices.nodev = {
          #   "/" = {
          #     fsType = "tmpfs";
          #     mountOptions = [
          #       "size=25%"
          #       "mode=755"
          #     ];
          #   };
          # };

          disko.devices.disk.main = {
            device = "/dev/sda";
            type = "disk";

            content.type = "gpt";

            content.partitions.esp = {
              name = "ESP";
              size = "1G";
              type = "EF00";

              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };

            content.partitions.swap = {
              size = "4G";
              label = "zram-backing-device";
            };

            content.partitions.data = {
              name = "data";
              size = "100%";

              content = {
                type = "btrfs";
                extraArgs = [ "-f" ]; # Override existing partition

                # mountpoint = "/btrfs_pool";
                # # btrfs's top-level subvolume, internally has an id 5
                # # we can access all other subvolumes from this subvolume.
                # mountOptions = [ "subvolid=5" ];

                subvolumes = {
                  "@persistent" = {
                    mountpoint = "/persistent";
                    mountOptions = [
                      "compress=zstd"
                      "noatime"
                      "nodiratime"
                      "discard"
                      "nofail"
                    ];
                  };

                  "@nix" = {
                    mountpoint = "/nix";
                    mountOptions = [
                      "compress=zstd"
                      "noatime"
                      "nodiratime"
                      "discard"
                      "nofail"
                    ];
                  };
                };
              };
            };
          };

          preservation = {
            enable = true;

            preserveAt."/persistent" = {
              directories = [ ];

              files = [
                {
                  file = "/etc/machine-id";
                  inInitrd = true;
                  how = "symlink";
                  configureParent = true;
                  # D-bus breaks if this symlink points to nothing!
                  createLinkTarget = true;
                }
                {
                  file = "/etc/ssh/ssh_host_rsa_key";
                  how = "symlink";
                  configureParent = true;
                }
                {
                  file = "/etc/ssh/ssh_host_ed25519_key";
                  how = "symlink";
                  configureParent = true;
                }
              ];

              users.bert-proesmans = {
                directories = [
                  # { directory = ".ssh"; mode = "0700"; }
                  # NOTE; Holds the github token.
                  ".config"
                  ".local"
                ];
                files = [ ];
              };
            };
          };
          # Contents of machine-id at uninitialized state (before/during first boot) must be "uninitialized" exactly.
          # Creating an uninitialized file on persistent storage keeps first-boot semantics throughout systemd.
          boot.initrd.systemd.tmpfiles.settings.preservation."/sysroot/persistent/etc/machine-id".f.argument =
            "uninitialized\n";

          boot.kernelModules = [
            # Enables (nested) virtualization through hardware acceleration.
            # There is no harm in having both modules loaded at the same time, also no real overhead.
            # Necessary but not sufficient: this host runs as a guest itself
            # (virtualisation.hypervGuest.enable below) - /dev/kvm only works
            # if the outer hypervisor also has nested virt enabled for this
            # guest. See ./agent-vm-host-platform.nix for the boot-time
            # verification and dedicated vm-launcher device access.
            "kvm-amd"
            "kvm-intel"
          ];
          boot.loader.systemd-boot.enable = true;
          boot.loader.efi.canTouchEfiVariables = false;

          networking.hostName = "llm-host";
          networking.firewall.allowedTCPPorts = [ config.services.code-server.port ];

          security.sudo-rs = {
            enable = true;
            execWheelOnly = true;
            wheelNeedsPassword = true;
          };

          nix.settings = {
            max-jobs = 2;
            # cores = 2;
            connect-timeout = 5;
            log-lines = 25;
            experimental-features = [
              "nix-command"
              "flakes"
            ];
          };
          nix.registry.nixpkgs.to = {
            type = "path";
            path = sources.nixos;
            narHash = lock.sources.nixos.hash;
          };

          users.mutableUsers = false;
          users.users.bert-proesmans = {
            isNormalUser = true;
            description = "Bert Proesmans";
            password = "testing123"; # DEBUG
            extraGroups = [
              "wheel" # Enable 'sudo' for the user
              "systemd-journal" # Read the systemd service journal without sudo
              "kvm" # Access kvm control device
              config.users.groups.coders.name
            ];
            openssh.authorizedKeys.keys = [
              "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDOs8kDMMm/QFeELt79EG9akdfX7dlfRuTezwVEqbPsM bert@B-PC"
              "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILEeQ/KEIWbUKBc4bhZBUHsBB0yJVZmBuln8oSVrtcA5 bert@B-PC"
            ];
            packages = [ ];
          };
          users.groups.coders = {
            # description = "Shared ownership over code resources";
          };

          # Force be-latin keymap (= BE-AZERTY-ISO)
          services.xserver.xkb.layout = "be";
          services.xserver.xkb.variant = ""; # Explicitly empty!
          # NOTE; Make CAPSLOCK behave like on Windows, print numbers instead of uppercased special characters.
          services.xserver.xkb.options = "caps:digits_row";
          console.useXkbConfig = true;

          time.timeZone = "Europe/Brussels";
          i18n = {
            defaultLocale = lib.mkDefault "en_GB.UTF-8";
            extraLocales = [
              "en_GB.UTF-8/UTF-8"
              "nl_BE.UTF-8/UTF-8"
            ];
            # REF; https://man.archlinux.org/man/locale.7
            extraLocaleSettings = {
              LC_NUMERIC = lib.mkDefault "nl_BE.UTF-8";
              LC_TIME = lib.mkDefault "nl_BE.UTF-8";
              LC_MONETARY = lib.mkDefault "nl_BE.UTF-8";
              LC_PAPER = lib.mkDefault "nl_BE.UTF-8";
              LC_NAME = lib.mkDefault "nl_BE.UTF-8";
              LC_ADDRESS = lib.mkDefault "nl_BE.UTF-8";
              LC_TELEPHONE = lib.mkDefault "nl_BE.UTF-8";
              LC_MEASUREMENT = lib.mkDefault "nl_BE.UTF-8";
              LC_IDENTIFICATION = lib.mkDefault "nl_BE.UTF-8";
            };
          };

          environment.sessionVariables = {
            XDG_CACHE_HOME = "$HOME/.cache";
            XDG_CONFIG_HOME = "$HOME/.config";
            XDG_DATA_HOME = "$HOME/.local/share";
            XDG_STATE_HOME = "$HOME/.local/state";
            # Config for `gh`
            GIT_AUTHOR_NAME = "Bert-and-Bot";
            GIT_AUTHOR_EMAIL = "bot@proesmans.eu";
            GIT_COMMITTER_NAME = "Bert-and-Bot";
            GIT_COMMITTER_EMAIL = "bot@proesmans.eu";
          };

          environment.systemPackages = [
            pkgs.git
            pkgs.gh
            (pkgs.symlinkJoin {
              name = "agents-wrapped";
              paths = [
                pkgs.latest.claude-code
                pkgs.latest.omp
              ];
              nativeBuildInputs = [ pkgs.makeShellWrapper pkgs.gh ];
              postBuild = ''
                # WARN; '--set' fails to do the expected thing, expanding $HOME at command invocation, because
                # it's being resolved at build time (to /homeless-shelter).
                # The argument RUN with an export will do exactly what we expect, at runtime.
                wrapProgram $out/bin/claude \
                  --run 'export CLAUDE_CONFIG_DIR="$XDG_CONFIG_HOME/claude"' \
                  --run 'GH_TOKEN="$(gh auth token --user $GIT_AUTHOR_NAME)"' \
                  --set-default CLAUDE_CODE_DISABLE_AUTO_MEMORY 1 \
                  --set-default CLAUDE_CODE_ENABLE_TASKS 0

                # NOTE; $XDG_CONFIG_HOME ~= ~/.config
                # WARN; PI_CONFIG_DIR is used in path construction _relative_ to the home directory!
                # default: '.omp' => stored underneath XDG_CONFIG_HOME: '.config/omp'
                wrapProgram $out/bin/omp \
                  --run 'GH_TOKEN="$(gh auth token --user $GIT_AUTHOR_NAME)"' \
                  --set-default PI_CONFIG_DIR '.config/omp'
              '';
            })
            pkgs.yazi
            pkgs.bat
            # (pkgs.callPackage ./obsidian-mcp.nix { inherit sources; })
            pkgs.nil # Nix LSP
            pkgs.clang-tools # clangd (LSP)
            (pkgs.python3.withPackages (p: [ p.virtualenv ]))
            pkgs.nixfmt-rs # nixfmt
            # rust development tools
            pkgs.rustc
            pkgs.cargo
            pkgs.rustfmt
            pkgs.clippy
            pkgs.rust-analyzer # Rust LSP
          ];

          services.btrfs.autoScrub = {
            enable = true;
            interval = "weekly";
          };

          services.resolved = {
            enable = true;
            settings.Resolve = {
              # Disabled in favour of mDNS
              LLMNR = false;
              # mDNS responder and resolver
              MulticastDNS = true;
              Domains = [ "~." ];
            };
          };

          systemd.oomd = {
            enable = true;
            # NOTE; These high-level slices are set to 80% pressure, since they potentially hold the entire system.
            enableRootSlice = true;
            enableSystemSlice = true;
            enableUserSlices = true;
            settings.OOM = {
              DefaultMemoryPressureLimit = "60%"; # Systemd default
              DefaultMemoryPressureDurationSec = "20s"; # Fedora default
            };
          };
          # Keep cgroup accounting on so oomd and memory controls have full visibility.
          systemd.settings.Manager = {
            DefaultCPUAccounting = true;
            DefaultIOAccounting = true;
            DefaultMemoryAccounting = true;
            DefaultTasksAccounting = true;
          };
          systemd.services.systemd-logind.serviceConfig.MemoryLow = "64M";
          systemd.services.sshd.serviceConfig.MemoryLow = "64M";
          systemd.services.nix-daemon.serviceConfig = {
            MemoryHigh = "70%";
            MemoryMax = "90%";
          };

          systemd.dnssd.services = {
            ssh = {
              hostname = "%H";
              type = "_ssh._tcp";
              port = 22;
            };
          };

          services.openssh = {
            enable = true;
            allowSFTP = false;
            settings.PasswordAuthentication = false;
            settings.KbdInteractiveAuthentication = false;
            extraConfig = ''
              AllowTcpForwarding no
              X11Forwarding no
              AllowAgentForwarding no
              AllowStreamLocalForwarding no
              AuthenticationMethods publickey
            '';
          };

          systemd.services.systemd-machine-id-commit = {
            unitConfig.ConditionPathIsMountPoint = [
              ""
              "/persistent/etc/machine-id"
            ];
            serviceConfig.ExecStart = [
              ""
              "systemd-machine-id-setup --commit --root /persistent"
            ];
          };

          services.code-server = {
            # WARN; Assumes service runs in isolated network
            # ERROR; package code-server is NOT cached by Hydra! (2026-10)
            enable = false;
            host = "0.0.0.0";
            port = 4444; # Default
            auth = "none"; # "password" or "none"
            disableTelemetry = true;
            disableUpdateCheck = true;
            extraGroups = [ config.users.groups.coders.name ];

            package = pkgs.vscode-with-extensions.override {
              vscode = pkgs.code-server;
              vscodeExtensions = [
                pkgs.vscode-extensions.jnoortheen.nix-ide
                pkgs.vscode-extensions.rust-lang.rust-analyzer
                pkgs.vscode-extensions.thenuprojectcontributors.vscode-nushell-lang
              ];
            };

            # Extra packages to make available inside code-server terminal/environment
            # nushell; the extension's language server runs as `nu --lsp`.
            extraPackages = [ pkgs.nushell ];
          };

          services.openvscode-server = {
            # WARN: Assumes service runs in an isolated network
            enable = true;
            host = "0.0.0.0";
            port = 4444;
            # Disables token auth (equivalent to code-server's auth = "none")
            withoutConnectionToken = true;
            telemetryLevel = "crash";
            extraGroups = [ config.users.groups.coders.name ];

            package = pkgs.vscode-with-extensions.override {
              vscode = pkgs.openvscode-server;
              vscodeExtensions = [
                pkgs.vscode-extensions.jnoortheen.nix-ide
                pkgs.vscode-extensions.rust-lang.rust-analyzer
                pkgs.vscode-extensions.thenuprojectcontributors.vscode-nushell-lang
              ];
            };

            # Extra packages to make available inside openvscode-server terminal/environment
            # nushell; the extension's language server runs as `nu --lsp`.
            extraPackages = [ pkgs.nushell ];
          };

          # WARN; Sharing code/repositories between users is not that straightforward!
          # /srv/projects is created to ensure members of each group retain access.
          #
          # YOU MUST CONFIGURE GIT TO RUN IN SHARED ACCESS MODE (--shared group) !
          #
          # Per repository that is already initialised, run once;
          # git config core.sharedRepository group
          # 'group' is a literal, it modifies the internal file mask so git doesn't complain nor strip permissions.
          systemd.tmpfiles.rules =
            let
              group = config.users.groups.coders.name;
              dir = "/srv/projects";
            in
            [
              # Format: Type Path Mode User Group Age Argument
              # Mode 2770 = setgid bit (2), user rwx (7), group rwx (7), others none (0)
              "d ${dir} 2770 root ${group} - -"
              "A+ ${dir} - - - - group:${group}:rwx"

              # Default ACLs to ensure group write access for all new files/folders
              "A+ ${dir} - - - - default:group:${group}:rwx"
            ];
        }
      )
    ];
  };

  # agent-vm-host chunk 4 (docs/agent-vm-host/02-host-platform-todo.md):
  # boots the preflight check in a VM, proving both the healthy path and
  # the distinct-failure-per-condition negative path.
  platformMemoryPostureTest = import ./agent-vm-host-platform-test.nix {
    inherit lib;
    hostPkgs = self.system.pkgs;
  };

  installer =
    (nixosSystem {
      specialArgs = { inherit self sources; };
      modules = [
        (
          {
            modulesPath,
            lib,
            pkgs,
            config,
            ...
          }:
          {
            imports = [
              "${modulesPath}/installer/cd-dvd/installation-cd-minimal.nix"
              ./systemd-dnssd.nix
            ];

            boot.initrd.systemd.emergencyAccess = true;
            # Enables (nested) virtualization through hardware acceleration.
            # There is no harm in having both modules loaded at the same time, also no real overhead.
            boot.kernelModules = [
              "kvm-amd"
              "kvm-intel"
            ];
            # enable zswap to help with low memory systems
            boot.kernelParams = [
              "zswap.enabled=1"
              "zswap.max_pool_percent=50"
              "zswap.compressor=zstd"
              # recommended for systems with little memory
              "zswap.zpool=zsmalloc"
            ];
            boot.zfs.forceImportRoot = false; # Silence warning about unsafe default

            # Minimal-installer (useful for mDNS)
            networking.hostName = lib.mkForce "minstaller";
            nixpkgs.hostPlatform = lib.mkForce "x86_64-linux";
            system.stateVersion = lib.mkForce config.system.nixos.release;

            # Ensure sshd works
            systemd.services.sshd.wantedBy = [ "multi-user.target" ];
            users.users.nixos.openssh.authorizedKeys.keys = [
              "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDOs8kDMMm/QFeELt79EG9akdfX7dlfRuTezwVEqbPsM bert@B-PC"
              "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILEeQ/KEIWbUKBc4bhZBUHsBB0yJVZmBuln8oSVrtcA5 bert@B-PC"
            ];

            # Force be-latin keymap (= BE-AZERTY-ISO)
            services.xserver.xkb.layout = "be";
            services.xserver.xkb.variant = ""; # Explicitly empty!
            # NOTE; Make CAPSLOCK behave like on Windows, print numbers instead of uppercased special characters.
            services.xserver.xkb.options = "caps:digits_row";
            console.useXkbConfig = true;

            time.timeZone = "Europe/Brussels";
            i18n = {
              defaultLocale = lib.mkDefault "en_GB.UTF-8";
              extraLocales = [
                "en_GB.UTF-8/UTF-8"
                "nl_BE.UTF-8/UTF-8"
              ];
              # REF; https://man.archlinux.org/man/locale.7
              extraLocaleSettings = {
                LC_NUMERIC = lib.mkDefault "nl_BE.UTF-8";
                LC_TIME = lib.mkDefault "nl_BE.UTF-8";
                LC_MONETARY = lib.mkDefault "nl_BE.UTF-8";
                LC_PAPER = lib.mkDefault "nl_BE.UTF-8";
                LC_NAME = lib.mkDefault "nl_BE.UTF-8";
                LC_ADDRESS = lib.mkDefault "nl_BE.UTF-8";
                LC_TELEPHONE = lib.mkDefault "nl_BE.UTF-8";
                LC_MEASUREMENT = lib.mkDefault "nl_BE.UTF-8";
                LC_IDENTIFICATION = lib.mkDefault "nl_BE.UTF-8";
              };
            };

            services.resolved = {
              enable = true;
              settings.Resolve = {
                # Disabled in favour of mDNS
                LLMNR = false;
                # mDNS responder and resolver
                MulticastDNS = true;
                Domains = [ "~." ];
              };
            };

            systemd.dnssd.services = {
              ssh = {
                hostname = "%H";
                type = "_ssh._tcp";
                port = 22;
              };
            };

            environment.systemPackages = [
              (pkgs.writeShellApplication {
                name = "quick-install";
                runtimeInputs = [ pkgs.nixos-install-tools ];
                text = ''
                  echo "===================================================="
                  echo "            NixOS Off-line Installation             "
                  echo "===================================================="
                  echo "This script will execute the following steps:"
                  echo "  1. Partition and format the target storage drive."
                  echo "  2. Mount the target partitions to /mnt."
                  echo "  3. Copy the pre-built system closure from /nix/store."
                  echo "  4. Install the bootloader and finalize configuration."
                  echo ""
                  echo "WARNING: All data on the target drive will be wiped."
                  echo "===================================================="
                  echo ""

                  read -r -p "Press [Enter] to begin installation (or Ctrl+C to abort)..."

                  echo "Starting.."
                  ${self.system.config.system.build.diskoScript}
                  echo "Filesystems prepared.."


                  nixos-install --system ${self.system.config.system.build.toplevel} --no-root-passwd --no-channel-copy
                  echo "System closure installed.."

                  echo "DONE. Please reboot the computer"
                '';
              })
            ];

            # Make the image as small as possible #
            isoImage.storeContents = [ self.system.config.system.build.toplevel ];
            # Faster and (almost) equally as good compression
            isoImage.squashfsCompression = lib.mkForce "zstd -Xcompression-level 15";

            networking.wireless.enable = lib.mkForce false;
            documentation.enable = lib.mkForce false;
            documentation.nixos.enable = lib.mkForce false;
            documentation.man.man-db.enable = lib.mkForce false;

            # Drop ~400MB firmware blobs from nix/store, but this will make the host not boot on bare-metal!
            hardware.enableRedistributableFirmware = lib.mkForce false;

            # ERROR; The mkForce is required to _reset_ the lists to empty! While the default
            # behaviour is to make a union of all list components!
            # No GCC toolchain
            system.extraDependencies = lib.mkForce [ ];
            # Remove default packages not required for a bootable system
            environment.defaultPackages = lib.mkForce [ ];
            # prevents shipping nixpkgs, unnecessary if system is evaluated externally
            nix.registry = lib.mkForce { };

            # Remove references to Filesystem Hierarchy Standard (FHS) compatibility shims, this makes FHS at runtime impossible
            environment.ldso = lib.mkForce null;
            environment.ldso32 = lib.mkForce null;
          }
        )
      ];
    }).config.system.build.isoImage;
}
