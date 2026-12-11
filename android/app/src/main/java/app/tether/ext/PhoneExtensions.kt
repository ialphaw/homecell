package app.tether.ext

import app.tether.R
import app.tether.TetherApp
import app.tether.core.ext.EchoExtension
import app.tether.core.ext.TetherExtension
import app.tether.relay.RelayExtension
import app.tether.relay.RelayStore
import app.tether.ui.Language

/**
 * The extensions the Android phone runs (protocol §7, docs/EXTENDING.md). Add yours here: Hub registers this list once,
 * routes their messages from the fallback of its message switch and announces them in every status. An extension
 * whose id or types break the rules is refused at registration (logged), never half-registered.
 */
fun phoneExtensions(app: TetherApp): List<TetherExtension> = listOf(
    EchoExtension(),
    RelayExtension(
        RelayStore(app),
        app.relay,
        app.keys::deviceName,
        { name -> Language.wrap(app).getString(R.string.relay_test_push_body, name) },
    ),
)
