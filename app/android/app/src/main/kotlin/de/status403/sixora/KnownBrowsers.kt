package de.status403.sixora

import android.content.Context
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.os.Build
import org.json.JSONObject
import java.security.MessageDigest

/**
 * Browsers whose website address Sixora believes. Any app can put a web
 * address into its autofill structure (a WebView, or simply made up), so a
 * fake "github.com" in some app would otherwise look like the real site and
 * its GitHub account like the right one.
 *
 * A package name alone proves nothing: an app from elsewhere can take the
 * name of a browser that is not installed. So the browser's signing
 * certificate must be on Google's list for passkey providers as well (the
 * same list the passkey window uses). Browsers without a known certificate
 * still count as browsers, so their package name never stands for a
 * service, but their website address is not believed.
 */
object KnownBrowsers {
    private val packages = setOf(
        // Chrome and Chromium
        "com.android.chrome", "com.chrome.beta", "com.chrome.dev", "com.chrome.canary",
        "org.chromium.chrome", "org.cromite.cromite", "org.bromite.bromite",
        "app.vanadium.browser", "com.kiwibrowser.browser",
        // Firefox and its forks
        "org.mozilla.firefox", "org.mozilla.firefox_beta", "org.mozilla.fenix",
        "org.mozilla.fennec_aurora", "org.mozilla.fennec_fdroid", "org.mozilla.focus",
        "org.mozilla.klar", "us.spotco.fennec_dos", "io.github.forkmaintainers.iceraven",
        "org.ironfoxoss.ironfox", "org.torproject.torbrowser",
        // Others
        "com.brave.browser", "com.brave.browser_beta", "com.brave.browser_nightly",
        "com.microsoft.emmx", "com.microsoft.emmx.beta", "com.microsoft.emmx.dev",
        "com.microsoft.emmx.canary",
        "com.opera.browser", "com.opera.browser.beta", "com.opera.gx", "com.opera.mini.native",
        "com.vivaldi.browser", "com.vivaldi.browser.snapshot",
        "com.sec.android.app.sbrowser", "com.sec.android.app.sbrowser.beta",
        "com.duckduckgo.mobile.android", "com.ecosia.android", "com.huawei.browser",
        "com.mi.globalbrowser", "com.yandex.browser",
    )

    /** Release certificates (SHA-256, hex) per browser package. */
    @Volatile
    private var certificates: Map<String, Set<String>>? = null

    private fun certificates(context: Context): Map<String, Set<String>> =
        certificates ?: run {
            val text = context.assets.open("privileged_browsers.json")
                .bufferedReader().use { it.readText() }
            val apps = JSONObject(text).getJSONArray("apps")
            val found = mutableMapOf<String, MutableSet<String>>()
            for (i in 0 until apps.length()) {
                val info = apps.getJSONObject(i).optJSONObject("info") ?: continue
                val name = info.optString("package_name")
                val signatures = info.optJSONArray("signatures") ?: continue
                for (j in 0 until signatures.length()) {
                    val signature = signatures.getJSONObject(j)
                    // Some developer builds are signed with public keys.
                    if (signature.optString("build") != "release") continue
                    found.getOrPut(name) { mutableSetOf() }.add(
                        signature.optString("cert_fingerprint_sha256")
                            .replace(":", "").uppercase(),
                    )
                }
            }
            found.also { certificates = it }
        }

    /** A browser by its name: its package then says nothing about a service. */
    fun isBrowser(context: Context, packageName: String?) =
        isKnownBrowserName(packageName) ||
            (packageName != null && packageName in certificates(context))

    fun isKnownBrowserName(packageName: String?) = packageName != null && packageName in packages

    /** The installed [packageName] is signed with a listed browser certificate. */
    fun isVerifiedBrowser(context: Context, packageName: String): Boolean =
        isTrustedSigner(certificates(context)[packageName], signers(context, packageName))

    /**
     * Whether one of the [signers] (SHA-256, hex; with a key rotation also
     * the earlier ones) is a listed release certificate of the package.
     */
    fun isTrustedSigner(wanted: Set<String>?, signers: List<String>): Boolean =
        wanted != null && signers.any { it.uppercase() in wanted }

    /**
     * SHA-256 of the certificate the app was first signed with; a proven
     * key rotation keeps it. Null if the app has several signers. A
     * confirmation for an app holds only for this certificate: an app
     * installed later under the same name but signed by someone else gets
     * none of them.
     */
    fun originalSigner(context: Context, packageName: String): String? =
        signers(context, packageName).firstOrNull()

    /**
     * SHA-256 of the signing certificates, including those of a proven key
     * rotation, as Android's credential manager checks them. The original
     * one comes first.
     */
    private fun signers(context: Context, packageName: String): List<String> = try {
        val manager = context.packageManager
        val certificates: Array<Signature> =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val info = manager.getPackageInfo(
                    packageName, PackageManager.GET_SIGNING_CERTIFICATES,
                ).signingInfo
                when {
                    info == null -> emptyArray()
                    info.hasMultipleSigners() -> emptyArray()
                    else -> info.signingCertificateHistory ?: emptyArray()
                }
            } else {
                @Suppress("DEPRECATION")
                manager.getPackageInfo(packageName, PackageManager.GET_SIGNATURES)
                    .signatures ?: emptyArray()
            }
        certificates.map { certificate ->
            MessageDigest.getInstance("SHA-256").digest(certificate.toByteArray())
                .joinToString("") { "%02X".format(it) }
        }
    } catch (e: PackageManager.NameNotFoundException) {
        emptyList()
    }

    /** The website to match accounts against: only when a verified browser asks. */
    fun trustedDomain(context: Context, packageName: String?, webDomain: String?): String? =
        if (packageName == null || webDomain.isNullOrBlank()) {
            null
        } else {
            domainIf(isVerifiedBrowser(context, packageName), webDomain)
        }

    /** The website in lower case, and only from a verified browser. */
    fun domainIf(verified: Boolean, webDomain: String?): String? =
        if (verified && !webDomain.isNullOrBlank()) webDomain.lowercase() else null
}
