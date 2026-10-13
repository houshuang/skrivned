# Skrivned

## Build & Install

Always use `./build.sh` to build and install. It builds release, copies to `~/.local/bin/`, and signs the binary with the self-signed `Skrivned Dev` code-signing certificate. Signing with a stable certificate (rather than ad-hoc) makes the codesign designated requirement `identifier + certificate` instead of a per-build `cdhash`, so macOS Accessibility permission persists across rebuilds. If the `Skrivned Dev` cert is missing (new machine), recreate it in Keychain Access → Certificate Assistant → Create a Certificate (Self Signed Root, Code Signing), then re-grant Accessibility once.
