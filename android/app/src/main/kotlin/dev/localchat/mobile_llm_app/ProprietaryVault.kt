package dev.localchat.mobile_llm_app

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.util.Base64
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.IOException
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.security.spec.X509EncodedKeySpec
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

/**
 * Proprietary sideload model vault (`pocket/vault`).
 *
 * Applies ONLY to special `.pmllm` proprietary sideloaded models:
 * 1. Android Keystore hardware-backed EC P-256 key attestation (parsing
 *    extension 1.3.6.1.4.1.11129.2.1.17 for StrongBox/TEE security level,
 *    challenge verification, certificate chain validation, and Verified Boot)
 *    + APK signing certificate + root/emulator posture.
 * 2. Pinned ECDSA P-256 publisher manifest signature verification.
 * 3. Layered anti-theft protection: per-chunk AES-256-GCM encryption + byte
 *    permutation obfuscation with the model DEK re-wrapped inside a
 *    non-exportable AndroidKeyStore key bound via GCM AAD (`modelId`,
 *    `manifestSha256`, `policy`) inside `noBackupFilesDir/vault/`.
 * 4. Ephemeral zero-plaintext-on-disk runtime opening via `memfd_create`
 *    (<= 256 MiB) or immediately-unlinked anonymous FD (`0600` via `Os.open`).
 */
