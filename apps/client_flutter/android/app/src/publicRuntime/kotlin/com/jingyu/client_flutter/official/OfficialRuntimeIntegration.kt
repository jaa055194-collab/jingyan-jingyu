package com.jingyu.client_flutter.official

import android.content.Context

/**
 * Public runtime integration: there is deliberately no private DSH driver.
 *
 * The existing [OfficialRuntimeHost] keeps its honest runtime_unavailable
 * fallback. Private builds replace this source-set entry with an implementation
 * that injects the real driver before [OfficialRuntimeChannel] is constructed.
 */
object OfficialRuntimeIntegration {
    @JvmStatic
    fun install(context: Context) {
        // Public builds intentionally retain UnavailableOfficialRuntimeDriver.
    }
}
