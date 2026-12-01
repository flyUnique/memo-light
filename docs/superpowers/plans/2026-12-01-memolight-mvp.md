# Memolight MVP Implementation Plan

> **For agentic workers:** Use Superpowers execution and test-driven development. Steps use checkboxes for tracking.

**Goal:** Ship a clickable two-platform prototype and a buildable native prototype for manual local-network photo backups.

**Architecture:** A local Swift package contains backup workflow, filesystem storage, and authenticated LAN connections. An Xcode project assembles native Mac and iPhone apps. The standalone browser prototype illustrates the same workflow with demo data.

**Tech Stack:** SwiftUI, Swift Package Manager, CryptoKit, ImageIO, PhotoKit, Network, Security, XCTest, HTML/CSS/JS.

**Spec:** [Local backup design](../specs/2026-12-01-memolight-local-backup-design.md)

## Global Constraints

- Manual, one-way per job, supports both directions on the same LAN. Preserve originals and completed copies.
- iOS 17 and macOS 14 minimum. Use real file bytes, SHA-256, atomic no-replace publication, and bounded reads.
- Mac stores copies in a chosen local folder. iPhone uses an in-app backup library and sharing.
- Keep a distinct version for the wire protocol and storage format. LAN apps require a verified paired session.

## Tasks

1. **Core and storage** (`Package.swift`, `Sources/BackupCore`, `Sources/BackupStorage`, `Tests/BackupStorageTests`). Start with cases for replay under another name, integrity mismatch, failed acknowledgement, and a racing duplicate. Introduce `PhotoSource`, `PhotoBody`, `BackupReceiver` and `PhotoDescriptor`. Check with `swift test`.
2. **LAN** (`Sources/BackupLAN`, `Tests/BackupLANTests`). Build explicit session roles, authenticated QR invitation, bounded message framing and a proxy conforming to `BackupReceiver`. Verify a loopback pair, rejection and commit acknowledgement. The App owns the UI for entering pairing and approving each direction.
3. **Native apps** (`Apps`, `Memolight.xcodeproj`). Connect a Photos source and Finder file source to the shared workflow, expose pairing, progress, retry and library views. Build Mac and iOS targets and exercise both on available runtime surfaces.
4. **Clickable prototype** (`Prototype/index.html`). Model device pairing, direction selection, progress, interruption, retry and backup library. Exercise both directions, same-batch replay and a narrow viewport.

## Review focus

- A lost acknowledgement and simultaneous commits of one digest both preserve exactly one complete file.
- Corrupt, partial and invalid media never become visible in the library.
- Verification of a pairing invitation precedes upload and mismatched protocol versions fail before writes.
- Switching direction keeps the receiver and chosen storage correct.
- Brand strings, both native build targets, and the browser demo are accessible from the project root.

## Native prototype alignment

- Mac presents direction selection, pairing, photo selection and backup progress in the workbench, with an inline backup library. iPhone uses persistent backup and library navigation.
- Each native transfer waits for the receiving user to approve the selected batch. The receiver sees real progress and the result. Both surfaces keep the retry and replay actions available for the current selection.
- Native UI uses real pairing and photos, with the prototype's colors, navigation, photo gallery and result counters. Cross-device handoff instructions replace the demo's simulated actions.
- Verify the new protocol with rejection and retry cases, and build both native targets.
