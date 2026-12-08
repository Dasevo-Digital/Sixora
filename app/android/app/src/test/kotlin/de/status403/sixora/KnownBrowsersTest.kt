package de.status403.sixora

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KnownBrowsersTest {
    @Test
    fun aVerifiedBrowserReportsTheWebsite() {
        assertEquals("github.com", KnownBrowsers.domainIf(true, "GitHub.com"))
    }

    @Test
    fun anUnverifiedPackageCannotClaimAWebsite() {
        // A name alone proves nothing: any app can take a free browser name.
        assertNull(KnownBrowsers.domainIf(false, "github.com"))
    }

    @Test
    fun noWebsiteWithoutADomain() {
        assertNull(KnownBrowsers.domainIf(true, null))
        assertNull(KnownBrowsers.domainIf(true, " "))
    }

    @Test
    fun theSignerMustBeOnTheList() {
        val chrome = setOf("F0FD6C5B410F25CB25C3B53346C8972FAE30F8EE7411DF910480AD6B2D60DB83")
        assertTrue(
            KnownBrowsers.isTrustedSigner(
                chrome,
                listOf("f0fd6c5b410f25cb25c3b53346c8972fae30f8ee7411df910480ad6b2d60db83"),
            ),
        )
        // After a key rotation the history holds the earlier certificate too.
        assertTrue(KnownBrowsers.isTrustedSigner(chrome, listOf("00", chrome.first())))
        assertFalse(KnownBrowsers.isTrustedSigner(chrome, listOf("ABCDEF")))
        assertFalse(KnownBrowsers.isTrustedSigner(chrome, emptyList()))
        assertFalse(KnownBrowsers.isTrustedSigner(null, listOf(chrome.first())))
    }

    @Test
    fun browsersAreKnownByName() {
        assertTrue(KnownBrowsers.isKnownBrowserName("org.mozilla.firefox"))
        assertTrue(KnownBrowsers.isKnownBrowserName("org.torproject.torbrowser"))
        assertFalse(KnownBrowsers.isKnownBrowserName("com.example.game"))
        assertFalse(KnownBrowsers.isKnownBrowserName(null))
    }
}
