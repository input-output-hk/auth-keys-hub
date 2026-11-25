list:
  just -l

# Unit tests, no network access required
test:
  crystal spec

# Build, unit tests, and the NixOS integration test
check:
  nix flake check -L

fmt:
  nix fmt
