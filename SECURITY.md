# Security policy

## Update trust anchors

The production ed25519 root public keys are compiled into `updater/Sources/ArcAliveUpdateCore/Keys.swift` as `TrustAnchors.production`.

Each fingerprint is the SHA-256 of the raw 32-byte ed25519 public key (`scripts/RELEASING.md`, section 1):

- Root key 1 (key ID `0bca7dd8`, public key `N3OgVYz2LmykJiPvhDM1dCmxozHNe8k1x2ePA7HAmtk=`): `0bca7dd8f0fe4e02cac7e2e5645a827d8236b39ad35b888bae31b666561c24e6`
- Root key 2 (key ID `e71595d1`, public key `tJhpf23ujiMMV7Wz41rDmP4dGQMBQWGFTQ8trcW3OHQ=`): `e71595d1c7842b96f47073f0bf42ef24094d7c1e66b83662d9cbd53745a68a96`

The private root keys are never in this repository. Keep them offline and back up each one in two independent places. Test-only keys must never be added to production trust anchors or release artifacts.

## Reporting a vulnerability

Do not open a public issue for a vulnerability in the updater, installer, release process or signing infrastructure. Contact the repository owner privately through the contact listed on the owner's GitHub profile.

## Supply-chain rules

- Manifests are signed by a delegated ed25519 release key and verified against the two compiled-in root anchors.
- Assets are pinned by size, SHA-256, unpacked size, tree hash and signing certificate SHA-1.
- GitHub Releases that carry engine and runtime assets must be immutable. The installer release is the only release marked latest.
- Publication CI verifies envelopes, monotonicity, release notes, payload sidecars and asset availability before publishing the Pages tree.
