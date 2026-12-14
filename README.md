# NexusAI

A native iOS AI agent app with an on-device Alpine Linux sandbox.

NexusAI is written in native Swift (no web shell). It runs a single-agent
tool-calling loop against a model provider you configure with your own API
key, and gives the agent a real local workspace on the phone:

- **Alpine Linux sandbox** (ish-arm64 engine): shell, `apk`, Python and
  Node.js, with a persistent workspace
- **True PTY terminal** in the app
- **Native commands** the agent can call: calendar, weather, speech and
  other iOS capabilities, with honest reporting where free signing limits
  an entitlement (HealthKit, HomeKit, NFC)
- **Attachments and file picker**, in-place text selection, and screenshots
  shown inline in chat
- **Bring your own provider**: OpenAI-compatible endpoints, configured
  in-app; your key stays on your device

## Building

The project is generated with XcodeGen (`project.yml`). CI builds an
unsigned IPA on GitHub Actions (macOS) and uploads it as a build artifact.
Install the IPA with AltStore or a similar sideloading tool, which re-signs
it on device with your own Apple ID.

## Status

Personal project, actively developed and used daily by its maintainer.
Build 28 is the current accepted build.

## License

The sandbox engine (ish-arm64) is GPLv3; see the LICENSE file.
