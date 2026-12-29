package com.jingyu.client_flutter.official

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PrivateDshStandaloneHomeCapabilityTest {
    @Test
    fun `public unavailable driver never declares standalone home or isolation`() {
        // Break caught: defaulting either flag true would let an unavailable or
        // host-bound integration bypass session and authorization checks.
        val capability = UnavailableOfficialRuntimeDriver().standaloneHomeCapability()
        assertFalse(capability.standaloneHome)
        assertFalse(capability.standaloneHomeIsolation)
    }

    @Test
    fun `private DSH explicitly declares app private standalone home isolation`() {
        // Break caught: removing the explicit private declaration must disable
        // standalone entry rather than silently inferring it from a running port.
        val capability = PrivateDshRuntimeDriver.standaloneHomeCapabilityDeclaration(true)
        assertTrue(capability.standaloneHome)
        assertTrue(capability.standaloneHomeIsolation)
    }

    @Test
    fun `private declaration fails closed when app private storage cannot be proven`() {
        // Break caught: advertising standalone support without its storage
        // isolation would allow cross-identity session/sidebar visibility.
        val capability = PrivateDshRuntimeDriver.standaloneHomeCapabilityDeclaration(false)
        assertFalse(capability.standaloneHome)
        assertFalse(capability.standaloneHomeIsolation)
    }
}
