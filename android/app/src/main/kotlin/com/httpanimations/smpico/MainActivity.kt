package com.httpanimations.smpico

import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.os.SystemClock
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.ByteArrayOutputStream
import java.io.FileInputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

class InstallResultReceiver : BroadcastReceiver() {
    companion object {
        private val pending = ConcurrentHashMap<Int, MethodChannel.Result>()
        private val mainHandler = Handler(Looper.getMainLooper())

        fun put(id: Int, result: MethodChannel.Result) {
            pending[id] = result
        }

        fun remove(id: Int) {
            pending.remove(id)
        }

        private fun complete(id: Int, value: Map<String, Any?>) {
            val result = pending.remove(id) ?: return
            mainHandler.post { result.success(value) }
        }

        private fun fail(id: Int, message: String) {
            val result = pending.remove(id) ?: return
            mainHandler.post { result.success(mapOf("success" to false, "message" to message)) }
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        val requestId = intent.getIntExtra("smpico_request_id", -1)
        val id = if (requestId >= 0) requestId else intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
        if (id < 0) return

        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            @Suppress("DEPRECATION")
            val userAction = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            if (userAction != null) {
                userAction.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                context.startActivity(userAction)
            }
            return
        }

        if (status == PackageInstaller.STATUS_SUCCESS) {
            complete(id, mapOf("success" to true, "message" to "Success"))
        } else {
            val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
                ?: "Android package installer failed with status $status"
            fail(id, message)
        }
    }
}

