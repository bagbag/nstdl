# Rejects a string carrying store context — an interpolated Nix path, which
# would copy a secret into the world-readable store.
lib:
lib.types.addCheck lib.types.nonEmptyStr (
  path: lib.hasPrefix "/" path && !builtins.hasContext path
)
