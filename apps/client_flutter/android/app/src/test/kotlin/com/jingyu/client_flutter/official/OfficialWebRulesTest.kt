package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G2 platform-shell rules tests (pure JVM, no Android framework needed).
 *
 * Acceptance coverage: loopback-only hosts and dynamic ports, scheme/host/port
 * same-origin, rejection of credentials / external hosts / custom schemes /
 * malformed URLs, origin-only redaction of URLs (never the token), bridge
 * channel + main-frame origin gating (including the WebMessageListener
 * `isMainFrame` + `sourceOrigin` path), per-origin cookie expiry header name
 * parsing (cookie/Live2D storage of other WebViews must stay untouched), the
 * same-origin document-storage clear script (localStorage/sessionStorage plus
 * best-effort Cache Storage / service workers) and the structured
 * `clearStorage` reply (`cleared` / `needsDocumentClear`), and the layered-back
 * probe contract.
 */
class OfficialWebRulesTest {

    // --- loopback hosts --------------------------------------------------------

    @Test
    fun loopbackHostsAcceptOnlyTheExactLoopbackNames() {
        assertTrue(OfficialWebRules.isLoopbackHost("127.0.0.1"))
        assertTrue(OfficialWebRules.isLoopbackHost("localhost"))
        assertTrue(OfficialWebRules.isLoopbackHost("LOCALHOST"))
        assertTrue(OfficialWebRules.isLoopbackHost("::1"))
        assertTrue(OfficialWebRules.isLoopbackHost("[::1]"))

        assertFalse(OfficialWebRules.isLoopbackHost(""))
        assertFalse(OfficialWebRules.isLoopbackHost("0.0.0.0"))
        assertFalse(OfficialWebRules.isLoopbackHost("127.0.0.2"))
        assertFalse(OfficialWebRules.isLoopbackHost("localhost.evil.com"))
        assertFalse(OfficialWebRules.isLoopbackHost("127.0.0.1.evil.com"))
        assertFalse(OfficialWebRules.isLoopbackHost("example.com"))
        assertFalse(OfficialWebRules.isLoopbackHost("[::2]"))
        assertFalse(OfficialWebRules.isLoopbackHost("127.0.0.1:8080"))
    }

    // --- originOf --------------------------------------------------------------

    @Test
    fun originOfDerivesTheOriginFromAnyDynamicLoopbackPort() {
        assertEquals(
            "http://127.0.0.1:51234",
            OfficialWebRules.originOf("http://127.0.0.1:51234/?token=launch-secret"),
        )
        assertEquals(
            "http://127.0.0.1:4001",
            OfficialWebRules.originOf("http://127.0.0.1:4001/some/path?x=1#frag"),
        )
        assertEquals(
            "http://localhost:8080",
            OfficialWebRules.originOf("http://localhost:8080/"),
        )
        assertEquals(
            "https://127.0.0.1:8443",
            OfficialWebRules.originOf("https://127.0.0.1:8443/"),
        )
        assertEquals(
            "http://[::1]:9090",
            OfficialWebRules.originOf("http://[::1]:9090/?token=t"),
        )
        // No explicit port: the origin carries no port either.
        assertEquals("http://127.0.0.1", OfficialWebRules.originOf("http://127.0.0.1/"))
        assertEquals("https://127.0.0.1", OfficialWebRules.originOf("https://127.0.0.1/path"))
        // Hosts are normalized to lower case in the origin.
        assertEquals("http://localhost", OfficialWebRules.originOf("http://LOCALHOST/"))

        // The origin never contains the token, path, query or fragment.
        val origin = OfficialWebRules.originOf("http://127.0.0.1:5555/?token=very-secret-token")
        assertEquals("http://127.0.0.1:5555", origin)
        assertFalse(origin!!.contains("very-secret-token"))
        assertFalse(origin.contains("token"))
        assertFalse(origin.contains("?"))
    }

    @Test
    fun originOfDoesNotHardcodeAPort() {
        val a = OfficialWebRules.originOf("http://127.0.0.1:43001/")
        val b = OfficialWebRules.originOf("http://127.0.0.1:43002/")
        assertEquals("http://127.0.0.1:43001", a)
        assertEquals("http://127.0.0.1:43002", b)
        assertNotEquals(a, b)
    }