class ProprietaryVault(activity: Activity) {
    private val appContext: Context = activity.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val cryptoWorker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PocketVaultCrypto").apply { isDaemon = true }
    }
    private val infoWorker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PocketVaultInfo").apply { isDaemon = true }
    }
    private val openHandles = ConcurrentHashMap<String, ParcelFileDescriptor>()
    private val disposed = AtomicBoolean(false)
    private val secureRandom = SecureRandom()
    private var channel: MethodChannel? = null

    companion object {
        private const val TAG = "PocketVault"
        private val MAGIC = byteArrayOf(0x50, 0x4D, 0x4C, 0x4C, 0x4D, 0x01) // PMLLM\x01
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val ATTESTATION_OID = "1.3.6.1.4.1.11129.2.1.17"
        private const val DEFAULT_DEV_PASSPHRASE = "pmllm-dev-provisioning-key"
        private const val MEMFD_THRESHOLD_BYTES = 256L * 1024L * 1024L
        private const val MAX_MANIFEST_BYTES = 1024 * 1024
        private const val MAX_BINDING_BYTES = 64 * 1024
        private const val MAX_SIG_BYTES = 256
        private const val MAX_CHUNK_CIPHER_BYTES = 64 * 1024 * 1024
        private const val MAX_CHUNK_COUNT = 65_536
        private val MODEL_ID_RE = Regex("^[a-zA-Z0-9_-]{1,64}$")
        private val ROR3_LUT = ByteArray(256) { i -> (((i ushr 3) or (i shl 5)) and 0xff).toByte() }
        private val CHUNK_KEY_LABEL = "pmllm-chunk-key-v1".toByteArray(Charsets.US_ASCII)
        private val OBF_LABEL = "pmllm-obf-v1".toByteArray(Charsets.US_ASCII)

        private fun policyRank(policy: String): Int = when (policy) {
            "auditOnly" -> 0
            "standardDevice" -> 1
            "strictHardware" -> 2
            else -> 1
        }

        private fun strongestPolicy(manifestPolicy: String, overridePolicy: String?): String {
            if (overridePolicy.isNullOrBlank()) return manifestPolicy
            return if (policyRank(overridePolicy) >= policyRank(manifestPolicy)) {
                overridePolicy
            } else {
                manifestPolicy
            }
        }
    }

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "pocket/vault").also {
            it.setMethodCallHandler(::handle)
        }
    }

    private fun vaultDir(): File = File(appContext.noBackupFilesDir, "vault").apply { mkdirs() }

    private fun isAppDebuggable(): Boolean =
        (appContext.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    private fun resolveVaultFile(modelId: String, suffix: String = ".pmllm"): File {
        if (!MODEL_ID_RE.matches(modelId)) {
            throw VaultException("proprietaryInvalid", "Invalid proprietary model identifier")
        }
        val dir = vaultDir().canonicalFile
        val target = File(dir, "$modelId$suffix").canonicalFile
        if (target.parentFile != dir) {
            throw VaultException("proprietaryInvalid", "Path traversal rejected for model identifier")
        }
        return target
    }

    private fun randomHexNonce(prefix: String): String {
        val bytes = ByteArray(16)
        secureRandom.nextBytes(bytes)
        val hex = bytes.joinToString("") { "%02x".format(it) }
        return "$prefix-$hex"
    }

    private fun postMain(action: () -> Unit) {
        if (!disposed.get()) {
            mainHandler.post {
                if (!disposed.get()) action()
            }
        }
    }

    private fun executeOn(
        executor: java.util.concurrent.ExecutorService,
        result: MethodChannel.Result,
        defaultErrorCode: String,
        block: () -> Any?,
    ) {
        if (disposed.get()) {
            result.error("disposed", "ProprietaryVault disposed", null)
            return
        }
        try {
            executor.execute {
                if (disposed.get()) return@execute
                try {
                    val value = block()
                    postMain { runCatching { result.success(value) } }
                } catch (e: VaultException) {
                    Log.w(TAG, "Vault error [${e.code}]: ${e.message}")
                    postMain { runCatching { result.error(e.code, e.message, null) } }
                } catch (e: Exception) {
                    val code = if (isNoSpaceError(e)) "notEnoughSpace" else defaultErrorCode
                    Log.e(TAG, "Vault failure [$code]: ${e.message}", e)
                    postMain { runCatching { result.error(code, e.message, null) } }
                }
            }
        } catch (e: RejectedExecutionException) {
            result.error("disposed", e.message, null)
        }
    }

    private fun isNoSpaceError(t: Throwable?): Boolean {
        var cur: Throwable? = t
        while (cur != null) {
            if (cur is ErrnoException && cur.errno == OsConstants.ENOSPC) return true
            val msg = cur.message?.lowercase() ?: ""
            if (cur is IOException && (msg.contains("enospc") || msg.contains("no space left"))) {
                return true
            }
            cur = cur.cause
        }
        return false
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "attest" -> {
                val nonce = call.argument<String>("nonce")?.takeIf { it.isNotBlank() }
                    ?: randomHexNonce("attest")
                executeOn(infoWorker, result, "attestationFailed") { runAttestation(nonce) }
            }
            "importProprietary" -> {
                val uriStr = call.argument<String>("uri")
                if (uriStr.isNullOrBlank()) {
                    result.error("importFailed", "Missing container URI", null)
                    return
                }
                val providedPassphrase = call.argument<String>("passphrase")
                val passphrase = when {
                    !providedPassphrase.isNullOrEmpty() -> providedPassphrase
                    isAppDebuggable() -> DEFAULT_DEV_PASSPHRASE
                    else -> {
                        result.error("proprietaryInvalid", "Provisioning passphrase required in release builds", null)
                        return
                    }
                }
                val policyOverride = call.argument<String>("policyOverride")
                val uri = Uri.parse(uriStr)
                executeOn(cryptoWorker, result, "proprietaryInvalid") {
                    importContainer(uri, passphrase, policyOverride)
                }
            }
            "openEphemeral" -> {
                val modelId = call.argument<String>("modelId")
                if (modelId.isNullOrBlank()) {
                    result.error("proprietaryInvalid", "Missing modelId", null)
                    return
                }
                val nonce = call.argument<String>("nonce")?.takeIf { it.isNotBlank() }
                    ?: randomHexNonce("open")
                val policyOverride = call.argument<String>("policyOverride")
                executeOn(cryptoWorker, result, "proprietaryInvalid") {
                    openEphemeralContainer(modelId, nonce, policyOverride)
                }
            }
            "closeEphemeral" -> {
                val handleId = call.argument<String>("handleId")
                executeOn(infoWorker, result, "proprietaryInvalid") {
                    if (handleId != null) {
                        val pfd = openHandles.remove(handleId)
                        runCatching { pfd?.close() }.onFailure { e ->
                            Log.w(TAG, "Failed closing ephemeral FD: ${e.message}")
                        }
                    }
                    null
                }
            }
            "removeProprietary" -> {
                val modelId = call.argument<String>("modelId")
                if (modelId.isNullOrBlank()) {
                    result.error("proprietaryInvalid", "Missing modelId", null)
                    return
                }
                executeOn(cryptoWorker, result, "proprietaryInvalid") {
                    resolveVaultFile(modelId).delete()
                    deleteKeystoreKey("pmllm_vault_$modelId")
                    null
                }
            }
            "memoryStats" -> executeOn(infoWorker, result, "telemetryFailed") { readMemoryStats() }
            "hardwareInfo" -> executeOn(infoWorker, result, "telemetryFailed") { readHardwareInfo() }
            else -> result.notImplemented()
        }
    }

    private class VaultException(val code: String, message: String) : Exception(message)

    // --- 1. Hardware Key Attestation & Device Posture ---

    private fun runAttestation(nonce: String): Map<String, Any> {
        val alias = "pmllm_attest_${UUID.randomUUID()}"
        val challenge = nonce.toByteArray(Charsets.UTF_8)
        var chainLength = 0
        var leafSha = ""
        var securityLevel = "SOFTWARE"
        var verifiedBootState = "UNKNOWN"
        var deviceLocked = false
        var hardwareBacked = false
        var chainValid = false
        var challengeVerified = false

        var ks: KeyStore? = null
        var generated = false
        try {
            ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            generated = generateAttestationKey(alias, challenge, strongBox = true) ||
                generateAttestationKey(alias, challenge, strongBox = false)
            if (generated) {
                val chain = ks.getCertificateChain(alias)
                if (chain != null && chain.isNotEmpty()) {
                    chainLength = chain.size
                    val x509Chain = chain.mapNotNull { it as? X509Certificate }
                    chainValid = verifyCertChainSignatures(x509Chain)
                    val leaf = x509Chain.firstOrNull()
                    if (leaf != null) {
                        leafSha = sha256Hex(leaf.encoded)
                        val ext = leaf.getExtensionValue(ATTESTATION_OID)
                        if (ext != null) {
                            val parsed = parseKeyAttestationExtension(ext)
                            securityLevel = parsed.securityLevel
                            verifiedBootState = parsed.verifiedBootState
                            deviceLocked = parsed.deviceLocked
                            challengeVerified = parsed.challenge?.contentEquals(challenge) == true
                            hardwareBacked = (securityLevel == "TEE" || securityLevel == "STRONGBOX") &&
                                chainValid && challengeVerified
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "Keystore attestation fallback: ${e.message}")
        } finally {
            if (generated && ks != null) {
                runCatching { ks.deleteEntry(alias) }.onFailure { e ->
                    Log.w(TAG, "Failed deleting transient attestation key: ${e.message}")
                }
            }
        }

        val isDebuggable = isAppDebuggable()
        val isEmulator = detectEmulator()
        val rootIndicators = detectRootIndicators()
        val signingCertSha = readSigningCertSha256()

        return mapOf(
            "securityLevel" to securityLevel,
            "verifiedBootState" to verifiedBootState,
            "deviceLocked" to deviceLocked,
            "isDebuggable" to isDebuggable,
            "isEmulator" to isEmulator,
            "rootIndicators" to rootIndicators,
            "appSigningCertSha256" to signingCertSha,
            "certificateChainLength" to if (chainValid) chainLength else 0,
            "leafCertSha256" to leafSha,
            "challengeNonce" to if (challengeVerified || chainLength == 0) nonce else "",
            "hardwareBacked" to hardwareBacked,
            "timestampMs" to System.currentTimeMillis(),
        )
    }

    private fun verifyCertChainSignatures(chain: List<X509Certificate>): Boolean {
        if (chain.isEmpty()) return false
        return try {
            for (i in 0 until chain.size - 1) {
                chain[i].verify(chain[i + 1].publicKey)
            }
            true
        } catch (e: Exception) {
            Log.w(TAG, "Attestation certificate chain verification failed: ${e.message}")
            false
        }
    }

    private fun generateAttestationKey(alias: String, challenge: ByteArray, strongBox: Boolean): Boolean {
        return try {
            val kpg = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, ANDROID_KEYSTORE)
            val builder = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setAttestationChallenge(challenge)
            if (strongBox) {
                builder.setIsStrongBoxBacked(true)
            }
            kpg.initialize(builder.build())
            kpg.generateKeyPair()
            true
        } catch (_: Exception) {
            false
        }
    }

    private data class ParsedAttestation(
        val securityLevel: String,
        val verifiedBootState: String,
        val deviceLocked: Boolean,
        val challenge: ByteArray?,
    )

    /**
     * Bounded ASN.1 DER parser for Android Key Attestation extension
     * (OID 1.3.6.1.4.1.11129.2.1.17 -> OCTET STRING wrapping KeyDescription SEQUENCE).
     */
    private fun parseKeyAttestationExtension(rawExtension: ByteArray): ParsedAttestation {
        return try {
            val outer = readDerNode(rawExtension, 0)
            val seqBytes = if (outer.tag == 0x04) outer.value else rawExtension
            val rootSeq = readDerNode(seqBytes, 0)
            if (rootSeq.tag != 0x30) {
                return ParsedAttestation("SOFTWARE", "UNKNOWN", false, null)
            }
            val children = readDerChildren(rootSeq.value)
            // KeyDescription: [0]=attestationVersion, [1]=attestationSecurityLevel (ENUM),
            // [2]=keymasterVersion, [3]=keymasterSecurityLevel (ENUM),
            // [4]=attestationChallenge (OCTET STRING), [6]=softwareEnforced, [7]=teeEnforced
            val attLevel = children.getOrNull(1)?.intValue() ?: 0
            val kmLevel = children.getOrNull(3)?.intValue() ?: attLevel
            val challengeBytes = children.getOrNull(4)?.value
            val levelName = when (minOf(attLevel, kmLevel)) {
                2 -> "STRONGBOX"
                1 -> "TEE"
                else -> "SOFTWARE"
            }
            var verifiedBoot = "UNKNOWN"
            var locked = false
            val teeAuth = children.getOrNull(7)
            if (teeAuth != null && teeAuth.tag == 0x30) {
                for (entry in readDerChildren(teeAuth.value)) {
                    if (entry.contextTag == 704) {
                        val rotSeq = readDerNode(entry.value, 0)
                        val rotFields = readDerChildren(rotSeq.value)
                        locked = (rotFields.getOrNull(1)?.value?.firstOrNull()?.toInt() ?: 0) != 0
                        verifiedBoot = when (rotFields.getOrNull(2)?.intValue()) {
                            0 -> "VERIFIED"
                            1 -> "SELF_SIGNED"
                            2 -> "UNVERIFIED"
                            3 -> "FAILED"
                            else -> "UNKNOWN"
                        }
                    }
                }
            }
            ParsedAttestation(levelName, verifiedBoot, locked, challengeBytes)
        } catch (e: Exception) {
            Log.w(TAG, "Failed parsing attestation DER extension: ${e.message}")
            ParsedAttestation("SOFTWARE", "UNKNOWN", false, null)
        }
    }

    private data class DerNode(
        val tag: Int,
        val contextTag: Int,
        val value: ByteArray,
        val nextOffset: Int,
    ) {
        fun intValue(): Int {
            var v = 0
            for (b in value) v = (v shl 8) or (b.toInt() and 0xff)
            return v
        }
    }

    private fun readDerNode(data: ByteArray, offset: Int): DerNode {
        var pos = offset
        if (pos < 0 || pos >= data.size) throw IllegalArgumentException("Truncated DER tag")
        val first = data[pos++].toInt() and 0xff
        var contextTag = -1
        if ((first and 0xc0) == 0x80) {
            val low = first and 0x1f
            contextTag = if (low == 0x1f) {
                var t = 0
                var steps = 0
                while (true) {
                    if (pos >= data.size || steps++ >= 4) throw IllegalArgumentException("Malformed DER high tag")
                    val b = data[pos++].toInt() and 0xff
                    t = (t shl 7) or (b and 0x7f)
                    if ((b and 0x80) == 0) break
                }
                t
            } else low
        }
        if (pos >= data.size) throw IllegalArgumentException("Truncated DER length")
        val lenByte = data[pos++].toInt() and 0xff
        val length = if ((lenByte and 0x80) == 0) {
            lenByte
        } else {
            val count = lenByte and 0x7f
            if (count == 0 || count > 4 || pos + count > data.size) {
                throw IllegalArgumentException("Invalid DER length octet count $count")
            }
            var l = 0
            for (i in 0 until count) l = (l shl 8) or (data[pos++].toInt() and 0xff)
            l
        }
        if (length < 0 || length > data.size - pos) {
            throw IllegalArgumentException("DER node length out of bounds")
        }
        val value = data.copyOfRange(pos, pos + length)
        return DerNode(first, contextTag, value, pos + length)
    }

    private fun readDerChildren(data: ByteArray): List<DerNode> {
        val result = mutableListOf<DerNode>()
        var pos = 0
        while (pos < data.size) {
            val node = readDerNode(data, pos)
            result.add(node)
            pos = node.nextOffset
        }
        return result
    }

    private fun detectEmulator(): Boolean {
        val fp = Build.FINGERPRINT.lowercase()
        val model = Build.MODEL.lowercase()
        val hw = Build.HARDWARE.lowercase()
        return fp.contains("generic") ||
            fp.contains("emulator") ||
            model.contains("sdk_gphone") ||
            model.contains("emulator") ||
            hw.contains("ranchu") ||
            hw.contains("goldfish")
    }

    private fun detectRootIndicators(): List<String> {
        val found = mutableListOf<String>()
        for (path in listOf("/system/app/Superuser.apk", "/sbin/su", "/system/xbin/su", "/data/adb/magisk")) {
            if (File(path).exists()) found.add(path)
        }
        return found
    }

    private fun readSigningCertSha256(): String {
        return try {
            val pm = appContext.packageManager
            val info = pm.getPackageInfo(appContext.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
            val sig = info.signingInfo?.apkContentsSigners?.firstOrNull()
            if (sig != null) sha256Hex(sig.toByteArray()) else ""
        } catch (e: Exception) {
            Log.w(TAG, "Failed reading signing certificate: ${e.message}")
            ""
        }
    }

    private fun enforcePolicy(
        policy: String,
        expectedSigningCert: String?,
        report: Map<String, Any>,
    ) {
        if (!expectedSigningCert.isNullOrEmpty()) {
            val actual = (report["appSigningCertSha256"] as? String) ?: ""
            if (!actual.equals(expectedSigningCert, ignoreCase = true)) {
                throw VaultException("attestationFailed", "APK signing certificate mismatch")
            }
        }
        if (policy == "auditOnly") return
        val roots = (report["rootIndicators"] as? List<*>) ?: emptyList<Any>()
        if (roots.isNotEmpty()) {
            throw VaultException("attestationFailed", "Root indicators detected: ${roots.joinToString()}")
        }
        val chainLen = (report["certificateChainLength"] as? Int) ?: 0
        if (chainLen <= 0) {
            throw VaultException("attestationFailed", "Missing Android Keystore attestation chain")
        }
        if (policy == "strictHardware") {
            if (chainLen < 2) {
                throw VaultException("attestationFailed", "Hardware attestation requires a valid certificate chain (len >= 2)")
            }
            if (report["hardwareBacked"] != true) {
                throw VaultException("attestationFailed", "Hardware TEE/StrongBox attestation required (got ${report["securityLevel"]})")
            }
            if (report["deviceLocked"] != true || report["verifiedBootState"] != "VERIFIED") {
                throw VaultException("attestationFailed", "Locked VERIFIED boot state required")
            }
            if (report["isDebuggable"] == true || report["isEmulator"] == true) {
                throw VaultException("attestationFailed", "Strict hardware policy blocks debuggable/emulator runs")
            }
        }
    }

    // --- 2. Container Import, Signature Verification & Hardware Keystore Re-Wrap ---

    private fun resolveTrustedPublisherKey(manifestPubKeyB64: String): String {
        val pinnedRaw = BuildConfig.PMLLM_PINNED_PUBLISHER_SPKI.trim()
        val pinnedKeys = pinnedRaw.split(",").map { it.trim() }.filter { it.isNotEmpty() }
        if (pinnedKeys.isNotEmpty()) {
            val matched = pinnedKeys.firstOrNull { it == manifestPubKeyB64.trim() }
                ?: throw VaultException("proprietaryInvalid", "Publisher public key is not in trusted pinned key set")
            return matched
        }
        if (!isAppDebuggable()) {
            throw VaultException(
                "proprietaryInvalid",
                "Release build has no pinned publisher public key configured (PMLLM_PINNED_PUBLISHER_SPKI)",
            )
        }
        return manifestPubKeyB64
    }

    private fun verifyManifestSignature(manifestBytes: ByteArray, signatureDer: ByteArray, pubKeyB64: String) {
        val trustedKeyB64 = resolveTrustedPublisherKey(pubKeyB64)
        val spki = Base64.decode(trustedKeyB64, Base64.NO_WRAP)
        val pubKey = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(spki))
        val verifier = Signature.getInstance("SHA256withECDSA")
        verifier.initVerify(pubKey)
        verifier.update(manifestBytes)
        if (!verifier.verify(signatureDer)) {
            throw VaultException("proprietaryInvalid", "Publisher ECDSA signature verification failed")
        }
    }

    private fun bindingAad(modelId: String, manifestSha256: String, policy: String): ByteArray =
        "pmllm-binding-v1|$modelId|$manifestSha256|$policy".toByteArray(Charsets.UTF_8)

    private fun getOrCreateKeystoreAesKey(alias: String): SecretKey {
        val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (ks.getKey(alias, null) as? SecretKey)?.let { return it }
        val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGen.init(spec)
        return keyGen.generateKey()
    }

    private fun deleteKeystoreKey(alias: String) {
        try {
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            if (ks.containsAlias(alias)) ks.deleteEntry(alias)
        } catch (e: Exception) {
            Log.w(TAG, "Failed deleting keystore alias $alias: ${e.message}")
        }
    }

    private fun unwrapTransportDek(manifest: JSONObject, passphrase: String): ByteArray {
        val wrapped = Base64.decode(manifest.getString("wrappedDek"), Base64.NO_WRAP)
        val iv = Base64.decode(manifest.getString("dekIv"), Base64.NO_WRAP)
        val salt = Base64.decode(manifest.getString("dekSalt"), Base64.NO_WRAP)
        val kdf = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
        val pbeSpec = PBEKeySpec(passphrase.toCharArray(), salt, 100_000, 256)
        var kekBytes: ByteArray? = null
        return try {
            kekBytes = kdf.generateSecret(pbeSpec).encoded
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(kekBytes, "AES"), GCMParameterSpec(128, iv))
            cipher.doFinal(wrapped)
        } finally {
            pbeSpec.clearPassword()
            kekBytes?.fill(0)
        }
    }

    private fun importContainer(
        uri: Uri,
        passphrase: String,
        policyOverride: String?,
    ): Map<String, Any> {
        val input = appContext.contentResolver.openInputStream(uri)
            ?: throw VaultException("importFailed", "Unable to open proprietary container URI")
        input.use { raw ->
            val dataIn = DataInputStream(BufferedInputStream(raw, 256 * 1024))
            val magic = ByteArray(6)
            dataIn.readFully(magic)
            if (!magic.contentEquals(MAGIC)) {
                throw VaultException("proprietaryInvalid", "Invalid .pmllm magic header")
            }
            val manifestLen = dataIn.readInt()
            if (manifestLen <= 0 || manifestLen > MAX_MANIFEST_BYTES) {
                throw VaultException("proprietaryInvalid", "Invalid manifest length")
            }
            val manifestBytes = ByteArray(manifestLen)
            dataIn.readFully(manifestBytes)
            val sigLen = dataIn.readUnsignedShort()
            if (sigLen <= 0 || sigLen > MAX_SIG_BYTES) {
                throw VaultException("proprietaryInvalid", "Invalid signature length")
            }
            val sigDer = ByteArray(sigLen)
            dataIn.readFully(sigDer)

            val manifest = JSONObject(String(manifestBytes, Charsets.UTF_8))
            verifyManifestSignature(manifestBytes, sigDer, manifest.getString("publisherPubKeySpki"))

            val modelId = manifest.getString("id")
            val dest = resolveVaultFile(modelId)
            val stage = resolveVaultFile(modelId, ".pmllm.tmp")

            val expiresAtMs = manifest.optLong("expiresAtMs", 0L)
            if (expiresAtMs > 0L && System.currentTimeMillis() > expiresAtMs) {
                throw VaultException("attestationFailed", "Proprietary model license expired")
            }

            val obfSalt = Base64.decode(manifest.getString("obfuscationSalt"), Base64.NO_WRAP)
            if (obfSalt.size != 32) {
                throw VaultException("proprietaryInvalid", "Invalid obfuscation salt length")
            }
            val chunkCount = manifest.getInt("chunkCount")
            if (chunkCount <= 0 || chunkCount > MAX_CHUNK_COUNT) {
                throw VaultException("proprietaryInvalid", "Invalid chunk count")
            }

            val manifestPolicy = manifest.optString("policy", "standardDevice")
            val effectivePolicy = strongestPolicy(manifestPolicy, policyOverride)
            val expectedCert = manifest.optString("expectedSigningCert", "")
            val attestation = runAttestation(randomHexNonce("import-$modelId"))
            enforcePolicy(effectivePolicy, expectedCert.ifEmpty { null }, attestation)

            val manifestSha256 = sha256Hex(manifestBytes)
            val ksAlias = "pmllm_vault_$modelId"

            // Unwrap transport DEK and immediately re-wrap inside Android Keystore with AAD binding.
            val dek = unwrapTransportDek(manifest, passphrase)
            val rewrappedDek: ByteArray
            val rewrappedIv: ByteArray
            try {
                val ksKey = getOrCreateKeystoreAesKey(ksAlias)
                val wrapCipher = Cipher.getInstance("AES/GCM/NoPadding")
                wrapCipher.init(Cipher.ENCRYPT_MODE, ksKey)
                wrapCipher.updateAAD(bindingAad(modelId, manifestSha256, effectivePolicy))
                rewrappedDek = wrapCipher.doFinal(dek)
                rewrappedIv = wrapCipher.iv
            } finally {
                dek.fill(0)
            }

            val binding = JSONObject().apply {
                put("keystoreAlias", ksAlias)
                put("wrappedDek", Base64.encodeToString(rewrappedDek, Base64.NO_WRAP))
                put("dekIv", Base64.encodeToString(rewrappedIv, Base64.NO_WRAP))
                put("policy", effectivePolicy)
                put("aadVersion", 1)
                put("importedAt", System.currentTimeMillis())
            }.toString().toByteArray(Charsets.UTF_8)

            try {
                DataOutputStream(BufferedOutputStream(FileOutputStream(stage), 256 * 1024)).use { out ->
                    out.write(MAGIC)
                    out.writeInt(manifestBytes.size)
                    out.write(manifestBytes)
                    out.writeShort(sigDer.size)
                    out.write(sigDer)
                    out.writeInt(binding.size)
                    out.write(binding)
                    val copyBuf = ByteArray(256 * 1024)
                    for (i in 0 until chunkCount) {
                        val cipherLen = dataIn.readInt()
                        if (cipherLen <= 16 || cipherLen > MAX_CHUNK_CIPHER_BYTES) {
                            throw VaultException("proprietaryInvalid", "Corrupt chunk length at $i")
                        }
                        val iv = ByteArray(12)
                        dataIn.readFully(iv)
                        out.writeInt(cipherLen)
                        out.write(iv)
                        var remaining = cipherLen
                        while (remaining > 0) {
                            val n = dataIn.read(copyBuf, 0, minOf(copyBuf.size, remaining))
                            if (n < 0) throw VaultException("proprietaryInvalid", "Truncated chunk $i")
                            out.write(copyBuf, 0, n)
                            remaining -= n
                        }
                    }
                }
                // Atomic POSIX rename replaces any previous container without a delete window.
                if (!stage.renameTo(dest)) {
                    throw IOException("Failed to promote vault container atomically")
                }
            } catch (e: Exception) {
                stage.delete()
                throw e
            }

            return mapOf(
                "id" to modelId,
                "label" to manifest.optString("label", modelId),
                "format" to manifest.optString("format", "gguf"),
                "family" to manifest.optString("family", "general"),
                "vaultFile" to dest.absolutePath,
                "plainSha256" to manifest.getString("plainSha256"),
                "plainBytes" to manifest.getLong("plainBytes"),
                "policy" to effectivePolicy,
                "embeddedVision" to manifest.optBoolean("embeddedVision", false),
                "embeddedAudio" to manifest.optBoolean("embeddedAudio", false),
                "supportsMtp" to manifest.optBoolean("supportsMtp", false),
            )
        }
    }

    // --- 3. Zero-Plaintext-on-Disk Ephemeral De-Obfuscation & FD Open ---

    private fun openEphemeralContainer(
        modelId: String,
        nonce: String,
        policyOverride: String?,
    ): Map<String, Any> {
        val vaultFile = resolveVaultFile(modelId)
        if (!vaultFile.exists()) {
            throw VaultException("proprietaryInvalid", "Vault container not found for $modelId")
        }
        DataInputStream(BufferedInputStream(vaultFile.inputStream(), 256 * 1024)).use { dataIn ->
            val magic = ByteArray(6)
            dataIn.readFully(magic)
            if (!magic.contentEquals(MAGIC)) {
                throw VaultException("proprietaryInvalid", "Corrupt vault magic")
            }
            val manifestLen = dataIn.readInt()
            if (manifestLen <= 0 || manifestLen > MAX_MANIFEST_BYTES) {
                throw VaultException("proprietaryInvalid", "Invalid vault manifest length")
            }
            val manifestBytes = ByteArray(manifestLen)
            dataIn.readFully(manifestBytes)
            val sigLen = dataIn.readUnsignedShort()
            if (sigLen <= 0 || sigLen > MAX_SIG_BYTES) {
                throw VaultException("proprietaryInvalid", "Invalid vault signature length")
            }
            val sigDer = ByteArray(sigLen)
            dataIn.readFully(sigDer)
            val bindingLen = dataIn.readInt()
            if (bindingLen <= 0 || bindingLen > MAX_BINDING_BYTES) {
                throw VaultException("proprietaryInvalid", "Invalid vault binding length")
            }
            val bindingBytes = ByteArray(bindingLen)
            dataIn.readFully(bindingBytes)

            val manifest = JSONObject(String(manifestBytes, Charsets.UTF_8))
            verifyManifestSignature(manifestBytes, sigDer, manifest.getString("publisherPubKeySpki"))
            if (manifest.getString("id") != modelId) {
                throw VaultException("proprietaryInvalid", "Vault container model ID mismatch")
            }
            val binding = JSONObject(String(bindingBytes, Charsets.UTF_8))

            val manifestPolicy = manifest.optString("policy", "standardDevice")
            val bindingPolicy = strongestPolicy(manifestPolicy, binding.optString("policy", manifestPolicy))
            val effectivePolicy = strongestPolicy(bindingPolicy, policyOverride)
            val expectedCert = manifest.optString("expectedSigningCert", "")
            val expiresAtMs = manifest.optLong("expiresAtMs", 0L)
            if (expiresAtMs > 0L && System.currentTimeMillis() > expiresAtMs) {
                throw VaultException("attestationFailed", "Proprietary model license expired")
            }
            val attestation = runAttestation(nonce)
            enforcePolicy(effectivePolicy, expectedCert.ifEmpty { null }, attestation)

            val decryptStartNs = System.nanoTime()

            // Unwrap DEK via non-exportable Android Keystore key.
            val expectedAlias = "pmllm_vault_$modelId"
            val ksAlias = binding.getString("keystoreAlias")
            if (ksAlias != expectedAlias) {
                throw VaultException("proprietaryInvalid", "Keystore alias mismatch")
            }
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val ksKey = (ks.getKey(ksAlias, null) as? SecretKey)
                ?: throw VaultException("attestationFailed", "Device Keystore key missing for $modelId")
            val unwrap = Cipher.getInstance("AES/GCM/NoPadding")
            unwrap.init(
                Cipher.DECRYPT_MODE,
                ksKey,
                GCMParameterSpec(128, Base64.decode(binding.getString("dekIv"), Base64.NO_WRAP)),
            )
            if (binding.optInt("aadVersion", 0) >= 1) {
                unwrap.updateAAD(bindingAad(modelId, sha256Hex(manifestBytes), bindingPolicy))
            }
            val dek = unwrap.doFinal(Base64.decode(binding.getString("wrappedDek"), Base64.NO_WRAP))

            val plainBytes = manifest.getLong("plainBytes")
            val expectedSha = manifest.getString("plainSha256")
            val chunkCount = manifest.getInt("chunkCount")
            if (plainBytes < 0 || chunkCount <= 0 || chunkCount > MAX_CHUNK_COUNT) {
                dek.fill(0)
                throw VaultException("proprietaryInvalid", "Corrupt vault chunk metadata")
            }
            val obfSalt = Base64.decode(manifest.getString("obfuscationSalt"), Base64.NO_WRAP)
            if (obfSalt.size != 32) {
                dek.fill(0)
                throw VaultException("proprietaryInvalid", "Invalid obfuscation salt length")
            }

            val pfd = allocateAnonymousFd(modelId, plainBytes)
            var cipherBuf = ByteArray(0)
            var plainBuf = ByteArray(0)
            try {
                val digest = MessageDigest.getInstance("SHA-256")
                val helperMd = MessageDigest.getInstance("SHA-256")
                val dec = Cipher.getInstance("AES/GCM/NoPadding")
                val iv = ByteArray(12)
                val idxBuf = ByteArray(4)
                var written = 0L
                val outStream = FileOutputStream(pfd.fileDescriptor)
                for (index in 0 until chunkCount) {
                    val cipherLen = dataIn.readInt()
                    if (cipherLen <= 16 || cipherLen > MAX_CHUNK_CIPHER_BYTES) {
                        throw VaultException("proprietaryInvalid", "Corrupt chunk length at $index")
                    }
                    dataIn.readFully(iv)
                    if (cipherBuf.size < cipherLen) {
                        cipherBuf = ByteArray(cipherLen)
                    }
                    val maxPlainLen = cipherLen - 16
                    if (plainBuf.size < maxPlainLen) {
                        plainBuf.fill(0)
                        plainBuf = ByteArray(maxPlainLen)
                    }
                    dataIn.readFully(cipherBuf, 0, cipherLen)

                    writeIntBe(idxBuf, index)
                    val chunkKey = deriveChunkKey(helperMd, dek, idxBuf, obfSalt)
                    val plainLen = try {
                        dec.init(Cipher.DECRYPT_MODE, SecretKeySpec(chunkKey, "AES"), GCMParameterSpec(128, iv))
                        dec.doFinal(cipherBuf, 0, cipherLen, plainBuf, 0)
                    } finally {
                        chunkKey.fill(0)
                    }

                    deobfuscateInPlace(helperMd, plainBuf, plainLen, idxBuf, obfSalt)
                    digest.update(plainBuf, 0, plainLen)
                    outStream.write(plainBuf, 0, plainLen)
                    written += plainLen
                    plainBuf.fill(0, 0, plainLen)
                }
                outStream.flush()

                val actualSha = digest.digest().joinToString("") { "%02x".format(it) }
                if (written != plainBytes || !actualSha.equals(expectedSha, ignoreCase = true)) {
                    throw VaultException("verificationFailed", "Decrypted payload digest mismatch")
                }
                Os.lseek(pfd.fileDescriptor, 0L, OsConstants.SEEK_SET)
            } catch (e: Exception) {
                pfd.close()
                throw e
            } finally {
                dek.fill(0)
                plainBuf.fill(0)
            }

            val decryptMs = (System.nanoTime() - decryptStartNs) / 1_000_000.0
            val handleId = UUID.randomUUID().toString()
            openHandles[handleId] = pfd
            val rawFd = pfd.fd
            return mapOf(
                "handleId" to handleId,
                "fd" to rawFd,
                "procPath" to "/proc/self/fd/$rawFd",
                "size" to plainBytes,
                "decryptMs" to decryptMs,
                "attestation" to attestation,
            )
        }
    }

    private fun allocateAnonymousFd(modelId: String, plainBytes: Long): ParcelFileDescriptor {
        if (plainBytes <= MEMFD_THRESHOLD_BYTES) {
            var fd: FileDescriptor? = null
            try {
                fd = Os.memfd_create("pmllm_$modelId", 0)
                runCatching { Os.ftruncate(fd, plainBytes) }
                return ParcelFileDescriptor.dup(fd)
            } catch (e: Exception) {
                Log.w(TAG, "memfd_create unavailable, falling back to unlinked FD: ${e.message}")
            } finally {
                if (fd != null) runCatching { Os.close(fd) }
            }
        }
        val tmp = File(appContext.cacheDir, ".pmllm_${UUID.randomUUID()}")
        var fd: FileDescriptor? = null
        try {
            // Create atomically with mode 0600 and immediately unlink before returning.
            fd = Os.open(
                tmp.path,
                OsConstants.O_RDWR or OsConstants.O_CREAT or OsConstants.O_EXCL,
                0x180,
            )
            tmp.delete()
            runCatching { Os.ftruncate(fd, plainBytes) }
            return ParcelFileDescriptor.dup(fd)
        } catch (e: Exception) {
            tmp.delete()
            throw e
        } finally {
            if (fd != null) runCatching { Os.close(fd) }
        }
    }

    private fun writeIntBe(buf: ByteArray, value: Int) {
        buf[0] = (value ushr 24).toByte()
        buf[1] = (value ushr 16).toByte()
        buf[2] = (value ushr 8).toByte()
        buf[3] = value.toByte()
    }

    private fun deriveChunkKey(
        md: MessageDigest,
        dek: ByteArray,
        idxBuf: ByteArray,
        salt: ByteArray,
    ): ByteArray {
        md.reset()
        md.update(dek)
        md.update(salt)
        md.update(idxBuf)
        md.update(CHUNK_KEY_LABEL)
        return md.digest()
    }

    private fun deobfuscateInPlace(
        md: MessageDigest,
        data: ByteArray,
        length: Int,
        idxBuf: ByteArray,
        salt: ByteArray,
    ) {
        md.reset()
        md.update(salt)
        md.update(idxBuf)
        md.update(OBF_LABEL)
        val mask = md.digest() // Always 32 bytes (SHA-256).
        val lut = ROR3_LUT
        var i = 0
        while (i < length) {
            val x = (data[i].toInt() xor mask[i and 31].toInt()) and 0xff
            data[i] = lut[x]
            i++
        }
    }

    // --- 4. Live Memory, Thermal & Hardware Capabilities ---

    private fun readMemoryStats(): Map<String, Any> {
        val memProc = DeviceTelemetry.readProcessMemoryKb()
        val am = appContext.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memInfo = ActivityManager.MemoryInfo()
        am.getMemoryInfo(memInfo)
        val out = mutableMapOf<String, Any>(
            "rssMb" to (memProc.rssKb / 1024.0),
            "peakRssMb" to (memProc.hwmKb / 1024.0),
            "availableRamMb" to (memInfo.availMem / (1024.0 * 1024.0)),
            "totalRamMb" to (memInfo.totalMem / (1024.0 * 1024.0)),
            "thermalStatus" to DeviceTelemetry.readThermalStatus(appContext),
        )
        DeviceTelemetry.readBatteryTempC(appContext)?.let { out["batteryTempC"] = it }
        return out
    }

    private fun readHardwareInfo(): Map<String, Any> {
        val am = appContext.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memInfo = ActivityManager.MemoryInfo()
        am.getMemoryInfo(memInfo)
        val soc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) Build.SOC_MODEL else Build.HARDWARE
        val vulkanFeature = appContext.packageManager.systemAvailableFeatures
            .firstOrNull { it.name == PackageManager.FEATURE_VULKAN_HARDWARE_VERSION }
        val vulkanVersion = if (vulkanFeature != null) {
            val v = vulkanFeature.version
            "${(v shr 22) and 0x3ff}.${(v shr 12) and 0x3ff}.${v and 0xfff}"
        } else {
            "Unavailable"
        }
        val out = mutableMapOf<String, Any>(
            "model" to "${Build.MANUFACTURER} ${Build.MODEL}".trim(),
            "soc" to soc,
            "abis" to Build.SUPPORTED_ABIS.toList(),
            "sdkInt" to Build.VERSION.SDK_INT,
            "cpuCores" to Runtime.getRuntime().availableProcessors(),
            "totalRamMb" to (memInfo.totalMem / (1024.0 * 1024.0)),
            "availableRamMb" to (memInfo.availMem / (1024.0 * 1024.0)),
            "vulkanVersion" to vulkanVersion,
            "isEmulator" to detectEmulator(),
            "thermalStatus" to DeviceTelemetry.readThermalStatus(appContext),
        )
        DeviceTelemetry.readBatteryTempC(appContext)?.let { out["batteryTempC"] = it }
        return out
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        channel?.setMethodCallHandler(null)
        channel = null
        openHandles.values.forEach { runCatching { it.close() } }
        openHandles.clear()
        cryptoWorker.shutdownNow()
        infoWorker.shutdownNow()
    }
}
