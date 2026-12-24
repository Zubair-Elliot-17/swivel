# Plan

## Goal
A personal, local, improved Tangerine: same drag + modifier + wheel flow, built on system frameworks.

## Milestones
1. **Prototype the gesture:** menu-bar app that detects a file drag, shows the wheel on a modifier tap, and logs the chosen slice on drop. No conversion yet.
2. **Image conversions:** PNG / JPEG / HEIC / WebP / TIFF via ImageIO, output next to the source.
3. **PDF + OCR:** images to PDF, PDF to images, text from image (Vision).
4. **Audio / video:** AVFoundation exports (MP4, HEVC, MOV, GIF, M4A, WAV).
5. **Polish:** settings, launch at login, per-type wheel layouts.
6. **Trash and trigger:** move the original to the Trash after a full conversion, choice of trigger key.
7. **Release:** Swivel 1.0: packaging, welcome window, private logs.

All seven are merged; 1.0.0 is released.

## Decided
- **Improvements over Tangerine:** batch drops, a no-drag Finder tap, per-type wheel layouts, progress with Cancel, and a Trash option that keeps anything not fully converted. No custom presets or Shortcuts actions.
- **Distribution:** unsandboxed, signed with a self-made certificate, shared through GitHub Releases. No App Store.

## Open questions
- Notarization needs a paid Developer ID: worth it?