    @Test
    fun originOfRejectsCredentialsExternalSchemesAndMalformedUrls() {
        assertNull(OfficialWebRules.originOf("http://user:demo@127.0.0.1:8080/"))
        assertNull(OfficialWebRules.originOf("http://user@127.0.0.1:8080/"))
        assertNull(OfficialWebRules.originOf("http://@127.0.0.1:8080/"))
        assertNull(OfficialWebRules.originOf("http://127.0.0.1:demo@evil.com/"))
        assertNull(OfficialWebRules.originOf("http://127.0.0.1@evil.com:8080/"))
        assertNull(OfficialWebRules.originOf("https://example.com/"))
        assertNull(OfficialWebRules.originOf("http://0.0.0.0:8080/"))
        assertNull(OfficialWebRules.originOf("http://localhost.evil.com:8080/"))
        assertNull(OfficialWebRules.originOf("file:///etc/passwd"))
        assertNull(OfficialWebRules.originOf("javascript:alert(1)"))
        assertNull(OfficialWebRules.originOf("data:text/html,<h1>x</h1>"))
        assertNull(OfficialWebRules.originOf("about:blank"))
        assertNull(OfficialWebRules.originOf("myapp://open?session=1"))
        assertNull(OfficialWebRules.originOf("//127.0.0.1:8080/"))
        assertNull(OfficialWebRules.originOf("http://"))
        assertNull(OfficialWebRules.originOf(""))
        assertNull(OfficialWebRules.originOf("not a url"))
        assertNull(OfficialWebRules.originOf("http://127.0.0.1:0/"))
        assertNull(OfficialWebRules.originOf("http://127.0.0.1:65536/"))
    }

    // --- isSameOrigin ----------------------------------------------------------

