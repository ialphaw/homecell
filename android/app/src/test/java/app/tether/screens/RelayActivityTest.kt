package app.tether.screens

import android.widget.EditText
import app.tether.R
import app.tether.TetherApp
import app.tether.relay.RelayConfig
import app.tether.relay.RelayPushResult
import app.tether.relay.RelayStore
import app.tether.ui.RelayActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RuntimeEnvironment
import org.robolectric.android.controller.ActivityController

@RunWith(ScreenRunner::class)
class RelayActivityTest {
    private val app get() = RuntimeEnvironment.getApplication() as TetherApp
    private val store get() = RelayStore(app)

    @Before fun setUp() {
        Screens.fresh()
        store.clear()
    }

    @Test fun relayUpdatesKeepBothInputViewsAndTheirValues() {
        val controller = open()
        try {
            val activity = controller.get()
            val fields = Screens.all(Screens.root(activity)).filterIsInstance<EditText>()
            assertEquals(2, fields.size)
            val url = fields[0]
            val token = fields[1]
            url.setText("https://relay.example")
            token.setText("enrollment-token")
            token.requestFocus()
            Screens.idle()

            app.relay.notifyChanged()
            Screens.idle()

            val refreshed = Screens.all(Screens.root(activity)).filterIsInstance<EditText>()
            assertSame(url, refreshed[0])
            assertSame(token, refreshed[1])
            assertEquals("https://relay.example", refreshed[0].text.toString())
            assertEquals("enrollment-token", refreshed[1].text.toString())
            assertTrue(token.hasFocus())
        } finally {
            close(controller)
        }
    }

    @Test fun storedPushStatusIsLocalizedAtRenderTime() {
        store.lastPush = RelayPushResult(0L, sent = true, status = 201, reason = null)
        val controller = open()
        try {
            assertTrue(Screens.texts(controller.get()).any { it.contains("sent (201)") })
        } finally {
            close(controller)
        }
    }

    @Test fun creatingASecondRoomRequiresConfirmationThatThePairingQrChanges() {
        store.config = RelayConfig.generate("https://relay.example")
        val controller = open()
        try {
            val activity = controller.get()
            Screens.tap(activity, activity.getString(R.string.relay_create_room))

            val dialog = Screens.alert()
            assertNotNull(dialog)
            assertTrue(Screens.dialogTexts(dialog!!).contains(activity.getString(R.string.relay_replace_room_confirm)))
        } finally {
            close(controller)
        }
    }

    private fun open(): ActivityController<RelayActivity> = Robolectric.buildActivity(RelayActivity::class.java).setup()

    private fun close(controller: ActivityController<RelayActivity>) {
        controller.pause().stop().destroy()
        Screens.idle()
    }
}
