package com.fyona.erp.fyona_flutter

import android.app.Activity
import com.google.android.play.core.appupdate.AppUpdateManager
import com.google.android.play.core.appupdate.AppUpdateManagerFactory
import com.google.android.play.core.appupdate.AppUpdateOptions
import com.google.android.play.core.install.InstallStateUpdatedListener
import com.google.android.play.core.install.model.AppUpdateType
import com.google.android.play.core.install.model.InstallStatus
import com.google.android.play.core.install.model.UpdateAvailability
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Google Play In-App Updates (owner, 02-12 — round 2).
 * - info: what Play offers for this install (nothing when not installed from Play).
 * - start: IMMEDIATE (forced, Play's full-screen flow) or FLEXIBLE (optional,
 *   downloads in the background; "downloaded" is sent back so the app offers
 *   a restart). The install keeps the app's data as any Play update does.
 * - complete: installs a downloaded flexible update.
 * Every failure answers soft (null / false) — the app never blocks on it.
 */
object AppUpdateChannel {
    private const val REQUEST = 6193
    private var listener: InstallStateUpdatedListener? = null

    fun register(activity: Activity, messenger: BinaryMessenger) {
        val channel = MethodChannel(messenger, "fyona/app_update")
        var manager: AppUpdateManager? = null
        fun mgr(): AppUpdateManager = manager ?: AppUpdateManagerFactory.create(activity).also { manager = it }

        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "info" -> mgr().appUpdateInfo
                        .addOnSuccessListener { i ->
                            result.success(
                                mapOf(
                                    "available" to (i.updateAvailability() == UpdateAvailability.UPDATE_AVAILABLE),
                                    "inProgress" to (i.updateAvailability() == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS),
                                    "versionCode" to i.availableVersionCode(),
                                    "immediateAllowed" to i.isUpdateTypeAllowed(AppUpdateType.IMMEDIATE),
                                    "flexibleAllowed" to i.isUpdateTypeAllowed(AppUpdateType.FLEXIBLE),
                                    "downloaded" to (i.installStatus() == InstallStatus.DOWNLOADED),
                                )
                            )
                        }
                        .addOnFailureListener { result.success(null) }

                    "start" -> {
                        val immediate = call.argument<Boolean>("immediate") == true
                        val type = if (immediate) AppUpdateType.IMMEDIATE else AppUpdateType.FLEXIBLE
                        val m = mgr()
                        m.appUpdateInfo
                            .addOnSuccessListener { i ->
                                val ok = (i.updateAvailability() == UpdateAvailability.UPDATE_AVAILABLE ||
                                    i.updateAvailability() == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS) &&
                                    i.isUpdateTypeAllowed(type)
                                if (!ok) {
                                    result.success(false)
                                    return@addOnSuccessListener
                                }
                                if (!immediate) {
                                    listener?.let { m.unregisterListener(it) }
                                    val l = InstallStateUpdatedListener { state ->
                                        if (state.installStatus() == InstallStatus.DOWNLOADED) {
                                            activity.runOnUiThread { channel.invokeMethod("downloaded", null) }
                                        }
                                    }
                                    listener = l
                                    m.registerListener(l)
                                }
                                @Suppress("DEPRECATION")
                                val started = m.startUpdateFlowForResult(
                                    i, activity, AppUpdateOptions.newBuilder(type).build(), REQUEST
                                )
                                result.success(started)
                            }
                            .addOnFailureListener { result.success(false) }
                    }

                    "complete" -> {
                        mgr().completeUpdate()
                        result.success(null)
                    }

                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.success(null)
            }
        }
    }
}