    @Test
    fun sameOriginRequiresSchemeHostAndEffectivePort() {
        val origin = "http://127.0.0.1:8080"
        assertTrue(OfficialWebRules.isSameOrigin(origin, "http://127.0.0.1:8080/"))
        assertTrue(OfficialWebRules.isSameOrigin(origin, "http://127.0.0.1:8080/?token=t"))
        assertTrue(OfficialWebRules.isSameOrigin(origin, "http://127.0.0.1:8080/session/abc#frag"))
        assertTrue(OfficialWebRules.isSameOrigin("http://127.0.0.1:8080/", "http://127.0.0.1:8080/x"))

        // Host, scheme and port must all match; localhost is not 127.0.0.1.
        assertFalse(OfficialWebRules.isSameOrigin(origin, "http://localhost:8080/"))
        assertFalse(OfficialWebRules.isSameOrigin(origin, "http://127.0.0.1:8081/"))
        assertFalse(OfficialWebRules.isSameOrigin(origin, "https://127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isSameOrigin(origin, "http://127.0.0.1/"))
        assertFalse(OfficialWebRules.isSameOrigin(origin, "http://127.0.0.1.evil.com:8080/"))
        assertFalse(OfficialWebRules.isSameOrigin(origin, "http://127.0.0.1:80800/"))

        // Default ports are equivalent to an omitted port, but not across schemes.
        assertTrue(OfficialWebRules.isSameOrigin("http://127.0.0.1", "http://127.0.0.1:80/x"))
        assertTrue(OfficialWebRules.isSameOrigin("http://127.0.0.1:80", "http://127.0.0.1/x"))
        assertTrue(OfficialWebRules.isSameOrigin("https://127.0.0.1", "https://127.0.0.1:443/x"))
        assertFalse(OfficialWebRules.isSameOrigin("http://127.0.0.1:443", "https://127.0.0.1:443/x"))
        assertFalse(OfficialWebRules.isSameOrigin("https://127.0.0.1:443", "http://127.0.0.1:443/x"))

        // IPv6 loopback.
        assertTrue(OfficialWebRules.isSameOrigin("http://[::1]:8080", "http://[::1]:8080/x"))
        assertFalse(OfficialWebRules.isSameOrigin("http://[::1]:8080", "http://127.0.0.1:8080/x"))
    }

    @Test
    fun sameOriginRejectsCredentialsAndNonLoopbackOrigins() {
        assertFalse(
            OfficialWebRules.isSameOrigin(
                "http://127.0.0.1:8080",
                "http://user:demo@127.0.0.1:8080/",
            ),
        )
        assertFalse(
            OfficialWebRules.isSameOrigin(
                "http://user@127.0.0.1:8080",
                "http://127.0.0.1:8080/",
            ),
        )
        // External origins are never "same origin" for the official page, even
        // when both sides name the same external site.
        assertFalse(
            OfficialWebRules.isSameOrigin("https://example.com", "https://example.com/path"),
        )
        assertFalse(
            OfficialWebRules.isSameOrigin("http://0.0.0.0:8080", "http://0.0.0.0:8080/"),
        )
        assertFalse(OfficialWebRules.isSameOrigin("http://127.0.0.1:8080", "javascript:void(0)"))
        assertFalse(OfficialWebRules.isSameOrigin("http://127.0.0.1:8080", "file:///etc/passwd"))
        assertFalse(OfficialWebRules.isSameOrigin("http://127.0.0.1:8080", "about:blank"))
        assertFalse(OfficialWebRules.isSameOrigin("not an origin", "http://127.0.0.1:8080/"))
    }

    // --- isAllowedLoadUrl ------------------------------------------------------

    @Test
    fun loadUrlAllowsOnlyLoopbackHttpUrlsWithoutCredentials() {
        assertTrue(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:8080/?token=abc"))
        assertTrue(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:8080/"))
        assertTrue(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:51000"))
        assertTrue(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1/"))
        assertTrue(OfficialWebRules.isAllowedLoadUrl("https://127.0.0.1:8443/?token=abc"))
        assertTrue(OfficialWebRules.isAllowedLoadUrl("http://localhost:3000/?token=abc"))
        assertTrue(OfficialWebRules.isAllowedLoadUrl("http://[::1]:3000/?token=abc"))
        assertTrue(OfficialWebRules.isAllowedLoadUrl("HTTP://LOCALHOST:3000/"))

        // Credentials never reach the WebView, not even an empty user name.
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://user:demo@127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://user@127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://@127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:demo@evil.com/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://u:p@localhost:8080/"))

        // External hosts and look-alikes.
        assertFalse(OfficialWebRules.isAllowedLoadUrl("https://example.com/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://0.0.0.0:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.2:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://localhost.evil.com:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1.evil.com:8080/"))
        assertFalse(
            OfficialWebRules.isAllowedLoadUrl("http://evil.com/?next=http://127.0.0.1:8080/"),
        )

        // Non-http(s) schemes, including custom app schemes.
        assertFalse(OfficialWebRules.isAllowedLoadUrl("file:///etc/passwd"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("content://com.example/x"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("javascript:alert(1)"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("data:text/html,<h1>x</h1>"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("about:blank"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("ftp://127.0.0.1:21/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("ws://127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("myapp://open?session=1"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("jingyu://official"))

        // Malformed / out-of-range.
        assertFalse(OfficialWebRules.isAllowedLoadUrl(""))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("   "))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("//127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:0/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:70000/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:80 80/"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("http://127.0.0.1:8080/a b"))
        assertFalse(OfficialWebRules.isAllowedLoadUrl("not a url"))
    }

    // --- isAllowedNavigation ---------------------------------------------------

    @Test
    fun navigationStaysOnTheSameLoopbackOrigin() {
        val origin = "http://127.0.0.1:8080"
        assertTrue(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1:8080/"))
        assertTrue(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1:8080/?token=abc"))
        assertTrue(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1:8080/session/s-1"))
        assertTrue(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1:8080/x?y=1#z"))
        assertTrue(OfficialWebRules.isAllowedNavigation("http://127.0.0.1:8080/", "http://127.0.0.1:8080/a"))

        // Same host, default port equivalence.
        assertTrue(OfficialWebRules.isAllowedNavigation("http://127.0.0.1", "http://127.0.0.1:80/x"))
        assertTrue(OfficialWebRules.isAllowedNavigation("https://localhost:443", "https://localhost/x"))

        // Other ports/hosts/schemes are blocked.
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1:8081/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "http://localhost:8080/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "https://127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1.evil.com:8080/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "http://127.0.0.1:demo@evil.com/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "https://example.com/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "https://example.com/?next=http://127.0.0.1:8080/"))

        // Credentials in the candidate URL are blocked even on the right host.
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "http://user:demo@127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "http://@127.0.0.1:8080/"))

        // Custom schemes, history/javascript/data URLs and blank pages.
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "javascript:history.back()"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "file:///etc/passwd"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "content://x/y"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "data:text/html,x"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "mailto:a@b.c"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "tel:123"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "intent://x#Intent;end"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "about:blank"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "myapp://open"))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, ""))
        assertFalse(OfficialWebRules.isAllowedNavigation(origin, "not a url"))

        // A foreign origin is never a valid base, even for its own URLs.
        assertFalse(OfficialWebRules.isAllowedNavigation("https://example.com", "https://example.com/x"))
        assertFalse(OfficialWebRules.isAllowedNavigation("http://0.0.0.0:8080", "http://0.0.0.0:8080/"))
        assertFalse(OfficialWebRules.isAllowedNavigation("http://user@127.0.0.1:8080", "http://127.0.0.1:8080/"))
    }

    // --- redact ----------------------------------------------------------------

    @Test
    fun redactKeepsOnlyTheOriginAndNeverTheToken() {
        assertEquals(
            "http://127.0.0.1:8080/",
            OfficialWebRules.redact("http://127.0.0.1:8080/?token=very-secret-token"),
        )
        assertEquals(
            "http://127.0.0.1:8080/",
            OfficialWebRules.redact("http://127.0.0.1:8080/session/abc?token=t#message-42"),
        )
        assertEquals(
            "https://127.0.0.1:8443/",
            OfficialWebRules.redact("https://127.0.0.1:8443/deep/path?x=1"),
        )
        assertEquals("http://127.0.0.1/", OfficialWebRules.redact("http://127.0.0.1/?token=t"))
        assertEquals("http://[::1]:9090/", OfficialWebRules.redact("http://[::1]:9090/p?token=t"))
        assertEquals(
            "https://example.com/",
            OfficialWebRules.redact("https://example.com/a/b?token=t#frag"),
        )

        // Credentials are dropped, never echoed.
        val redactedCreds = OfficialWebRules.redact("http://user:demo@127.0.0.1:9000/x?token=launch")
        assertEquals("http://127.0.0.1:9000/", redactedCreds)
        assertFalse(redactedCreds.contains("user"))
        assertFalse(redactedCreds.contains("topsecret"))
        assertFalse(redactedCreds.contains("launch"))

        val redacted = OfficialWebRules.redact("http://127.0.0.1:8080/?token=very-secret-token")
        assertFalse(redacted.contains("very-secret-token"))
        assertFalse(redacted.contains("token"))
        assertFalse(redacted.contains("?"))

        // Invalid or non-http(s) input never echoes the raw value.
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("javascript:alert(1)"))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("file:///etc/passwd"))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("data:text/html,secret"))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("mailto:a@b.c"))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("myapp://secret"))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("about:blank"))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("http://"))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact(""))
        assertEquals(OfficialWebRules.BLOCKED_TARGET, OfficialWebRules.redact("not a url"))
    }

    // --- bridge gating ---------------------------------------------------------

    @Test
    fun bridgeChannelsAreExactlyTheThreeContractChannels() {
        assertEquals(
            setOf("JingyuOfficialWebState", "DshAppOpen", "DshAppState"),
            OfficialWebRules.BRIDGE_CHANNELS,
        )
        // The old channel name and any other JS interface are not forwarded.
        assertFalse("JingyuOfficialWeb" in OfficialWebRules.BRIDGE_CHANNELS)
        assertEquals("JingyuOfficialWebState", OfficialWebRules.CHANNEL_OFFICIAL_WEB_STATE)
        assertEquals("DshAppOpen", OfficialWebRules.CHANNEL_GO_APP_OPEN)
        assertEquals("DshAppState", OfficialWebRules.CHANNEL_GO_APP_STATE)
    }

    @Test
    fun bridgeMessagesNeedAValidChannelAndASameOriginMainFrame() {
        val origin = "http://127.0.0.1:8080"
        val frame = "http://127.0.0.1:8080/?token=launch"
        for (channel in listOf("JingyuOfficialWebState", "DshAppOpen", "DshAppState")) {
            assertTrue(channel, OfficialWebRules.shouldAcceptBridgeMessage(channel, origin, frame))
            assertTrue(
                channel,
                OfficialWebRules.shouldAcceptBridgeMessage(
                    channel,
                    origin,
                    "http://127.0.0.1:8080/session/abc",
                ),
            )
        }

        // Unknown or legacy channel names are rejected even from the right origin.
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage("JingyuOfficialWeb", origin, frame),
        )
        assertFalse(OfficialWebRules.shouldAcceptBridgeMessage("", origin, frame))
        assertFalse(OfficialWebRules.shouldAcceptBridgeMessage("foo", origin, frame))
    }

    @Test
    fun bridgeMessagesAreRejectedForForeignOrMissingMainFrameOrigins() {
        val origin = "http://127.0.0.1:8080"
        val channel = "JingyuOfficialWebState"

        // Cross-origin / look-alike main frames.
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                origin,
                "https://example.com/",
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                origin,
                "http://localhost:8080/",
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                origin,
                "http://127.0.0.1:8081/",
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                origin,
                "http://127.0.0.1.evil.com:8080/",
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                origin,
                "http://user:demo@127.0.0.1:8080/",
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                origin,
                "javascript:alert(1)",
            ),
        )
        assertFalse(OfficialWebRules.shouldAcceptBridgeMessage(channel, origin, "about:blank"))

        // Missing origin / missing main frame / invalid allowed origin.
        assertFalse(OfficialWebRules.shouldAcceptBridgeMessage(channel, null, "http://127.0.0.1:8080/"))
        assertFalse(OfficialWebRules.shouldAcceptBridgeMessage(channel, origin, null))
        assertFalse(OfficialWebRules.shouldAcceptBridgeMessage(channel, "", "http://127.0.0.1:8080/"))
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                "http://user@127.0.0.1:8080",
                "http://127.0.0.1:8080/",
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                "https://example.com",
                "https://example.com/",
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                "http://0.0.0.0:8080",
                "http://0.0.0.0:8080/",
            ),
        )
    }

    // --- layered back probe ----------------------------------------------------

    @Test
    fun backProbeScriptCallsOnlyTheTrustedExtensionAndTestsStrictTrue() {
        val script = OfficialWebRules.BACK_PROBE_SCRIPT
        assertEquals(script, OfficialWebRules.backProbeScript)

        assertTrue(script.contains("window.__jingyuOfficialWeb"))
        assertTrue(script.contains("handleBack()"))
        assertTrue(script.contains("handleBack()===true"))
        assertTrue(script.startsWith("(function(){"))
        assertTrue(script.endsWith("})()"))

        // A read-only probe: no history traversal, no input synthesis, no
        // storage/localStorage probing and no network calls.
        assertFalse(script.contains("history.back"))
        assertFalse(script.contains("history.go"))
        assertFalse(script.contains("dispatchEvent"))
        assertFalse(script.contains("execCommand"))
        assertFalse(script.contains("insertText"))
        assertFalse(script.contains("KeyboardEvent"))
        assertFalse(script.contains("localStorage"))
        assertFalse(script.contains("fetch("))
        assertFalse(script.contains("XMLHttpRequest"))
        assertFalse(script.contains("document.cookie"))
    }

    @Test
    fun backProbeResultOnlyAcceptsBooleanTrue() {
        assertTrue(OfficialWebRules.isBackProbeTrue("true"))
        assertTrue(OfficialWebRules.isBackProbeTrue("true\n"))
        assertTrue(OfficialWebRules.isBackProbeTrue(" true "))

        assertFalse(OfficialWebRules.isBackProbeTrue("false"))
        assertFalse(OfficialWebRules.isBackProbeTrue("null"))
        assertFalse(OfficialWebRules.isBackProbeTrue("\"true\""))
        assertFalse(OfficialWebRules.isBackProbeTrue("1"))
        assertFalse(OfficialWebRules.isBackProbeTrue(""))
        assertFalse(OfficialWebRules.isBackProbeTrue("   "))
        assertFalse(OfficialWebRules.isBackProbeTrue(null))
    }

    // --- bridge trust boundary: WebMessageListener path -------------------------

    @Test
    fun webMessageListenerPathRequiresMainFrameAndSameOriginSource() {
        val origin = "http://127.0.0.1:8080"
        // `sourceOrigin` reported by WebMessageListener is an origin (no path
        // and no trailing slash); it must be same-origin with the allowed origin.
        assertTrue(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                origin,
                isMainFrame = true,
            ),
        )
        assertTrue(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "DshAppOpen",
                origin,
                "http://127.0.0.1:8080",
                isMainFrame = true,
            ),
        )
        assertTrue(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "DshAppState",
                origin,
                "http://127.0.0.1:8080/",
                isMainFrame = true,
            ),
        )

        // A subframe is never accepted, even from the allowed origin: only the
        // main frame may drive the official shell bridge.
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                origin,
                isMainFrame = false,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "DshAppOpen",
                origin,
                "http://127.0.0.1:8080/session",
                isMainFrame = false,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "DshAppState",
                "http://127.0.0.1:8080",
                "http://127.0.0.1:8080",
                isMainFrame = false,
            ),
        )

        // The reported source origin must still match scheme, host and port.
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                "http://localhost:8080",
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                "http://127.0.0.1:8081",
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                "https://127.0.0.1:8080",
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                "https://example.com",
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                "null",
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                "file:///etc/passwd",
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                origin,
                null,
                isMainFrame = true,
            ),
        )
        // Old channel name / missing or foreign allowed origin fail closed.
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWeb",
                origin,
                origin,
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                null,
                origin,
                isMainFrame = true,
            ),
        )
        assertFalse(
            OfficialWebRules.shouldAcceptBridgeMessage(
                "JingyuOfficialWebState",
                "https://example.com",
                "https://example.com",
                isMainFrame = true,
            ),
        )
    }

    // --- per-origin storage / cookie cleanup ------------------------------------

    @Test
    fun cookieNamesFromHeaderKeepsOnlyCookieNames() {
        assertEquals(emptyList<String>(), OfficialWebRules.cookieNamesFromHeader(null))
        assertEquals(emptyList<String>(), OfficialWebRules.cookieNamesFromHeader(""))
        assertEquals(emptyList<String>(), OfficialWebRules.cookieNamesFromHeader("   "))

        assertEquals(listOf("sid"), OfficialWebRules.cookieNamesFromHeader("sid=abc"))
        assertEquals(
            listOf("sid", "theme", "prefs"),
            OfficialWebRules.cookieNamesFromHeader("sid=abc; theme=dark; prefs=a=b=c"),
        )
        // Whitespace around names/values is tolerated; duplicates collapse.
        assertEquals(
            listOf("sid", "theme"),
            OfficialWebRules.cookieNamesFromHeader("  sid = abc ; ; theme=dark ; sid=2 "),
        )
        // HTTP token characters (RFC 6265) are accepted.
        assertEquals(
            listOf("__Host-sid", "\$x", "a.b", "a_b", "a-b"),
            OfficialWebRules.cookieNamesFromHeader("__Host-sid=1; \$x=2; a.b=3; a_b=4; a-b=5"),
        )
        // Values are never returned, even when they contain '=' or look like
        // other cookies.
        assertEquals(
            listOf("sid", "theme"),
            OfficialWebRules.cookieNamesFromHeader("sid=a=b=c; theme=dark"),
        )
    }

    @Test
    fun cookieNamesFromHeaderDropsMalformedAndUnsafeNames() {
        assertEquals(
            listOf("ok"),
            OfficialWebRules.cookieNamesFromHeader("ok=1; =value; noequals; ; ;"),
        )
        assertEquals(emptyList<String>(), OfficialWebRules.cookieNamesFromHeader("=value"))
        assertEquals(emptyList<String>(), OfficialWebRules.cookieNamesFromHeader("noequals"))

        // Header-injection attempts and non-token names are dropped, never
        // reflected into a Set-Cookie expiry header.
        assertEquals(
            listOf("safe"),
            OfficialWebRules.cookieNamesFromHeader(
                "safe=1; bad name=2; bad\r\nSet-Cookie: x=3; bad\tname=4; 中文=5; bad:name=6",
            ),
        )
        // Over-long names are rejected (bounded reflection).
        val longName = "a".repeat(257)
        assertEquals(
            listOf("short"),
            OfficialWebRules.cookieNamesFromHeader("$longName=1; short=2"),
        )
    }

    @Test
    fun expireCookieHeaderOnlyReflectsSafeCookieNames() {
        assertEquals("sid=; Max-Age=0; path=/", OfficialWebRules.expireCookieHeader("sid"))
        assertEquals(
            "__Host-sid=; Max-Age=0; path=/",
            OfficialWebRules.expireCookieHeader("__Host-sid"),
        )
        assertEquals("\$x=; Max-Age=0; path=/", OfficialWebRules.expireCookieHeader("\$x"))
        assertEquals("a.b=; Max-Age=0; path=/", OfficialWebRules.expireCookieHeader("  a.b  "))

        assertNull(OfficialWebRules.expireCookieHeader(""))
        assertNull(OfficialWebRules.expireCookieHeader("   "))
        assertNull(OfficialWebRules.expireCookieHeader("bad name"))
        assertNull(OfficialWebRules.expireCookieHeader("a=b"))
        assertNull(OfficialWebRules.expireCookieHeader("a;b"))
        assertNull(OfficialWebRules.expireCookieHeader("a,b"))
        assertNull(OfficialWebRules.expireCookieHeader("a\r\nSet-Cookie: evil=1"))
        assertNull(OfficialWebRules.expireCookieHeader("a\nb"))
        assertNull(OfficialWebRules.expireCookieHeader("a\"b"))
        assertNull(OfficialWebRules.expireCookieHeader("中文"))
        assertNull(OfficialWebRules.expireCookieHeader("a".repeat(257)))

        // Every name parsed from a header can be expired, and the expiry value
        // only ever contains a safe token name plus fixed attributes.
        val names = OfficialWebRules.cookieNamesFromHeader(
            "sid=1; theme=dark; __Host-x=2; bad name=3; sid=dup",
        )
        assertEquals(listOf("sid", "theme", "__Host-x"), names)
        assertEquals(
            listOf(
                "sid=; Max-Age=0; path=/",
                "theme=; Max-Age=0; path=/",
                "__Host-x=; Max-Age=0; path=/",
            ),
            names.map { OfficialWebRules.expireCookieHeader(it) },
        )
    }

    @Test
    fun documentStorageClearScriptOnlyClearsTheCurrentDocumentsStorage() {
        val script = OfficialWebRules.CLEAR_DOCUMENT_STORAGE_SCRIPT
        assertTrue(script.contains("localStorage.clear()"))
        assertTrue(script.contains("sessionStorage.clear()"))
        assertTrue(script.startsWith("(function(){"))
        assertTrue(script.endsWith("})()"))

        // The script confirms success with a boolean result (and `false` on any
        // exception), so the native clearStorage command can require `true` on
        // API < 33 instead of assuming best effort.
        assertTrue(script.contains("return true;"))
        assertTrue(script.contains("return false;"))
        assertTrue(script.contains("catch(_){return false;}"))
        assertTrue(script.contains("return true;}"))

        // Best-effort Cache Storage and service-worker cleanup in addition to
        // localStorage/sessionStorage (asynchronous; not part of the result).
        assertTrue(script.contains("window.caches.keys()"))
        assertTrue(script.contains("caches.delete"))
        assertTrue(script.contains("navigator.serviceWorker.getRegistrations()"))
        assertTrue(script.contains("unregister()"))
        assertTrue(script.contains("Promise.all"))

        // No network, no history/cookie tampering and no input/send simulation.
        assertFalse(script.contains("fetch("))
        assertFalse(script.contains("XMLHttpRequest"))
        assertFalse(script.contains("dispatchEvent"))
        assertFalse(script.contains("execCommand"))
        assertFalse(script.contains("insertText"))
        assertFalse(script.contains("KeyboardEvent"))
        assertFalse(script.contains("history."))
        assertFalse(script.contains("document.cookie"))
        assertFalse(script.contains("http://"))
        assertFalse(script.contains("https://"))
        assertFalse(script.contains("token"))
    }

    @Test
    fun clearStorageResultReportsWhetherADocumentClearIsStillNeeded() {
        // Fully cleared: no document-side clear needed.
        assertEquals(
            mapOf<String, Any>("cleared" to true, "needsDocumentClear" to false),
            OfficialWebRules.clearStorageResult(cleared = true),
        )
        // Not confirmed (this view loaded the official origin, but on API < 33
        // no same-origin document is available to clear the old localStorage /
        // sessionStorage): never reported as cleared. (A brand-new WebView that
        // never loaded the official origin reports cleared=true; that branch
        // lives in the platform view.)
        assertEquals(
            mapOf<String, Any>("cleared" to false, "needsDocumentClear" to true),
            OfficialWebRules.clearStorageResult(cleared = false),
        )
    }

    @Test
    fun jsResultOnlyTreatsBooleanTrueAsConfirmed() {
        assertTrue(OfficialWebRules.isJsResultTrue("true"))
        assertTrue(OfficialWebRules.isJsResultTrue("true\n"))
        assertTrue(OfficialWebRules.isJsResultTrue(" true "))

        assertFalse(OfficialWebRules.isJsResultTrue("false"))
        assertFalse(OfficialWebRules.isJsResultTrue("null"))
        assertFalse(OfficialWebRules.isJsResultTrue("undefined"))
        assertFalse(OfficialWebRules.isJsResultTrue("\"true\""))
        assertFalse(OfficialWebRules.isJsResultTrue("1"))
        assertFalse(OfficialWebRules.isJsResultTrue(""))
        assertFalse(OfficialWebRules.isJsResultTrue("   "))
        assertFalse(OfficialWebRules.isJsResultTrue(null))
    }

    @Test
    fun documentClearChecksOriginBeforeTouchingStorageAndDoesNotCopyTheLaunchQuery() {
        val script = OfficialWebRules.documentStorageClearScript("http://127.0.0.1:3999/?token=private")
        val originCheck = script.indexOf("window.location.origin")
        assertTrue(originCheck >= 0 && originCheck < script.indexOf("window.localStorage.clear()"))
        assertTrue(script.contains("http://127.0.0.1:3999"))
        assertFalse(script.contains("token"))
        assertFalse(script.contains("private"))
        assertEquals("false", OfficialWebRules.documentStorageClearScript("https://example.com/"))
        assertEquals("false", OfficialWebRules.documentStorageClearScript("http://user@localhost:3999/"))
    }

    @Test
    fun documentClearAcceptsASlowReplyOnlyForItsLiveRequestViewAndDocument() {
        val view = Any()
        val request = Any()
        val origin = "http://127.0.0.1:3999"
        val started = 1000L
        val clear = OfficialWebRules.DocumentClear(request, view, 7L, origin, started)
        fun checkReply(
            pending: Any? = request,
            currentView: Any? = view,
            document: Long = 7L,
            allowed: String? = origin,
            frame: String? = "$origin/",
            elapsed: Long = 1200L,
            value: String? = "true",
        ) = clear.confirmed(pending, currentView, document, allowed, frame, started + elapsed, value)

        // An already queued JS result must not lose to a second main-thread post.
        assertEquals(true, checkReply())
        val limit = OfficialWebRules.CLEAR_STORAGE_JS_TIMEOUT_MS
        assertTrue(limit in 1201L..10000L)
        assertEquals(true, checkReply(elapsed = limit - 1))
        assertEquals(false, checkReply(elapsed = limit))
        assertEquals(false, checkReply(elapsed = -1))
        // A superseded or settled callback must not finish the replacement.
        assertNull(checkReply(pending = Any()))
        assertNull(checkReply(pending = null))
        assertEquals(false, checkReply(currentView = null))
        assertEquals(false, checkReply(currentView = Any()))
        assertEquals(false, checkReply(document = 8L)) // same URL after reload
        assertEquals(false, checkReply(allowed = "http://127.0.0.1:4000"))
        assertEquals(false, checkReply(frame = "https://127.0.0.1:3999/"))
        assertEquals(false, checkReply(frame = "http://localhost:3999/"))
        assertEquals(false, checkReply(frame = "http://127.0.0.1:4000/"))
        assertEquals(false, checkReply(frame = "http://user@127.0.0.1:3999/"))
        assertEquals(false, checkReply(frame = null))
        for (value in listOf("false", "null", "1", "\"true\"", null)) {
            assertEquals(false, checkReply(value = value))
        }
    }

    @Test
    fun documentStorageClearScriptIsSyntacticallyBalanced() {
        val script = OfficialWebRules.CLEAR_DOCUMENT_STORAGE_SCRIPT
        // The script is assembled from string pieces and only runs inside the
        // page, so a missing brace would surface as a runtime SyntaxError
        // ("Unexpected token 'catch'") and silently skip the clear. Guard the
        // shape here: braces must balance and every `catch` must follow a
        // closing brace of its `try` block.
        var depth = 0
        for (ch in script) {
            when (ch) {
                '{' -> depth++
                '}' -> depth--
            }
            assertTrue("unbalanced braces in the clear script", depth >= 0)
        }
        assertEquals("unbalanced braces in the clear script", 0, depth)

        var index = script.indexOf("catch")
        while (index >= 0) {
            // `promise.catch(...)` is a member access, not a `catch` clause.
            val isMemberAccess = index > 0 && script[index - 1] == '.'
            if (!isMemberAccess) {
                val before = script.substring(0, index).trimEnd()
                assertTrue(
                    "every catch must close a try block: …" + before.takeLast(24),
                    before.endsWith("}"),
                )
            }
            index = script.indexOf("catch", index + 5)
        }
        // Parentheses must balance as well.
        var parens = 0
        for (ch in script) {
            when (ch) {
                '(' -> parens++
                ')' -> parens--
            }
        }
        assertEquals("unbalanced parentheses in the clear script", 0, parens)
    }
}
