package com.oposicontrol.admin.app

import kotlin.test.Test
import kotlin.test.assertEquals

class DesktopSentryRedactionTest {
    @Test
    fun privateTextNeverLeavesTheComputer() {
        assertEquals("fallo de [correo] con [clave]", "fallo de ana@example.com con sb_secret_abc123".redactForSentry())
        assertEquals("sesión [token] y Bearer [token]", "sesión eyJabc.def.ghi y bearer xyz".redactForSentry())
        assertEquals("""{"refresh_token":"[token]"}""", """{"refresh_token":"v1abc-9"}""".redactForSentry())
        assertEquals("Key (username)=([dato]) already exists", "Key (username)=(ana) already exists".redactForSentry())
        assertEquals("El examen no existe", "El examen no existe".redactForSentry())
    }
}
