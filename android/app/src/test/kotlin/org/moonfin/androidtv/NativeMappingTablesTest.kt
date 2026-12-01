package org.moonfin.androidtv

import android.view.KeyEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeMappingTablesTest {
    @Test
    fun `default table maps the d-pad and confirm keys`() {
        val table = NativeMappingTables.DEFAULT
        assertEquals(NativeMappingTables.RETRO_UP, table[KeyEvent.KEYCODE_DPAD_UP])
        assertEquals(NativeMappingTables.RETRO_DOWN, table[KeyEvent.KEYCODE_DPAD_DOWN])
        assertEquals(NativeMappingTables.RETRO_LEFT, table[KeyEvent.KEYCODE_DPAD_LEFT])
        assertEquals(NativeMappingTables.RETRO_RIGHT, table[KeyEvent.KEYCODE_DPAD_RIGHT])
        assertEquals(NativeMappingTables.RETRO_A, table[KeyEvent.KEYCODE_DPAD_CENTER])
        assertEquals(NativeMappingTables.RETRO_A, table[KeyEvent.KEYCODE_ENTER])
    }

    @Test
    fun `back, home and volume keys are never bound or swallowed`() {
        val table = NativeMappingTables.DEFAULT
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_BACK])
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_HOME])
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_VOLUME_UP])
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_VOLUME_DOWN])
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_VOLUME_MUTE])
    }

    @Test
    fun `media keys are swallowed by default`() {
        val table = NativeMappingTables.DEFAULT
        assertEquals(NativeMappingTables.SWALLOW, table[KeyEvent.KEYCODE_MEDIA_FAST_FORWARD])
        assertEquals(NativeMappingTables.SWALLOW, table[KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE])
    }

    @Test
    fun `a user binding overrides the swallow entry`() {
        val table = NativeMappingTables.custom(
            mapOf(KeyEvent.KEYCODE_MEDIA_FAST_FORWARD to NativeMappingTables.RETRO_L1),
        )
        assertEquals(NativeMappingTables.RETRO_L1, table[KeyEvent.KEYCODE_MEDIA_FAST_FORWARD])
    }

    @Test
    fun `null overrides return the default table identically`() {
        val table = NativeMappingTables.custom(null)
        assertEquals(NativeMappingTables.DEFAULT.toList(), table.toList())
    }

    @Test
    fun `custom never mutates the default table`() {
        NativeMappingTables.custom(mapOf(KeyEvent.KEYCODE_MEDIA_FAST_FORWARD to NativeMappingTables.RETRO_L1))
        assertEquals(NativeMappingTables.SWALLOW, NativeMappingTables.DEFAULT[KeyEvent.KEYCODE_MEDIA_FAST_FORWARD])

        NativeMappingTables.custom(mapOf(KeyEvent.KEYCODE_DPAD_UP to NativeMappingTables.RETRO_B))
        assertEquals(NativeMappingTables.RETRO_UP, NativeMappingTables.DEFAULT[KeyEvent.KEYCODE_DPAD_UP])
    }

    @Test
    fun `out-of-range keycodes and indices in overrides are ignored`() {
        val table = NativeMappingTables.custom(
            mapOf(
                -1 to NativeMappingTables.RETRO_A,
                NativeMappingTables.TABLE_SIZE to NativeMappingTables.RETRO_A,
                KeyEvent.KEYCODE_DPAD_UP to -1,
                KeyEvent.KEYCODE_DPAD_DOWN to 16,
            ),
        )
        assertEquals(NativeMappingTables.RETRO_UP, table[KeyEvent.KEYCODE_DPAD_UP])
        assertEquals(NativeMappingTables.RETRO_DOWN, table[KeyEvent.KEYCODE_DPAD_DOWN])
    }

    @Test
    fun `indexFor returns NONE outside the table's range`() {
        val table = NativeMappingTables.DEFAULT
        assertEquals(NativeMappingTables.NONE, NativeMappingTables.indexFor(table, NativeMappingTables.TABLE_SIZE))
        assertEquals(NativeMappingTables.NONE, NativeMappingTables.indexFor(table, -1))
    }

    @Test
    fun `an unbound trigger keeps the default L2 and R2 bits`() {
        val table = NativeMappingTables.custom(null)
        assertEquals(NativeMappingTables.RETRO_L2, table[KeyEvent.KEYCODE_BUTTON_L2])
        assertEquals(NativeMappingTables.RETRO_R2, table[KeyEvent.KEYCODE_BUTTON_R2])
    }

    @Test
    fun `a rebound trigger resolves to the chosen button`() {
        val table = NativeMappingTables.custom(
            mapOf(KeyEvent.KEYCODE_BUTTON_L2 to NativeMappingTables.RETRO_A),
        )
        assertEquals(NativeMappingTables.RETRO_A, NativeMappingTables.indexFor(table, KeyEvent.KEYCODE_BUTTON_L2))
        assertEquals(NativeMappingTables.RETRO_R2, NativeMappingTables.indexFor(table, KeyEvent.KEYCODE_BUTTON_R2))
    }

    @Test
    fun `trigger bindings saved under the old synthetic codes still load`() {
        val table = NativeMappingTables.custom(
            mapOf(
                NativeMappingTables.SYNTHETIC_KEYCODE_L2 to NativeMappingTables.RETRO_A,
                NativeMappingTables.SYNTHETIC_KEYCODE_R2 to NativeMappingTables.RETRO_B,
            ),
        )
        assertEquals(NativeMappingTables.RETRO_A, table[KeyEvent.KEYCODE_BUTTON_L2])
        assertEquals(NativeMappingTables.RETRO_B, table[KeyEvent.KEYCODE_BUTTON_R2])
    }

    @Test
    fun `binding a key to a button unbinds the default that used to drive it`() {
        val table = NativeMappingTables.custom(
            mapOf(KeyEvent.KEYCODE_BUTTON_L2 to NativeMappingTables.RETRO_A),
        )
        assertEquals(NativeMappingTables.RETRO_A, table[KeyEvent.KEYCODE_BUTTON_L2])
        // RETRO_A is the only index with several defaults; every one of them goes,
        // or the old key would keep firing alongside the new one.
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_BUTTON_A])
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_DPAD_CENTER])
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_ENTER])
        // Untouched buttons keep their defaults.
        assertEquals(NativeMappingTables.RETRO_B, table[KeyEvent.KEYCODE_BUTTON_B])
    }

    @Test
    fun `a key bound to a new button keeps its own entry and frees the old one`() {
        val table = NativeMappingTables.custom(
            mapOf(KeyEvent.KEYCODE_BUTTON_A to NativeMappingTables.RETRO_Y),
        )
        assertEquals(NativeMappingTables.RETRO_Y, table[KeyEvent.KEYCODE_BUTTON_A])
        assertEquals(NativeMappingTables.NONE, table[KeyEvent.KEYCODE_BUTTON_Y])
    }

    @Test
    fun `an unbound layout is unaffected by the exclusivity pass`() {
        assertEquals(NativeMappingTables.RETRO_A, NativeMappingTables.custom(null)[KeyEvent.KEYCODE_BUTTON_A])
        val table = NativeMappingTables.custom(emptyMap())
        assertEquals(NativeMappingTables.RETRO_A, table[KeyEvent.KEYCODE_DPAD_CENTER])
        assertEquals(NativeMappingTables.RETRO_L2, table[KeyEvent.KEYCODE_BUTTON_L2])
    }

    @Test
    fun `the emulator js table maps the guide button to menu`() {
        assertEquals("MENU", GameInputRouter.EMULATOR_JS_KEYS[KeyEvent.KEYCODE_BUTTON_MODE])
        // Start and Select keep their long-standing labels: the chord is a UI
        // gesture, not a rename.
        assertEquals("START", GameInputRouter.EMULATOR_JS_KEYS[KeyEvent.KEYCODE_BUTTON_START])
        assertEquals("SELECT", GameInputRouter.EMULATOR_JS_KEYS[KeyEvent.KEYCODE_BUTTON_SELECT])
    }
}

