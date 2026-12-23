package com.oposicontrol.admin.app

import kotlin.test.Test
import kotlin.test.assertEquals

class DesktopSentryRedactionTest {
    @Test
    fun privateTextNeverLeavesTheComputer() {
        assertEquals("fallo de [correo] con [clave]", "fallo de ana@example.com con sb_secret_abc123".redactForSentry())
        assertEquals("sesión [token] y Bearer [token]", "sesión eyJabc.def.ghi y bearer xyz".redactForSentry())
        assertEquals("El examen no existe", "El examen no existe".redactForSentry())
    }
}
