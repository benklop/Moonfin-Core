package org.moonfin.androidtv

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle

/**
 * Lets someone setting up a device over ADB provision sign-in without an MDM:
 *
 *     adb shell content call --uri content://org.moonfin.androidtv.provisioning \
 *         --method apply --arg '{"server_url":"https://...","device_id":"...","user_count":2}'
 *     adb shell content call --uri content://org.moonfin.androidtv.provisioning --method clear
 *
 * The provider has to be exported for the shell to reach it, so every call
 * checks that it comes from the shell or root user. Other apps on the device
 * get a SecurityException. A content provider is used because it reliably
 * reports its caller; a broadcast or an activity intent does not.
 */
class ProvisioningProvider : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val caller = Binder.getCallingUid()
        if (caller != SHELL_UID && caller != ROOT_UID) {
            throw SecurityException("Provisioning is only accepted from adb")
        }
        val ctx = context ?: throw IllegalStateException("No context")
        val identity = Binder.clearCallingIdentity()
        try {
            when (method) {
                "apply" -> {
                    val json = arg ?: throw IllegalArgumentException("apply needs --arg '<json>'")
                    try {
                        ManagedProvisioning.storeAdb(ctx, json)
                    } catch (e: org.json.JSONException) {
                        throw IllegalArgumentException("Not a JSON object: ${e.message}")
                    }
                }
                "clear" -> ManagedProvisioning.clearAdb(ctx)
                else -> throw IllegalArgumentException("Unknown method $method; use apply or clear")
            }
        } finally {
            Binder.restoreCallingIdentity(identity)
        }
        return Bundle().apply { putBoolean("ok", true) }
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? = null

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int = 0

    private companion object {
        // Process.SHELL_UID and Process.ROOT_UID, which the SDK only names
        // from API 29.
        const val SHELL_UID = 2000
        const val ROOT_UID = 0
    }
}
