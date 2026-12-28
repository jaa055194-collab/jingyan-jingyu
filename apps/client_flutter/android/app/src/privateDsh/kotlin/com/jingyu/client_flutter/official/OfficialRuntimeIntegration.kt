package com.jingyu.client_flutter.official

import android.content.Context

/**
 * Entry point called by the private build's early app startup (Application /
 * MainActivity) before any switch can start the runtime. Idempotent: the
 * switchable host driver is installed exactly once per process.
 */
object OfficialRuntimeIntegration {
    @Volatile
    private var installed = false

    @JvmStatic
    fun install(context: Context) {
        synchronized(this) {
            if (installed) return
            val app = context.applicationContext
            OfficialRuntimeHost.installDriver(app, PrivateDshRuntimeDriver(app))
            installed = true
        }
    }
}
