package dev.localchat.mobile_llm_app

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.PowerManager
import android.util.Log
import java.io.File

/**
 * Shared low-overhead Android device telemetry readers used by both
 * [SystemHealthMonitor] and [ProprietaryVault].
 */
internal object DeviceTelemetry {
    private const val TAG = "PocketTelemetry"
    val WHITESPACE_RE = Regex("\\s+")

    data class ProcessMemoryKb(val rssKb: Long, val hwmKb: Long)

    fun readProcessMemoryKb(): ProcessMemoryKb {
        var rssKb = 0L
        var hwmKb = 0L
        try {
            File("/proc/self/status").forEachLine { line ->
                when {
                    line.startsWith("VmRSS:") -> rssKb = parseLeadingLong(line.substringAfter(':'))
                    line.startsWith("VmHWM:") -> hwmKb = parseLeadingLong(line.substringAfter(':'))
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed reading /proc/self/status: ${e.message}")
        }
        return ProcessMemoryKb(rssKb = rssKb, hwmKb = hwmKb)
    }

    fun parseLeadingLong(raw: String): Long =
        raw.trim().split(WHITESPACE_RE).firstOrNull()?.toLongOrNull() ?: 0L

    fun readThermalStatus(context: Context): String {
        return try {
            val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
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
        } catch (e: Exception) {
            Log.w(TAG, "Failed reading thermal status: ${e.message}")
            "UNKNOWN"
        }
    }

    fun readBatteryTempC(context: Context): Double? {
        return try {
            val intent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val tenths = intent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE)
            if (tenths != null && tenths != Int.MIN_VALUE && tenths > -500) tenths / 10.0 else null
        } catch (e: Exception) {
            Log.w(TAG, "Failed reading battery temperature: ${e.message}")
            null
        }
    }
}
