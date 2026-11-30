package dev.localchat.mobile_llm_app

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.system.Os
import android.system.OsConstants
import android.util.Base64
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
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.security.spec.X509EncodedKeySpec
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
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
 *    extension 1.3.6.1.4.1.11129.2.1.17 for StrongBox/TEE security level and
 *    Verified Boot posture) + APK signing certificate + root/emulator posture.
 * 2. ECDSA P-256 publisher manifest signature verification.
 * 3. Layered anti-theft protection: per-chunk AES-256-GCM encryption + byte
 *    permutation obfuscation (zero recognizable GGUF/FlatBuffer bytes on disk)
 *    with the model DEK re-wrapped inside a non-exportable AndroidKeyStore key
 *    and stored in `noBackupFilesDir/vault/`.
 * 4. Ephemeral zero-plaintext-on-disk runtime opening via `memfd_create`
 *    (<= 256 MiB) or immediately-unlinked anonymous FD (`0600`, unlinked before
 *    returning) exposed as both raw `fd` and `/proc/self/fd/<fd>`.
 */
class ProprietaryVault(private val activity: Activity) {
    private val worker = Executors.newSingleThreadExecutor()
    private val openHandles = ConcurrentHashMap<String, ParcelFileDescriptor>()

    companion object {
        private val MAGIC = byteArrayOf(0x50, 0x4D, 0x4C, 0x4C, 0x4D, 0x01) // PMLLM\x01
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val ATTESTATION_OID = "1.3.6.1.4.1.11129.2.1.17"
        private const val DEFAULT_DEV_PASSPHRASE = "pmllm-dev-provisioning-key"
        private const val MEMFD_THRESHOLD_BYTES = 256L * 1024L * 1024L
        private val ROR3_LUT = ByteArray(256) { i -> (((i ushr 3) or (i shl 5)) and 0xff).toByte() }
        private val CHUNK_KEY_LABEL = "pmllm-chunk-key-v1".toByteArray(Charsets.US_ASCII)
        private val OBF_LABEL = "pmllm-obf-v1".toByteArray(Charsets.US_ASCII)
    }

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "pocket/vault").setMethodCallHandler(::handle)
    }

    private fun vaultDir(): File = File(activity.noBackupFilesDir, "vault").apply { mkdirs() }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "attest" -> {
                val nonce = call.argument<String>("nonce") ?: UUID.randomUUID().toString()
                worker.execute {
                    try {
                        val report = runAttestation(nonce)
                        activity.runOnUiThread { result.success(report) }
                    } catch (e: Exception) {
                        activity.runOnUiThread { result.error("attestationFailed", e.message, null) }
                    }
                }
            }
            "importProprietary" -> {
                val uri = Uri.parse(call.argument<String>("uri")!!)
                val passphrase = call.argument<String>("passphrase") ?: DEFAULT_DEV_PASSPHRASE
                val policyOverride = call.argument<String>("policyOverride")
                worker.execute {
                    try {
                        val imported = importContainer(uri, passphrase, policyOverride)
                        activity.runOnUiThread { result.success(imported) }
                    } catch (e: VaultException) {
                        activity.runOnUiThread { result.error(e.code, e.message, null) }
                    } catch (e: Exception) {
                        activity.runOnUiThread { result.error("proprietaryInvalid", e.message, null) }
                    }
                }
            }
            "openEphemeral" -> {
                val modelId = call.argument<String>("modelId")!!
                val nonce = call.argument<String>("nonce") ?: UUID.randomUUID().toString()
                val policyOverride = call.argument<String>("policyOverride")
                worker.execute {
                    try {
                        val opened = openEphemeralContainer(modelId, nonce, policyOverride)
                        activity.runOnUiThread { result.success(opened) }
                    } catch (e: VaultException) {
                        activity.runOnUiThread { result.error(e.code, e.message, null) }
                    } catch (e: Exception) {
                        activity.runOnUiThread { result.error("proprietaryInvalid", e.message, null) }
                    }
                }
            }
            "closeEphemeral" -> {
                val handleId = call.argument<String>("handleId")
                if (handleId != null) {
                    openHandles.remove(handleId)?.close()
                }
                result.success(null)
            }
            "removeProprietary" -> {
                val modelId = call.argument<String>("modelId")!!
                worker.execute {
                    File(vaultDir(), "$modelId.pmllm").delete()
                    deleteKeystoreKey("pmllm_vault_$modelId")
                    activity.runOnUiThread { result.success(null) }
                }
            }
            "memoryStats" -> result.success(readMemoryStats())
            "hardwareInfo" -> result.success(readHardwareInfo())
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

        try {
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val generated = generateAttestationKey(alias, challenge, strongBox = true) ||
                generateAttestationKey(alias, challenge, strongBox = false)
            if (generated) {
                val chain = ks.getCertificateChain(alias)
                if (chain != null && chain.isNotEmpty()) {
                    chainLength = chain.size
                    val leaf = chain[0] as X509Certificate
                    leafSha = sha256Hex(leaf.encoded)
                    val ext = leaf.getExtensionValue(ATTESTATION_OID)
                    if (ext != null) {
                        val parsed = parseKeyAttestationExtension(ext)
                        securityLevel = parsed.securityLevel
                        verifiedBootState = parsed.verifiedBootState
                        deviceLocked = parsed.deviceLocked
                        hardwareBacked = securityLevel == "TEE" || securityLevel == "STRONGBOX"
                    }
                }
            }
            ks.deleteEntry(alias)
        } catch (_: Exception) {
            // Retain conservative defaults when keystore attestation is unavailable.
        }

        val isDebuggable = (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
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
            "certificateChainLength" to chainLength,
            "leafCertSha256" to leafSha,
            "challengeNonce" to nonce,
            "hardwareBacked" to hardwareBacked,
            "timestampMs" to System.currentTimeMillis(),
        )
    }

    private fun generateAttestationKey(alias: String, challenge: ByteArray, strongBox: Boolean): Boolean {
        return try {
            val kpg = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, ANDROID_KEYSTORE)
            val builder = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setAttestationChallenge(challenge)
            if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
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
    )

    /**
     * Minimal ASN.1 DER parser for Android Key Attestation extension
     * (OID 1.3.6.1.4.1.11129.2.1.17 -> OCTET STRING wrapping KeyDescription SEQUENCE).
     */
    private fun parseKeyAttestationExtension(rawExtension: ByteArray): ParsedAttestation {
        return try {
            val outer = readDerNode(rawExtension, 0)
            // Extension value is wrapped in an OCTET STRING (tag 0x04).
            val seqBytes = if (outer.tag == 0x04) outer.value else rawExtension
            val rootSeq = readDerNode(seqBytes, 0)
            if (rootSeq.tag != 0x30) {
                return ParsedAttestation("SOFTWARE", "UNKNOWN", false)
            }
            val children = readDerChildren(rootSeq.value)
            // KeyDescription: [0]=attestationVersion, [1]=attestationSecurityLevel (ENUM),
            // [2]=keymasterVersion, [3]=keymasterSecurityLevel (ENUM),
            // [6]=softwareEnforced, [7]=teeEnforced
            val attLevel = children.getOrNull(1)?.intValue() ?: 0
            val kmLevel = children.getOrNull(3)?.intValue() ?: attLevel
            val levelName = when (minOf(attLevel, kmLevel)) {
                2 -> "STRONGBOX"
                1 -> "TEE"
                else -> "SOFTWARE"
            }
            var verifiedBoot = "UNKNOWN"
            var locked = false
            // Search teeEnforced (index 7) for tag 704 (RootOfTrust).
            val teeAuth = children.getOrNull(7)
            if (teeAuth != null && teeAuth.tag == 0x30) {
                for (entry in readDerChildren(teeAuth.value)) {
                    if (entry.contextTag == 704) {
                        val rotSeq = readDerNode(entry.value, 0)
                        val rotFields = readDerChildren(rotSeq.value)
                        locked = rotFields.getOrNull(1)?.value?.firstOrNull()?.toInt() != 0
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
            ParsedAttestation(levelName, verifiedBoot, locked)
        } catch (_: Exception) {
            ParsedAttestation("SOFTWARE", "UNKNOWN", false)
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
        val first = data[pos++].toInt() and 0xff
        var contextTag = -1
        if ((first and 0xc0) == 0x80) {
            val low = first and 0x1f
            contextTag = if (low == 0x1f) {
                var t = 0
                while (true) {
                    val b = data[pos++].toInt() and 0xff
                    t = (t shl 7) or (b and 0x7f)
                    if ((b and 0x80) == 0) break
                }
                t
            } else low
        }
        val lenByte = data[pos++].toInt() and 0xff
        val length = if ((lenByte and 0x80) == 0) {
            lenByte
        } else {
            val count = lenByte and 0x7f
            var l = 0
            for (i in 0 until count) l = (l shl 8) or (data[pos++].toInt() and 0xff)
            l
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
            val pm = activity.packageManager
            val info = pm.getPackageInfo(activity.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
            val sig = info.signingInfo?.apkContentsSigners?.firstOrNull()
            if (sig != null) sha256Hex(sig.toByteArray()) else ""
        } catch (_: Exception) {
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

    private fun verifyManifestSignature(manifestBytes: ByteArray, signatureDer: ByteArray, pubKeyB64: String) {
        val spki = Base64.decode(pubKeyB64, Base64.NO_WRAP)
        val pubKey = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(spki))
        val verifier = Signature.getInstance("SHA256withECDSA")
        verifier.initVerify(pubKey)
        verifier.update(manifestBytes)
        if (!verifier.verify(signatureDer)) {
            throw VaultException("proprietaryInvalid", "Publisher ECDSA signature verification failed")
        }
    }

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
        } catch (_: Exception) {
        }
    }

    private fun unwrapTransportDek(manifest: JSONObject, passphrase: String): ByteArray {
        val wrapped = Base64.decode(manifest.getString("wrappedDek"), Base64.NO_WRAP)
        val iv = Base64.decode(manifest.getString("dekIv"), Base64.NO_WRAP)
        val salt = Base64.decode(manifest.getString("dekSalt"), Base64.NO_WRAP)
        val kdf = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
        val kekBytes = kdf.generateSecret(PBEKeySpec(passphrase.toCharArray(), salt, 100_000, 256)).encoded
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(kekBytes, "AES"), GCMParameterSpec(128, iv))
        val dek = cipher.doFinal(wrapped)
        kekBytes.fill(0)
        return dek
    }

    private fun importContainer(
        uri: Uri,
        passphrase: String,
        policyOverride: String?,
    ): Map<String, Any> {
        val input = activity.contentResolver.openInputStream(uri)
            ?: throw VaultException("importFailed", "Unable to open proprietary container URI")
        input.use { raw ->
            val dataIn = DataInputStream(BufferedInputStream(raw, 256 * 1024))
            val magic = ByteArray(6)
            dataIn.readFully(magic)
            if (!magic.contentEquals(MAGIC)) {
                throw VaultException("proprietaryInvalid", "Invalid .pmllm magic header")
            }
            val manifestLen = dataIn.readInt()
            if (manifestLen <= 0 || manifestLen > 1024 * 1024) {
                throw VaultException("proprietaryInvalid", "Invalid manifest length")
            }
            val manifestBytes = ByteArray(manifestLen)
            dataIn.readFully(manifestBytes)
            val sigLen = dataIn.readUnsignedShort()
            val sigDer = ByteArray(sigLen)
            dataIn.readFully(sigDer)

            val manifest = JSONObject(String(manifestBytes, Charsets.UTF_8))
            verifyManifestSignature(manifestBytes, sigDer, manifest.getString("publisherPubKeySpki"))

            val modelId = manifest.getString("id")
            val effectivePolicy = policyOverride ?: manifest.optString("policy", "standardDevice")
            val expectedCert = manifest.optString("expectedSigningCert", "")
            val attestation = runAttestation("import-$modelId-${System.currentTimeMillis()}")
            enforcePolicy(effectivePolicy, expectedCert.ifEmpty { null }, attestation)

            // Unwrap transport DEK and immediately re-wrap inside Android Keystore.
            val dek = unwrapTransportDek(manifest, passphrase)
            val ksKey = getOrCreateKeystoreAesKey("pmllm_vault_$modelId")
            val wrapCipher = Cipher.getInstance("AES/GCM/NoPadding")
            wrapCipher.init(Cipher.ENCRYPT_MODE, ksKey)
            val rewrappedDek = wrapCipher.doFinal(dek)
            val rewrappedIv = wrapCipher.iv
            dek.fill(0)

            // Write device-bound vault container into noBackupFilesDir/vault/
            // Keep original manifestBytes + sigDer intact for future signature verification,
            // and store Keystore re-wrapped DEK in a separate device-binding header block.
            val binding = JSONObject().apply {
                put("keystoreAlias", "pmllm_vault_$modelId")
                put("wrappedDek", Base64.encodeToString(rewrappedDek, Base64.NO_WRAP))
                put("dekIv", Base64.encodeToString(rewrappedIv, Base64.NO_WRAP))
                put("policy", effectivePolicy)
                put("importedAt", System.currentTimeMillis())
            }.toString().toByteArray(Charsets.UTF_8)

            val dest = File(vaultDir(), "$modelId.pmllm")
            val stage = File(vaultDir(), "$modelId.pmllm.tmp")
            try {
                DataOutputStream(BufferedOutputStream(FileOutputStream(stage), 256 * 1024)).use { out ->
                    out.write(MAGIC)
                    out.writeInt(manifestBytes.size)
                    out.write(manifestBytes)
                    out.writeShort(sigDer.size)
                    out.write(sigDer)
                    out.writeInt(binding.size)
                    out.write(binding)
                    // Copy encrypted/obfuscated chunk frames untouched.
                    val chunkCount = manifest.getInt("chunkCount")
                    val copyBuf = ByteArray(256 * 1024)
                    for (i in 0 until chunkCount) {
                        val cipherLen = dataIn.readInt()
                        if (cipherLen <= 16 || cipherLen > 64 * 1024 * 1024) {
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
                if (dest.exists()) dest.delete()
                check(stage.renameTo(dest)) { "Failed to promote vault container" }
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
        val vaultFile = File(vaultDir(), "$modelId.pmllm")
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
            val manifestBytes = ByteArray(manifestLen)
            dataIn.readFully(manifestBytes)
            val sigLen = dataIn.readUnsignedShort()
            val sigDer = ByteArray(sigLen)
            dataIn.readFully(sigDer)
            val bindingLen = dataIn.readInt()
            val bindingBytes = ByteArray(bindingLen)
            dataIn.readFully(bindingBytes)

            val manifest = JSONObject(String(manifestBytes, Charsets.UTF_8))
            verifyManifestSignature(manifestBytes, sigDer, manifest.getString("publisherPubKeySpki"))
            val binding = JSONObject(String(bindingBytes, Charsets.UTF_8))

            val policy = policyOverride ?: binding.optString("policy", manifest.optString("policy", "standardDevice"))
            val expectedCert = manifest.optString("expectedSigningCert", "")
            val expiresAtMs = manifest.optLong("expiresAtMs", 0L)
            if (expiresAtMs > 0L && System.currentTimeMillis() > expiresAtMs) {
                throw VaultException("attestationFailed", "Proprietary model license expired")
            }
            val attestation = runAttestation(nonce)
            enforcePolicy(policy, expectedCert.ifEmpty { null }, attestation)

            val decryptStartNs = System.nanoTime()

            // Unwrap DEK via non-exportable Android Keystore key.
            val ksAlias = binding.getString("keystoreAlias")
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val ksKey = (ks.getKey(ksAlias, null) as? SecretKey)
                ?: throw VaultException("attestationFailed", "Device Keystore key missing for $modelId")
            val unwrap = Cipher.getInstance("AES/GCM/NoPadding")
            unwrap.init(
                Cipher.DECRYPT_MODE,
                ksKey,
                GCMParameterSpec(128, Base64.decode(binding.getString("dekIv"), Base64.NO_WRAP)),
            )
            val dek = unwrap.doFinal(Base64.decode(binding.getString("wrappedDek"), Base64.NO_WRAP))

            val plainBytes = manifest.getLong("plainBytes")
            val expectedSha = manifest.getString("plainSha256")
            val chunkCount = manifest.getInt("chunkCount")
            val obfSalt = Base64.decode(manifest.getString("obfuscationSalt"), Base64.NO_WRAP)

            // Allocate anonymous unlinked FD (zero visible file on disk) and pre-size.
            val pfd = allocateAnonymousFd(modelId, plainBytes)
            try {
                val digest = MessageDigest.getInstance("SHA-256")
                val helperMd = MessageDigest.getInstance("SHA-256")
                val dec = Cipher.getInstance("AES/GCM/NoPadding")
                val iv = ByteArray(12)
                val idxBuf = ByteArray(4)
                var cipherBuf = ByteArray(0)
                var written = 0L
                val outStream = FileOutputStream(pfd.fileDescriptor)
                for (index in 0 until chunkCount) {
                    val cipherLen = dataIn.readInt()
                    dataIn.readFully(iv)
                    if (cipherBuf.size < cipherLen) {
                        cipherBuf = ByteArray(cipherLen)
                    }
                    dataIn.readFully(cipherBuf, 0, cipherLen)

                    writeIntBe(idxBuf, index)
                    val chunkKey = deriveChunkKey(helperMd, dek, idxBuf, obfSalt)
                    dec.init(Cipher.DECRYPT_MODE, SecretKeySpec(chunkKey, "AES"), GCMParameterSpec(128, iv))
                    val obfPlain = dec.doFinal(cipherBuf, 0, cipherLen)
                    chunkKey.fill(0)

                    deobfuscateInPlace(helperMd, obfPlain, idxBuf, obfSalt)
                    digest.update(obfPlain)
                    outStream.write(obfPlain)
                    written += obfPlain.size
                    // Immediately scrub decrypted plaintext weights from JVM heap.
                    obfPlain.fill(0)
                }
                outStream.flush()
                dek.fill(0)

                val actualSha = digest.digest().joinToString("") { "%02x".format(it) }
                if (written != plainBytes || !actualSha.equals(expectedSha, ignoreCase = true)) {
                    throw VaultException("verificationFailed", "Decrypted payload digest mismatch")
                }
                Os.lseek(pfd.fileDescriptor, 0L, OsConstants.SEEK_SET)
            } catch (e: Exception) {
                dek.fill(0)
                pfd.close()
                throw e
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
        if (plainBytes <= MEMFD_THRESHOLD_BYTES && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val fd: FileDescriptor = Os.memfd_create("pmllm_$modelId", 0)
                runCatching { Os.ftruncate(fd, plainBytes) }
                return ParcelFileDescriptor.dup(fd).also { Os.close(fd) }
            } catch (_: Exception) {
                // Fall back to immediately-unlinked anonymous cache FD.
            }
        }
        val tmp = File(activity.cacheDir, ".pmllm_${UUID.randomUUID()}")
        val raf = RandomAccessFile(tmp, "rw")
        Os.chmod(tmp.path, 0x180) // 0600
        runCatching { raf.setLength(plainBytes) }
        val pfd = ParcelFileDescriptor.dup(raf.fd)
        raf.close()
        // Immediately unlink directory entry while holding open FD: zero named
        // file on disk, kernel reclaims storage automatically on close/exit.
        tmp.delete()
        return pfd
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
        val n = data.size
        while (i < n) {
            val x = (data[i].toInt() xor mask[i and 31].toInt()) and 0xff
            data[i] = lut[x]
            i++
        }
    }

    // --- 4. Live Memory, Thermal & Hardware Capabilities ---

    private fun readThermalStatus(): String {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
                when (pm.currentThermalStatus) {
                    PowerManager.THERMAL_STATUS_NONE -> "NONE"
                    PowerManager.THERMAL_STATUS_LIGHT -> "LIGHT"
                    PowerManager.THERMAL_STATUS_MODERATE -> "MODERATE"
                    PowerManager.THERMAL_STATUS_SEVERE -> "SEVERE"
                    PowerManager.THERMAL_STATUS_CRITICAL -> "CRITICAL"
                    PowerManager.THERMAL_STATUS_EMERGENCY -> "EMERGENCY"
                    PowerManager.THERMAL_STATUS_SHUTDOWN -> "SHUTDOWN"
                    else -> "UNKNOWN"
                }
            } else {
                "UNSUPPORTED"
            }
        } catch (_: Exception) {
            "UNKNOWN"
        }
    }

    private fun readBatteryTempC(): Double? {
        return try {
            val intent = activity.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val tenths = intent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE)
            if (tenths != null && tenths != Int.MIN_VALUE && tenths > -500) tenths / 10.0 else null
        } catch (_: Exception) {
            null
        }
    }

    private fun readMemoryStats(): Map<String, Any> {
        var rssKb = 0L
        var hwmKb = 0L
        try {
            File("/proc/self/status").forEachLine { line ->
                when {
                    line.startsWith("VmRSS:") -> rssKb = parseStatusKb(line)
                    line.startsWith("VmHWM:") -> hwmKb = parseStatusKb(line)
                }
            }
        } catch (_: Exception) {
        }
        val am = activity.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memInfo = ActivityManager.MemoryInfo()
        am.getMemoryInfo(memInfo)
        val out = mutableMapOf<String, Any>(
            "rssMb" to (rssKb / 1024.0),
            "peakRssMb" to (hwmKb / 1024.0),
            "availableRamMb" to (memInfo.availMem / (1024.0 * 1024.0)),
            "totalRamMb" to (memInfo.totalMem / (1024.0 * 1024.0)),
            "thermalStatus" to readThermalStatus(),
        )
        readBatteryTempC()?.let { out["batteryTempC"] = it }
        return out
    }

    private fun parseStatusKb(line: String): Long =
        line.substringAfter(':').trim().split(Regex("\\s+")).firstOrNull()?.toLongOrNull() ?: 0L

    private fun readHardwareInfo(): Map<String, Any> {
        val am = activity.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memInfo = ActivityManager.MemoryInfo()
        am.getMemoryInfo(memInfo)
        val soc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) Build.SOC_MODEL else Build.HARDWARE
        val vulkanFeature = activity.packageManager.systemAvailableFeatures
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
            "thermalStatus" to readThermalStatus(),
        )
        readBatteryTempC()?.let { out["batteryTempC"] = it }
        return out
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    fun dispose() {
        openHandles.values.forEach { runCatching { it.close() } }
        openHandles.clear()
        worker.shutdownNow()
    }
}
