# Security policy

## Update trust anchors

The production ed25519 root public keys are compiled into `updater/Sources/ArcAliveUpdateCore/Keys.swift` as `TrustAnchors.production`.

Placeholders until the one-time key ceremony is run:

- Root key 1 SHA-256 fingerprint: `TODO-ROOT-1-FINGERPRINT`
- Root key 2 SHA-256 fingerprint: `TODO-ROOT-2-FINGERPRINT`

The private root keys are never in this repository. Keep them offline and back up each one in two independent places. Test-only keys must never be added to production trust anchors or release artifacts.

## Reporting a vulnerability

Do not open a public issue for a vulnerability in the updater, installer, release process or signing infrastructure. Contact the repository owner privately through the contact listed on the owner's GitHub profile.

## Supply-chain rules

- Manifests are signed by a delegated ed25519 release key and verified against the two compiled-in root anchors.
- Assets are pinned by size, SHA-256, unpacked size, tree hash and signing certificate SHA-1.
- GitHub Releases that carry engine and runtime assets must be immutable. The installer release is the only release marked latest.
- Publication CI verifies envelopes, monotonicity, release notes, payload sidecars and asset availability before publishing the Pages tree.
