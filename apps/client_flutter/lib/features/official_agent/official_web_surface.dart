import 'dart:async';

/// Native web-view boundary for the official DSH page shell (R3/G2).
///
/// The controller owns the state machine; the surface owns one WebView-like
/// page: load, script evaluation, lifecycle events and the back/IME layering.
/// Production uses the Android WebView platform view in
/// `official_web_android_view.dart`; tests and evidence captures use fakes.
/// Nothing in the interface can type into the page, send a message or press
/// a web control: locating a session only calls the documented open bridge.

/// Result of asking the official page surface to consume one system back.
enum OfficialWebBackOutcome {
  /// The soft keyboard was visible and has been dismissed; stay in the page.
  imeHidden,

  /// A modal/popup inside the official page was open and has been closed;
  /// stay in the page.
  webLayerClosed,

  /// Nothing inside the page consumed the back; the shell returns to 鲸言.
  unhandled,
}

sealed class OfficialWebSurfaceEvent {
  const OfficialWebSurfaceEvent();
}

final class OfficialWebPageStarted extends OfficialWebSurfaceEvent {
  const OfficialWebPageStarted(this.uri);

  final Uri uri;
}

final class OfficialWebPageFinished extends OfficialWebSurfaceEvent {
  const OfficialWebPageFinished(this.uri);

  final Uri uri;
}

/// Main-frame load failure. [description] is a short, safe description; the
/// controller never shows raw URLs or platform internals.
final class OfficialWebPageFailed extends OfficialWebSurfaceEvent {
  const OfficialWebPageFailed({
    required this.code,
    required this.description,
    this.uri,
  });

  final String code;
  final String description;
  final Uri? uri;
}

/// One message posted by the page over a JS bridge channel
/// (`JingyuOfficialWebState`, `DshAppOpen`, `DshAppState`).
///
/// Named `OfficialWebSurfaceBridgeMessage` so it never collides with the
/// decoded `OfficialWebBridgeMessage` in `official_web_models.dart`.
final class OfficialWebSurfaceBridgeMessage extends OfficialWebSurfaceEvent {
  const OfficialWebSurfaceBridgeMessage(this.channel, this.raw);

  final String channel;
  final String raw;
}

/// The WebView renderer died (crashed or was reclaimed). The page is gone and
/// a new surface must be built before it can be shown again.
final class OfficialWebRendererGone extends OfficialWebSurfaceEvent {
  const OfficialWebRendererGone({required this.crashed});

  final bool crashed;
}

/// A navigation (external link, custom scheme, credentials in URL) was
/// blocked by the same-origin policy. The URI is already redacted.
final class OfficialWebNavigationBlocked extends OfficialWebSurfaceEvent {
  const OfficialWebNavigationBlocked(this.redactedTarget);

  final String redactedTarget;
}

abstract interface class OfficialWebSurface {
  /// Events from the page. Single-subscription; the controller listens for
  /// the surface's whole life.
  Stream<OfficialWebSurfaceEvent> get events;

  /// Loads [launchUri] in the existing page, replacing whatever was shown.
  Future<void> load(Uri launchUri);

  /// Reloads the current page (retry path).
  Future<void> reload();

  /// Runs a script built by `OfficialWebScripts` only. Never used for input.
  Future<void> evaluate(String javaScript);

  /// Suspends rendering/timers while the shell is returned to 鲸言. The page
  /// stays alive so drafts and scroll position survive re-entry.
  Future<void> pause();

  /// Resumes a paused page.
  Future<void> resume();

  /// Clears the official origin's local storage/cookies/history before a new
  /// identity or generation is shown, so no old session can be restored.
  ///
  /// Returns `true` when the platform could not clear origin storage yet
  /// because no same-origin document is loaded (API < 33 without
  /// `WebStorage.deleteOrigin`): the controller must then clear again after
  /// the page's first same-origin finish and reload once, still masked.
  /// Returns `false` when the origin storage was actually cleared. A real
  /// clear failure must throw (the controller refuses to load in that case).
  Future<bool> clearStorage();

  /// Layered system back: dismiss the soft keyboard first, then a modal/popup
  /// inside the page; only `unhandled` lets the shell return to 鲸言.
  Future<OfficialWebBackOutcome> handleSystemBack();

  /// Releases the native page. Called on close and when the generation/account
  /// changes; never on a plain return to 鲸言.
  Future<void> dispose();
}
