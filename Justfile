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

# Regenerate docs/options.md after changing module options
docs:
  install -m644 "$(nix build .#options-doc --no-link --print-out-paths)" docs/options.md
