# Android client evidence index

The current client scope is Android. This directory keeps Android device records, reproducible widget-render comparisons, and their stated limitations.

- [Android private AI on-device record](android-private-ai/README.md): physical-device settings comparison and offline/sync boundaries.
- [Android and emulator closeout](device-acceptance-final/README.md): the recorded device, API, and unimplemented acceptance boundaries.
- [Android full-offline comparison](android-full-offline/README.md): matched offline home, private chat, and voice-call states.
- [Android local-model screen](android-local-model/after-dark/local-model-page.png): dark-viewport capture of the local-model page; the enclosing capture record identifies the fixture and limitations.
- [Plugin UI and runtime records](plugin-ui/README.md), [plugin production wiring](plugin-production/README.md), and [Agent/MCP](plugin-agent-mcp/README.md): synthetic plugin fixtures and their non-device limitations.
- [UI redesign comparisons](ui-redesign-v2/README.md): reproducible widget-render Before/After sets for the v2 shell.

Widget-harness PNGs are renders of the production widget tree with synthetic fixtures unless a record explicitly identifies a physical device. They do not establish Android-device acceptance, live-provider behavior, accessibility sign-off, or complete product readiness. Each subdirectory's README is the authority for its scene, revision, viewport, and remaining limitations.
