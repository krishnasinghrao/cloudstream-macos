package com.lagradost.cloudstream3.extractors.helper

import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/**
 * `AesHelper.cryptoAESHandler` keeps upstream CloudStream's meaning (LIB-04):
 * the data is CryptoJS JSON `{ct, iv, s}`; the key and IV come from the
 * password and `s` (OpenSSL's MD5 key derivation). Encrypt encrypts `ct` and
 * returns base64; decrypt decrypts base64 `ct` and returns the text.
 *
 * The vectors were produced with CryptoJS 4.2.0:
 * `kdf = CryptoJS.kdf.OpenSSL.execute(pass, 8, 4, salt)`,
 * `CryptoJS.AES.encrypt(text, kdf.key, { iv: kdf.iv })`.
 */
class AesHelperTest {
    private class Vector(val text: String, val pass: String, val salt: String, val iv: String, val ct: String)

    private val vectors = listOf(
        Vector(
            text = "hello from the fixture",
            pass = "test-pass",
            salt = "0a1b2c3d4e5f6071",
            iv = "0c6b1dafef25f9aca6c761cb944147e9",
            ct = "qeMPAA5ac00/2bBo1bAHIr2ZAd1+OngS3H+m6cEgX00=",
        ),
        Vector(
            text = """{"file":"https://example.com/v.m3u8"}""",
            pass = "another key",
            salt = "0a1b2c3d4e5f6071",
            iv = "d8adf53c3a976d15c9fc085d8ccd6763",
            ct = "bRPHqRuYhoBZWvfw0E56BiQnthFaluS99tjsVkdtVJ5ebB9HnG8fVBtG0SAEa2Bx",
        ),
    )

    private fun json(ct: String, iv: String, s: String): String {
        val escaped = ct.replace("\\", "\\\\").replace("\"", "\\\"")
        return """{"ct":"$escaped","iv":"$iv","s":"$s"}"""
    }

    @Test
    fun `encrypt encrypts ct with the key and IV derived from the password and salt`() = runBlocking {
        for (v in vectors) {
            val encrypted = AesHelper.cryptoAESHandler(json(v.text, v.iv, v.salt), v.pass.encodeToByteArray(), encrypt = true)
            assertEquals(v.ct, encrypted, "CryptoJS ciphertext for \"${v.text}\"")
        }
    }

    @Test
    fun `decrypt reads CryptoJS JSON`() = runBlocking {
        for (v in vectors) {
            val decrypted = AesHelper.cryptoAESHandler(json(v.ct, v.iv, v.salt), v.pass.encodeToByteArray(), encrypt = false)
            assertEquals(v.text, decrypted)
        }
    }

    @Test
    fun `encrypt then decrypt returns the text`() = runBlocking {
        val v = vectors.first()
        val pass = v.pass.encodeToByteArray()
        val encrypted = AesHelper.cryptoAESHandler(json(v.text, v.iv, v.salt), pass, encrypt = true)!!
        assertEquals(v.text, AesHelper.cryptoAESHandler(json(encrypted, v.iv, v.salt), pass, encrypt = false))
    }

    @Suppress("DEPRECATION")
    @Test
    fun `the padding name overload encrypts the same way`() {
        val v = vectors.first()
        val encrypted = AesHelper.cryptoAESHandler(json(v.text, v.iv, v.salt), v.pass.encodeToByteArray(), true, "AES/CBC/PKCS5PADDING")
        assertEquals(v.ct, encrypted)
    }

    @Test
    fun `encrypt needs CryptoJS JSON`() = runBlocking {
        assertNull(AesHelper.cryptoAESHandler("plain text", "test-pass".encodeToByteArray(), encrypt = true))
    }
}
