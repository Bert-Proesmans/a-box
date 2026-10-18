{ pkgs, guest }:
{
  # Guest units that need Firecracker on nested KVM: console logger, guest lifecycle.
  units = import ./units.nix { inherit pkgs guest; };
}
