package com.fyona.erp.fyona_flutter

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.util.Base64
import androidx.core.content.ContextCompat
import com.google.android.gms.auth.api.phone.SmsRetriever
import com.google.android.gms.common.api.CommonStatusCodes
import com.google.android.gms.common.api.Status
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.nio.charset.StandardCharsets
import java.security.MessageDigest

/**
 * The verification code fills itself (owner, 01-12) — Google's SMS
 * Retriever: no SMS permission, nothing to allow. The code SMS ends with
 * this app's 11-character hash; Play services hands THAT message (and only
 * it) to the app for 5 minutes after [listen].
 *
 * Channel `fyona/sms_code`:
 *  - appHash → String? (sent to the server, which puts it in the SMS)
 *  - listen  → Boolean (waiting started)
 *  - stop
 *  - (to Dart) message(String) — the whole SMS text; Dart takes the code.
 */
object SmsCodeChannel {
    private var receiver: BroadcastReceiver? = null

    fun register(activity: Activity, messenger: BinaryMessenger) {
        val channel = MethodChannel(messenger, "fyona/sms_code")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "appHash" -> result.success(try { appHash(activity) } catch (_: Exception) { null })
                "listen" -> {
                    stop(activity)
                    val r = object : BroadcastReceiver() {
                        override fun onReceive(context: Context, intent: Intent) {
                            if (intent.action != SmsRetriever.SMS_RETRIEVED_ACTION) return
                            val extras = intent.extras ?: return
                            val status = if (Build.VERSION.SDK_INT >= 33) {
                                extras.getParcelable(SmsRetriever.EXTRA_STATUS, Status::class.java)
                            } else {
                                @Suppress("DEPRECATION") extras.get(SmsRetriever.EXTRA_STATUS) as? Status
                            }
                            if (status?.statusCode == CommonStatusCodes.SUCCESS) {
                                val text = extras.getString(SmsRetriever.EXTRA_SMS_MESSAGE)
                                if (text != null) channel.invokeMethod("message", text)
                            }
                            stop(activity)
                        }
                    }
                    try {
                        ContextCompat.registerReceiver(
                            activity, r, IntentFilter(SmsRetriever.SMS_RETRIEVED_ACTION),
                            SmsRetriever.SEND_PERMISSION, null, ContextCompat.RECEIVER_EXPORTED,
                        )
                        receiver = r
                        SmsRetriever.getClient(activity).startSmsRetriever()
                            .addOnSuccessListener { result.success(true) }
                            .addOnFailureListener { result.success(false) }
                    } catch (_: Exception) {
                        stop(activity)
                        result.success(false)
                    }
                }
                "stop" -> {
                    stop(activity)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun stop(activity: Activity) {
        val r = receiver ?: return
        receiver = null
        try {
            activity.unregisterReceiver(r)
        } catch (_: Exception) {}
    }

    /** Google's app hash: base64(SHA-256("<package> <signing cert hex>"))[0..11]. */
    private fun appHash(context: Context): String? {
        val pm = context.packageManager
        val pkg = context.packageName
        val sig = if (Build.VERSION.SDK_INT >= 28) {
            val info = pm.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES).signingInfo
                ?: return null
            // The current signer (the last one after a key rotation).
            if (info.hasMultipleSigners()) info.apkContentsSigners?.firstOrNull()
            else info.signingCertificateHistory?.lastOrNull()
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(pkg, PackageManager.GET_SIGNATURES).signatures?.firstOrNull()
        } ?: return null
        val md = MessageDigest.getInstance("SHA-256")
        md.update("$pkg ${sig.toCharsString()}".toByteArray(StandardCharsets.UTF_8))
        val hash = md.digest().copyOfRange(0, 9)
        return Base64.encodeToString(hash, Base64.NO_PADDING or Base64.NO_WRAP).substring(0, 11)
    }
}
