package com.mugunth13labs.tailclip.photos

import com.mugunth13labs.tailclip.fs.ShareEntry
import org.json.JSONArray
import org.json.JSONObject

fun buildDeviceInfoJson(
    freeBytes: Long,
    fsServerInfo: com.mugunth13labs.tailclip.fs.FsServerInfo?,
    photoServerInfo: com.mugunth13labs.tailclip.photos.PhotoServerInfo?
): String {
    val root = JSONObject()
        .put("type", "device_info")
        .put("free_storage_bytes", freeBytes)
        .put("capabilities", JSONArray().put("clipboard").put("file-explorer").put("photo-explorer"))

    if (fsServerInfo != null) {
        val sharesArr = JSONArray()
        for (share in fsServerInfo.shares) {
            sharesArr.put(
                JSONObject()
                    .put("id", share.id)
                    .put("name", share.name)
                    .put("mode", com.mugunth13labs.tailclip.fs.ShareConfigStore.coerceMode(share.id, share.mode).wireValue)
            )
        }
        val fsObj = JSONObject()
            .put("host", fsServerInfo.host)
            .put("port", fsServerInfo.port)
            .put("shares", sharesArr)
        root.put("file_server", fsObj)
    }

    if (photoServerInfo != null) {
        val photoObj = JSONObject()
            .put("host", photoServerInfo.host)
            .put("port", photoServerInfo.port)
            .put("access_mode", photoServerInfo.accessMode)
        root.put("photo_server", photoObj)
    }

    return root.toString()
}
