# MacTern remote shell tools

MacTern launches Mosh 1.4.0 and OpenSSH Portable 10.6p2 as separate executables. Mosh runs over a terminal PTY. OpenSSH also supplies `ssh-keygen`, `scp` and `ssh-sk-helper`. Each helper has arm64 and x86_64 slices and targets macOS 14 or later. A normal Xcode build uses the checked-in runtime and signs its helpers. The installed app carries their license notices and corresponding source under `Contents/Resources/RemoteShell`.

The Mosh client uses macOS CommonCrypto for AES and links Protocol Buffers and Abseil statically. OpenSSH links LibreSSL statically. The bundled OpenSSH uses `/etc/ssh` and `~/.ssh/config`. The alternate System OpenSSH setting also makes Apple-specific features, including Apple's `UseKeychain` directive, available to profiles that depend on them.

To rebuild the runtime, use Xcode's macOS tools, CMake 4.1 or later and pkgconf/pkg-config. The source archives and their pinned SHA-256 digests are included. Build on an Apple Silicon Mac with Rosetta or an Intel Mac with a toolchain and SDK supporting both slices.

```sh
sh Vendor/RemoteShell/build-runtime.sh /tmp/mactern-runtime-build Vendor/RemoteShell/runtime.tar.gz
```

The output contains Universal 2 helpers and license notices. Build MacTern with the shared Xcode scheme to embed and sign them. When updating the runtime, update the archives, digests and Xcode input list together. MacTern ships the Mosh client. The SSH host supplies its own `mosh-server`.