class GameInputRouterDrainTest {
    private val router = GameInputRouter(
        object : GameInputRouter.Callbacks {
            override fun onEmulatorButton(label: String, pressed: Boolean, device: Map<String, String>?) {}
            override fun onEmulatorKeyboard(keyCode: Int) {}
            override fun onNavigate(axis: String, direction: String) {}
            override fun onBlockedPadButton() {}
        },
    )

    @Test
    fun `a label held at exit is consumed until its release, then freed`() {
        router.armDrainForTest(listOf("BUTTON_2"))
        // The press is still down: repeats and the release are all eaten.
        assertTrue(router.drainForTest(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_BUTTON_A))
        assertTrue(router.drainForTest(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_BUTTON_A))
        // Released: the same button is plain input again.
        assertFalse(router.drainForTest(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_BUTTON_A))
    }

    @Test
    fun `unrelated buttons pass through a live drain`() {
        router.armDrainForTest(listOf("BUTTON_2"))
        assertFalse(router.drainForTest(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_BUTTON_B))
        // The drain itself is untouched by the pass-through.
        assertTrue(router.drainForTest(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_BUTTON_A))
    }

    @Test
    fun `a key with no emulator label is never drained`() {
        router.armDrainForTest(listOf("BUTTON_2"))
        // C is a real pad button with no EmulatorJS label, so it is invisible
        // to the drain whatever is held.
        assertFalse(router.drainForTest(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_BUTTON_C))
    }

    @Test
    fun `starting a new game clears an armed drain`() {
        router.armDrainForTest(listOf("BUTTON_2"))
        router.setGameActive(true)
        assertFalse(router.drainForTest(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_BUTTON_A))
    }
}
