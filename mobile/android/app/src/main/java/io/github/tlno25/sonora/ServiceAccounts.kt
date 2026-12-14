package io.github.tlno25.sonora

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.browser.auth.AuthTabIntent
import androidx.browser.customtabs.CustomTabsClient
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.testTag
import kotlinx.coroutines.delay
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import io.github.tlno25.sonora.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** In-memory grants are separate from personal server credentials. */
internal object ServiceAccounts {
    val sessions = mutableStateMapOf<PublicProvider, ServiceAccount>()
    val restoring = mutableStateMapOf<PublicProvider, Boolean>()
    val restoreFailed = mutableStateMapOf<PublicProvider, Boolean>()
    private val attempted = mutableSetOf<PublicProvider>()

    // Restore only credentials explicitly retained by the account screen.
    // Never read browser storage or persist short-lived access tokens.
    suspend fun restore(context: android.content.Context, provider: PublicProvider) {
        if (provider in sessions || !attempted.add(provider)) return
        restoring[provider] = true
        try {
            val restored = withContext(Dispatchers.IO) {
                val store = ServerCredentialStore(context, "streaming_" + provider.name.lowercase())
                val credential = store.read() ?: return@withContext null
                when {
                    provider == PublicProvider.YOUTUBE && credential.provider == "youtube-cookie" ->
                        connectYoutubeCookie(credential.password, credential.username.toUInt())
                    provider == PublicProvider.SPOTIFY && credential.provider == "spotify-oauth" -> {
                        val account = restoreServiceAuthorization(provider, credential.server, credential.password)
                        account.refreshCredential()?.let { store.save(credential.copy(password = it)) }
                        account
                    }
                    else -> null
                }
            }
            if (restored != null && provider !in sessions) sessions[provider] = restored
            restoreFailed.remove(provider)
        } catch (e: CancellationException) {
            attempted.remove(provider)
            throw e
        } catch (_: Exception) {
            restoreFailed[provider] = true
        } finally { restoring.remove(provider) }
    }
    class Pending(val authorization: ServiceAuthorization, val clientId: String, val remember: Boolean) {
        // OAuth state is not a credential; compare before handing the callback
        // to the Rust one-time PKCE exchange.
        fun accepts(uri: Uri): Boolean =
            uri.scheme == "sonora-mobile" && uri.host == "account" && uri.path == "/spotify" &&
                uri.getQueryParameters("state").singleOrNull()?.let { state ->
                    state == Uri.parse(authorization.authorizationUrl()).getQueryParameter("state")
                } == true
    }
    var pending: Pending? by mutableStateOf(null)
    var callback: String? by mutableStateOf(null)
}

/** Narrow callback route; never log or persist the incoming URI. */
class AccountCallbackActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.data
        if (url != null && ServiceAccounts.pending?.accepts(url) == true) {
            ServiceAccounts.callback = url.toString()
        } else { finish(); return }
        // Return to the existing app task rather than creating a second workspace.
        startActivity(Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        finish()
    }
}

// The official browser owns the address bar, passwords and cookies. Never
// inject JavaScript, imitate the provider login form or downgrade TLS.
internal fun openProviderTab(activity: Activity, url: Uri, browserPackage: String? = null) {
    require(url.scheme == "https")
    val tab = CustomTabsIntent.Builder().setShowTitle(true).build()
    if (browserPackage != null) tab.intent.setPackage(browserPackage)
    tab.launchUrl(activity, url)
}

