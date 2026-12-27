package com.ruyi.community.azruiyoi_community

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.provider.MediaStore
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File

// ACTION_IMAGE_CAPTURE delegates capture to the installed camera app.
internal class SystemCameraPhotoBridge(
    private val activity: Activity,
    private val outputUri: (File) -> Uri = { FileProvider.getUriForFile(activity,
        "${activity.applicationContext.packageName}.fileprovider", it) },
) {
    companion object {
        const val REQUEST = 4104
        var isActive = false
            private set
    }
    private var pending: MethodChannel.Result? = null
    private var target: File? = null

    fun takePhoto(result: MethodChannel.Result) {
        if (pending != null) { result.error("REQUEST_IN_PROGRESS", "相机正在打开", null); return }
        pending = result; isActive = true
        launch()
    }

    private fun launch() {
        val file = File(File(activity.cacheDir, "community-camera").apply { mkdirs() }, "camera_${System.currentTimeMillis()}.jpg")
        target = file
        try {
            val uri = outputUri(file)
            val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
                putExtra(MediaStore.EXTRA_OUTPUT, uri)
                clipData = ClipData.newRawUri("camera_output", uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            }
            activity.startActivityForResult(intent, REQUEST)
        } catch (_: Exception) { fail() }
    }

    fun onActivityResult(request: Int, code: Int): Boolean {
        if (request != REQUEST) return false
        val result = pending
        val file = target
        pending = null; isActive = false; target = null
        if (code == Activity.RESULT_OK && file != null && file.exists() && file.length() > 0) {
            result?.success(file.absolutePath)
        } else { file?.delete(); result?.success(null) }
        return true
    }

    private fun fail() {
        val result = pending
        pending = null; isActive = false; target?.delete(); target = null
        result?.error("CAMERA_UNAVAILABLE", "未找到可用相机", null)
    }

    fun detach() {
        val result = pending
        pending = null; isActive = false; target?.delete(); target = null
        result?.success(null)
    }
}
