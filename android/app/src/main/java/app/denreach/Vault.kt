package app.denreach

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.hardware.biometrics.BiometricManager.Authenticators
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import kotlinx.coroutines.suspendCancellableCoroutine
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import javax.security.auth.x500.X500Principal
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/** This device's key. It can't leave the Android Keystore, and works only for a while after the owner unlocks it. */
object Vault {
    const val VALID = 900

    suspend fun unlock(a: Activity): DeviceIdentity {
        val secure = a.getSystemService(KeyguardManager::class.java).isDeviceSecure
        // Emulators have no screen lock. Only a debug build will run without one.
        if (!secure && !BuildConfig.DEBUG) throw WireError("permission", "Set a screen lock on this device first. DenReach uses it to protect access to your Mac.")
        if (secure) prompt(a)
        val alias = if (secure) "device" else "debug"
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!ks.containsAlias(alias)) create(a, alias, secure)
        return DeviceIdentity(ks.getKey(alias, null) as PrivateKey, ks.getCertificate(alias) as X509Certificate)
    }

    /** For Android's file picker, which can't show the prompt. Works only while a recent unlock still counts. */
    fun withoutAsking(c: Context): DeviceIdentity {
        val secure = c.getSystemService(KeyguardManager::class.java).isDeviceSecure
        val locked = WireError("locked", "Open DenReach and unlock it, then try again.")
        if (!secure && !BuildConfig.DEBUG) throw locked
        val alias = if (secure) "device" else "debug"
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val k = ks.getKey(alias, null) as? PrivateKey ?: throw locked
        try { java.security.Signature.getInstance("SHA256withECDSA").apply { initSign(k); update(0); sign() } } catch (_: java.security.GeneralSecurityException) { throw locked }
        return DeviceIdentity(k, ks.getCertificate(alias) as X509Certificate)
    }

    private fun create(c: Context, alias: String, secure: Boolean) {
        val s = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN).setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256, KeyProperties.DIGEST_NONE)
            .setCertificateSubject(X500Principal("CN=DenReach device")).setCertificateSerialNumber(BigInteger.valueOf(System.currentTimeMillis()))
            .setCertificateNotBefore(Date(System.currentTimeMillis() - 86_400_000)).setCertificateNotAfter(Date(System.currentTimeMillis() + 30L * 365 * 86_400_000))
        if (secure) {
            s.setUserAuthenticationRequired(true).setUnlockedDeviceRequired(true)
            if (Build.VERSION.SDK_INT >= 30) s.setUserAuthenticationParameters(VALID, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL)
            else @Suppress("DEPRECATION") s.setUserAuthenticationValidityDurationSeconds(VALID)
        }
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply { initialize(s.build()) }.generateKeyPair()
    }

    private suspend fun prompt(a: Activity) = suspendCancellableCoroutine { k ->
        val b = BiometricPrompt.Builder(a).setTitle("Unlock DenReach").setSubtitle("To connect to your Mac")
        if (Build.VERSION.SDK_INT >= 30) b.setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL)
        else @Suppress("DEPRECATION") b.setDeviceCredentialAllowed(true)
        val stop = CancellationSignal(); k.invokeOnCancellation { stop.cancel() }
        b.build().authenticate(stop, a.mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult?) { if (k.isActive) k.resume(Unit) }
            override fun onAuthenticationError(code: Int, m: CharSequence?) { if (k.isActive) k.resumeWithException(WireError("locked", "DenReach is locked.")) }
        })
    }
}