@Composable
internal fun ServiceAccountScreen(provider: PublicProvider, activity: Activity, onClose: () -> Unit,
    onSelect: (ServiceLink) -> Unit, onLibrary: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val session = ServiceAccounts.sessions[provider]
    val clientPrefs = context.getSharedPreferences("spotify_remote", 0)
    val store = remember(provider) { ServerCredentialStore(context, "streaming_" + provider.name.lowercase()) }
    var savedAccount by remember(provider) { mutableStateOf(store.hasSaved()) }
    var rememberAccount by remember(provider) { mutableStateOf(savedAccount || provider == PublicProvider.YOUTUBE) }
    var client by remember { mutableStateOf(clientPrefs.getString("clientId", "").orEmpty()) }
    var cookie by remember { mutableStateOf("") }
    var accountIndex by remember { mutableStateOf("0") }
    var busy by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    var kind by remember { mutableStateOf(AccountBrowse.FAVORITES) }
    var parent by remember { mutableStateOf<ServiceLink?>(null) }
    var rows by remember { mutableStateOf<List<ServiceLink>>(emptyList()) }
    var next by remember { mutableStateOf<String?>(null) }
    var loaded by remember { mutableStateOf(false) }
    val google = remember(activity) { Identity.getAuthorizationClient(activity) }
    val browserPackage = remember(activity) { CustomTabsClient.getPackageName(activity, null) }
    val authSupported = remember(activity, browserPackage) {
        browserPackage != null && runCatching { CustomTabsClient.isAuthTabSupported(activity, browserPackage) }.getOrDefault(false)
    }
    val cancelledText = stringResource(R.string.account_browser_cancelled)
    val unavailableText = stringResource(R.string.account_browser_unavailable)
    val authResultContract = remember { AuthTabIntent.AuthenticateUserResultContract() }
    val authLauncher = rememberLauncherForActivityResult(authResultContract) { result ->
        val pending = ServiceAccounts.pending
        if (pending != null) {
            val uri = result.resultUri
            if (result.resultCode == AuthTabIntent.RESULT_OK && uri != null && pending.accepts(uri)) {
                ServiceAccounts.callback = uri.toString()
            } else {
                ServiceAccounts.pending = null
                ServiceAccounts.callback = null
                message = cancelledText
            }
        }
    }
    fun cancelBrowser() {
        ServiceAccounts.pending = null
        ServiceAccounts.callback = null
    }
    fun closeAccount() {
        if (provider == PublicProvider.SPOTIFY) cancelBrowser()
        onClose()
    }
    // Older browsers return via the manifest callback. A closed tab can be
    // cancelled explicitly; stale pending exchanges are also expired.
    LaunchedEffect(ServiceAccounts.pending) {
        val pending = ServiceAccounts.pending ?: return@LaunchedEffect
        delay(600_000)
        if (ServiceAccounts.pending === pending) {
            cancelBrowser()
            message = cancelledText
        }
    }

    fun run(action: suspend () -> Unit) {
        if (busy) return
        busy = true
        message = null
        scope.launch {
            try { action() }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { message = "Could not complete the request. Check authorization, API settings and connection." }
            finally { busy = false }
        }
    }
    fun connected(account: ServiceAccount) {
        ServiceAccounts.sessions[provider] = account
        ServiceAccounts.restoreFailed.remove(provider)
        rows = emptyList(); loaded = false; next = null; parent = null
    }
    suspend fun saveCredential(credentials: ServerCredentials?) {
        try {
            withContext(Dispatchers.IO) {
                if (credentials != null && rememberAccount) store.save(credentials)
                else store.forget()
            }
            savedAccount = store.hasSaved()
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { message = "Connected, but the saved account could not be updated." }
    }
    suspend fun saveSpotify(account: ServiceAccount, id: String) {
        val refresh = account.refreshCredential()
        if (rememberAccount && refresh.isNullOrBlank()) {
            message = "Spotify did not issue a refresh credential; this session is temporary."
            return
        }
        saveCredential(refresh?.let { ServerCredentials(id, "", it, "spotify-oauth") })
    }
    fun reconnect() {
        run {
            val credentials = withContext(Dispatchers.IO) { store.read() } ?: error("No saved account")
            rememberAccount = true
            val account = withContext(Dispatchers.IO) {
                when {
                    provider == PublicProvider.YOUTUBE && credentials.provider == "youtube-cookie" ->
                        connectYoutubeCookie(credentials.password, credentials.username.toUInt())
                    provider == PublicProvider.SPOTIFY && credentials.provider == "spotify-oauth" ->
                        restoreServiceAuthorization(provider, credentials.server, credentials.password)
                    else -> error("Wrong saved account")
                }
            }
            connected(account)
            if (provider == PublicProvider.SPOTIFY) {
                client = credentials.server
                clientPrefs.edit().putString("clientId",client).apply()
                saveSpotify(account, credentials.server)
            }
        }
    }
    fun forget() {
        run {
            withContext(Dispatchers.IO) { store.forget() }
            savedAccount = false; rememberAccount = false
        }
    }
    fun acceptGoogle(result: AuthorizationResult) {
        val access = result.accessToken
        if (access.isNullOrBlank()) { message = "Google did not grant YouTube access."; return }
        run {
            connected(withContext(Dispatchers.IO) { connectGoogleAccessToken(access) })
            // This is a replacement account, not an implicit return to the old Cookie at next launch.
            saveCredential(null)
        }
    }
    val googleLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { result ->
        busy = false
        if (result.resultCode == Activity.RESULT_OK) {
            try { acceptGoogle(google.getAuthorizationResultFromIntent(checkNotNull(result.data))) }
            catch (_: Exception) { message = "Google authorization failed." }
        } else message = "Google authorization cancelled."
    }
    fun signInGoogle() {
        if (busy) return
        busy = true; message = null
        val request = AuthorizationRequest.builder()
            .setRequestedScopes(listOf(Scope("https://www.googleapis.com/auth/youtube.readonly"))).build()
        google.authorize(request).addOnSuccessListener { result ->
            if (result.hasResolution()) {
                val intent = result.pendingIntent
                if (intent == null) { busy = false; message = "Google authorization unavailable." }
                else googleLauncher.launch(IntentSenderRequest.Builder(intent).build())
            } else { busy = false; acceptGoogle(result) }
        }.addOnFailureListener {
            busy = false
            message = "Google authorization failed. Enable YouTube Data API and register this package/signing certificate."
        }
    }
    LaunchedEffect(ServiceAccounts.callback, provider) {
        if (provider != PublicProvider.SPOTIFY) return@LaunchedEffect
        val callback = ServiceAccounts.callback ?: return@LaunchedEffect
        val auth = ServiceAccounts.pending ?: return@LaunchedEffect
        ServiceAccounts.callback = null; ServiceAccounts.pending = null
        run {
            val account = withContext(Dispatchers.IO) { auth.authorization.finish(callback) }
            connected(account)
            rememberAccount = auth.remember
            client = auth.clientId
            saveSpotify(account, auth.clientId)
        }
    }
    fun browse(type: AccountBrowse, collection: ServiceLink? = null, append: Boolean = false) {
        val account = session ?: return
        val cursor = if (append) next ?: return else null
        val text = query.trim()
        run {
            val page = withContext(Dispatchers.IO) { account.browse(type, text, collection?.id.orEmpty(), cursor) }
            kind = type; parent = collection
            rows = if (append) (rows + page.items).distinctBy { it.kind to it.id } else page.items
            next = page.next; loaded = true
            if (provider == PublicProvider.SPOTIFY && savedAccount && rememberAccount) {
                // Keep the rotated refresh token, but never put an access token in storage.
                saveSpotify(account,client.trim())
            }
        }
    }
    Dialog(onDismissRequest = { if (!busy) closeAccount() }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(if (provider == PublicProvider.YOUTUBE) "YouTube Music" else "Spotify", style = MaterialTheme.typography.titleLarge)
                    TextButton(enabled = !busy, onClick = ::closeAccount) { Text("Done") }
                }
                if (ServiceAccounts.restoring[provider] == true) {
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                    Text(stringResource(R.string.workspace_restoring_account))
                } else if (session == null) {
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (ServiceAccounts.restoreFailed[provider] == true) {
                        Text(stringResource(R.string.workspace_restore_failed), color = MaterialTheme.colorScheme.error)
                    }
                    if (savedAccount) {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(enabled = !busy, onClick = ::reconnect) { Text("Reconnect saved account") }
                            TextButton(enabled = !busy, onClick = ::forget) { Text("Forget") }
                        }
                    }
                    if (provider == PublicProvider.YOUTUBE) {
                        Button(enabled = !busy, onClick = ::signInGoogle, modifier = Modifier.fillMaxWidth()) { Text("Sign in with Google") }
                        Text(stringResource(R.string.account_google_android_hint), style = MaterialTheme.typography.bodySmall)
                        OutlinedButton(enabled = !busy, modifier = Modifier.fillMaxWidth(), onClick = {
                            try {
                                openProviderTab(activity, Uri.parse("https://accounts.google.com/ServiceLogin?ltmpl=music&service=youtube&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26next%3Dhttps%253A%252F%252Fmusic.youtube.com%252F"), browserPackage)
                            } catch (_: Exception) { message = unavailableText }
                        }) { Text(stringResource(R.string.account_open_google_page)) }
                        Text(stringResource(R.string.account_website_only), style = MaterialTheme.typography.bodySmall)
                        HorizontalDivider()
                        Text("YouTube Music Cookie", style = MaterialTheme.typography.titleMedium)
                        Text("Paste a Cookie header from your own signed-in YouTube Music session. It is kept in memory unless you opt in to encrypted storage. Never share it with anyone.", style = MaterialTheme.typography.bodySmall)
                        OutlinedTextField(cookie, { cookie = it }, enabled = !busy, visualTransformation = PasswordVisualTransformation(),
                            label = { Text("Cookie") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                        OutlinedTextField(accountIndex, { if (it.length <= 1 && it.all(Char::isDigit)) accountIndex = it },
                            label = { Text("Google account index (0–7)") }, singleLine = true, enabled = !busy)
                        Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                            Checkbox(checked = rememberAccount, enabled = !busy, onCheckedChange = { rememberAccount = it })
                            Text("Remember account on this device")
                        }
                        Button(enabled = !busy && cookie.isNotBlank() && (accountIndex.toIntOrNull() ?: -1) in 0..7, onClick = {
                            val value = cookie; cookie = ""
                            val index = accountIndex.toUInt()
                            run {
                                connected(withContext(Dispatchers.IO) { connectYoutubeCookie(value, index) })
                                saveCredential(ServerCredentials("", index.toString(), value, "youtube-cookie"))
                            }
                        }) { Text("Connect with Cookie") }
                    } else {
                        OutlinedTextField(client, { client = it }, singleLine = true, enabled = !busy && ServiceAccounts.pending == null,
                            label = { Text("Spotify Client ID") }, modifier = Modifier.fillMaxWidth())
                        Text("Register sonora-mobile://account/spotify for library authorization and sonora-mobile://spotify-callback for App Remote playback.", style = MaterialTheme.typography.bodySmall)
                        Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                            Checkbox(checked = rememberAccount, enabled = !busy && ServiceAccounts.pending == null, onCheckedChange = { rememberAccount = it })
                            Text("Remember account on this device")
                        }
                        Button(enabled = !busy && ServiceAccounts.pending == null && client.length == 32, onClick = {
                            run {
                                val auth = withContext(Dispatchers.IO) { beginServiceAuthorization(provider, client.trim()) }
                                clientPrefs.edit().putString("clientId", client.trim()).apply()
                                ServiceAccounts.pending = ServiceAccounts.Pending(auth, client.trim(), rememberAccount)
                                try {
                                    val url = Uri.parse(auth.authorizationUrl())
                                    if (authSupported && browserPackage != null) {
                                        val tab = AuthTabIntent.Builder().build()
                                        tab.intent.setPackage(browserPackage)
                                        tab.launch(authLauncher, url, auth.callbackScheme())
                                    } else {
                                        openProviderTab(activity, url, browserPackage)
                                    }
                                } catch (_: Exception) {
                                    cancelBrowser()
                                    message = unavailableText
                                }
                            }
                        }, modifier = Modifier.fillMaxWidth().testTag("spotify-browser-sign-in")) { Text(stringResource(R.string.account_sign_in_browser)) }
                        Text(stringResource(R.string.account_browser_privacy), style = MaterialTheme.typography.bodySmall)
                        if (ServiceAccounts.pending != null) {
                            Text(stringResource(R.string.account_browser_waiting), style = MaterialTheme.typography.bodySmall)
                            TextButton(onClick = ::cancelBrowser) { Text(stringResource(R.string.account_cancel_sign_in)) }
                        }
                    }
                    }
                } else {
                    Text(session.accountName(), style = MaterialTheme.typography.titleMedium)
                    Button(onClick = onLibrary, enabled = !busy, modifier = Modifier.fillMaxWidth()) {
                        Text(stringResource(R.string.workspace_open_library))
                    }
                    if (savedAccount) TextButton(enabled = !busy, onClick = ::forget) { Text("Forget saved account") }
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FilterChip(selected = kind == AccountBrowse.FAVORITES && loaded, enabled = !busy,
                            onClick = { browse(AccountBrowse.FAVORITES) }, label = { Text("Liked songs") })
                        FilterChip(selected = kind == AccountBrowse.PLAYLISTS && loaded, enabled = !busy,
                            onClick = { browse(AccountBrowse.PLAYLISTS) }, label = { Text("Playlists") })
                        TextButton(enabled = !busy, onClick = {
                            run {
                                withContext(Dispatchers.IO) { store.forget() }
                                savedAccount = false
                                ServiceAccounts.sessions.remove(provider)
                                ServiceAccounts.restoreFailed.remove(provider)
                                rows = emptyList(); loaded = false; next = null; parent = null
                            }
                        }) { Text("Disconnect") }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        OutlinedTextField(query, { query = it }, modifier = Modifier.weight(1f), singleLine = true, label = { Text("Search") })
                        Button(enabled = !busy && query.isNotBlank(), onClick = { browse(AccountBrowse.SEARCH) }) { Text("Search") }
                    }
                    if (parent != null) TextButton(enabled = !busy, onClick = { browse(AccountBrowse.PLAYLISTS) }) { Text("Back to playlists") }
                    LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        itemsIndexed(rows) { _, row ->
                            ListItem(headlineContent = { Text(row.title, maxLines = 2) }, supportingContent = { Text(row.subtitle, maxLines = 1) },
                                trailingContent = {
                                    TextButton(enabled = !busy, onClick = { if (row.kind == "playlist") browse(AccountBrowse.PLAYLIST_ITEMS,row) else onSelect(row) }) {
                                        Text(if (row.kind == "playlist") "Open" else "Play")
                                    }
                                })
                        }
                        if (loaded && rows.isEmpty()) item { Text("No items.") }
                        if (next != null) item { TextButton(enabled = !busy, onClick = { browse(kind,parent,true) }) { Text("Load more") } }
                    }
                }
                if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                message?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        }
    }
}