class MainActivity : FlutterActivity() {
    private val channelName = "smpico/device"
    private val io = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var nextUninstallId = 1_000_000

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "deviceInfo" -> io.execute { resultSafe(result) { deviceInfo() } }
                "listPackages" -> io.execute { resultSafe(result) { listPackages() } }
                "packageInfo" -> io.execute {
                    resultSafe(result) { packageInfo(call.argument<String>("packageName").orEmpty()) }
                }
                "packageIcon" -> io.execute {
                    resultSafe(result) { packageIcon(call.argument<String>("packageName").orEmpty()) }
                }
                "installApk" -> installApk(call.argument<String>("path").orEmpty(), result)
                "uninstallPackage" -> uninstallPackage(call.argument<String>("packageName").orEmpty(), result)
                "launchPackage" -> resultSafe(result) { launchPackage(call.argument<String>("packageName").orEmpty()) }
                "permissionsStatus" -> resultSafe(result) { permissionsStatus() }
                "canWritePath" -> io.execute {
                    resultSafe(result) { canWritePath(call.argument<String>("path").orEmpty()) }
                }
                "openInstallSettings" -> resultSafe(result) { openInstallSettings() }
                "openStorageSettings" -> resultSafe(result) { openStorageSettings() }
                else -> result.notImplemented()
            }
        }
    }

    private fun resultSafe(result: MethodChannel.Result, block: () -> Any?) {
        try {
            val value = block()
            mainHandler.post { result.success(value) }
        } catch (e: Exception) {
            mainHandler.post { result.error("native", e.message ?: e.javaClass.simpleName, null) }
        }
    }

    private fun deviceInfo(): Map<String, Any?> {
        val battery = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battery?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = battery?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        val status = battery?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val storage = StatFs(Environment.getExternalStorageDirectory().path)
        var matrixVersion = ""
        try {
            matrixVersion = packageManager.getPackageInfo("com.bytedance.pico.matrix", 0).versionName ?: ""
        } catch (_: PackageManager.NameNotFoundException) {
        }
        return mapOf(
            "serial" to "on-device",
            "model" to Build.MODEL,
            "product" to Build.PRODUCT,
            "firmware" to Build.DISPLAY,
            "displayId" to Build.DISPLAY,
            "matrixVersion" to matrixVersion,
            "androidRelease" to Build.VERSION.RELEASE,
            "batteryPct" to if (level >= 0 && scale > 0) level * 100 / scale else -1,
            "charging" to (status == BatteryManager.BATTERY_STATUS_CHARGING || status == BatteryManager.BATTERY_STATUS_FULL),
            "freeBytes" to storage.availableBytes,
            "totalBytes" to storage.totalBytes,
            "uptimeSec" to SystemClock.elapsedRealtime() / 1000,
        )
    }

    private fun listPackages(): List<Map<String, Any?>> {
        val packages = packageManager.getInstalledPackages(PackageManager.GET_PERMISSIONS)
        return packages.mapNotNull { info ->
            val app = info.applicationInfo ?: return@mapNotNull null
            if ((app.flags and ApplicationInfo.FLAG_SYSTEM) != 0) return@mapNotNull null
            val source = app.sourceDir ?: ""
            mapOf(
                "packageName" to info.packageName,
                "label" to app.loadLabel(packageManager).toString(),
                "versionName" to (info.versionName ?: ""),
                "apkPath" to source,
                "sizeBytes" to File(source).let { if (it.isFile) it.length() else 0 },
                "system" to false,
            )
        }.sortedBy { (it["label"] as String).lowercase() }
    }

    private fun packageInfo(packageName: String): Map<String, Any?> {
        val info = packageManager.getPackageInfo(packageName, PackageManager.GET_PERMISSIONS)
        val app = info.applicationInfo
        val apkPaths = mutableListOf<String>()
        app?.sourceDir?.let { apkPaths.add(it) }
        app?.splitSourceDirs?.let { apkPaths.addAll(it) }
        return mapOf(
            "packageName" to info.packageName,
            "label" to (app?.loadLabel(packageManager)?.toString() ?: info.packageName),
            "versionName" to (info.versionName ?: ""),
            "apkPath" to (app?.sourceDir ?: ""),
            "apkPaths" to apkPaths,
            "permissions" to (info.requestedPermissions?.toList() ?: emptyList<String>()),
        )
    }

    private fun packageIcon(packageName: String): ByteArray {
        val drawable = packageManager.getApplicationIcon(packageName)
        val size = 192
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, size, size)
        drawable.draw(canvas)
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
        bitmap.recycle()
        return out.toByteArray()
    }

    private fun installApk(path: String, result: MethodChannel.Result) {
        val apk = File(path)
        if (!apk.isFile) {
            result.error("install", "APK not found: $path", null)
            return
        }
        io.execute {
            val installer = packageManager.packageInstaller
            var sessionId = -1
            var session: PackageInstaller.Session? = null
            try {
                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                sessionId = installer.createSession(params)
                session = installer.openSession(sessionId)
                session.openWrite("base.apk", 0, apk.length()).use { output ->
                    FileInputStream(apk).use { input -> input.copyTo(output) }
                    session.fsync(output)
                }
                val intent = Intent(this, InstallResultReceiver::class.java).setAction("com.httpanimations.smpico.INSTALL_STATUS")
                val pendingIntent = PendingIntent.getBroadcast(
                    this,
                    sessionId,
                    intent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
                )
                InstallResultReceiver.put(sessionId, result)
                session.commit(pendingIntent.intentSender)
            } catch (e: Exception) {
                if (sessionId >= 0) {
                    InstallResultReceiver.remove(sessionId)
                    try {
                        installer.abandonSession(sessionId)
                    } catch (_: Exception) {
                    }
                }
                mainHandler.post { result.error("install", e.message ?: e.javaClass.simpleName, null) }
            } finally {
                try {
                    session?.close()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun uninstallPackage(packageName: String, result: MethodChannel.Result) {
        if (packageName.isBlank()) {
            result.error("uninstall", "Package name is empty", null)
            return
        }
        val id = synchronized(this) { nextUninstallId++ }
        try {
            val intent = Intent(this, InstallResultReceiver::class.java)
                .setAction("com.httpanimations.smpico.INSTALL_STATUS")
                .putExtra("smpico_request_id", id)
            val pendingIntent = PendingIntent.getBroadcast(
                this,
                id,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
            )
            InstallResultReceiver.put(id, result)
            packageManager.packageInstaller.uninstall(packageName, pendingIntent.intentSender)
        } catch (e: Exception) {
            InstallResultReceiver.remove(id)
            result.error("uninstall", e.message ?: e.javaClass.simpleName, null)
        }
    }

    private fun launchPackage(packageName: String): Map<String, Any?> {
        var intent = packageManager.getLaunchIntentForPackage(packageName)
        if (intent == null) {
            intent = packageManager.getLeanbackLaunchIntentForPackage(packageName)
        }
        if (intent == null) {
            throw IllegalStateException("No launcher activity for $packageName")
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
        return mapOf("success" to true)
    }

    private fun permissionsStatus(): Map<String, Any?> {
        val install = Build.VERSION.SDK_INT < 26 || packageManager.canRequestPackageInstalls()
        val storage = if (Build.VERSION.SDK_INT >= 30) {
            Environment.isExternalStorageManager()
        } else {
            checkSelfPermission(android.Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        }
        return mapOf("install" to install, "storage" to storage)
    }

    private fun canWritePath(path: String): Map<String, Any?> {
        if (path.isBlank()) return mapOf("writable" to false)
        return try {
            val dir = File(path)
            if (!dir.exists()) dir.mkdirs()
            val probe = File(dir, ".smpico_probe_${System.nanoTime()}")
            probe.outputStream().use { }
            val writable = probe.isFile
            probe.delete()
            mapOf("writable" to writable)
        } catch (_: Exception) {
            mapOf("writable" to false)
        }
    }

    private fun openSettings(action: String) {
        try {
            startActivity(
                Intent(action, Uri.parse("package:$packageName"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (_: ActivityNotFoundException) {
            startActivity(
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }

    private fun openInstallSettings(): Map<String, Any?> {
        if (Build.VERSION.SDK_INT >= 26) {
            openSettings(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES)
        }
        return mapOf("success" to true)
    }

    private fun openStorageSettings(): Map<String, Any?> {
        if (Build.VERSION.SDK_INT >= 30) {
            openSettings(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION)
        } else {
            requestPermissions(arrayOf(android.Manifest.permission.WRITE_EXTERNAL_STORAGE), 7331)
        }
        return mapOf("success" to true)
    }
}
