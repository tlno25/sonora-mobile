package io.github.tlno25.sonora

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import io.github.tlno25.sonora.core.MobileRadioStation
import io.github.tlno25.sonora.core.listMobileRadioStations
import io.github.tlno25.sonora.core.addMobileRadioStation
import io.github.tlno25.sonora.core.deleteMobileRadioStation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun RadioStations(directory: String, onClose: () -> Unit, onPlay: (MobileRadioStation) -> Unit) {
    val scope = rememberCoroutineScope()
    var rows by remember { mutableStateOf<List<MobileRadioStation>>(emptyList()) }
    var name by remember { mutableStateOf("") }
    var url by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(true) }
    var failed by remember { mutableStateOf(false) }
    suspend fun refresh(operation: () -> Unit = {}) {
        busy = true
        failed = false
        try {
            rows = withContext(Dispatchers.IO) {
                operation()
                listMobileRadioStations(directory)
            }
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { failed = true }
        finally { busy = false }
    }
    LaunchedEffect(directory) { refresh() }
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(stringResource(R.string.radio_stations)) },
        text = {
            Column(Modifier.heightIn(max = 440.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.radio_hint), style = MaterialTheme.typography.bodySmall)
                OutlinedTextField(name, { name = it }, label = { Text(stringResource(R.string.radio_name)) }, singleLine = true)
                OutlinedTextField(url, { url = it }, label = { Text("https://…") }, singleLine = true)
                Button(enabled = !busy && name.isNotBlank() && url.isNotBlank(), onClick = {
                    scope.launch {
                        val n = name; val u = url
                        refresh { addMobileRadioStation(directory, n, u) }
                        if (!failed) { name = ""; url = "" }
                    }
                }) { Text(stringResource(R.string.radio_add)) }
                if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                if (failed) Text(stringResource(R.string.radio_error), color = MaterialTheme.colorScheme.error)
                rows.forEach { station ->
                    HorizontalDivider()
                    Text(station.name, style = MaterialTheme.typography.titleMedium)
                    Row {
                        TextButton(enabled = !busy, onClick = { onPlay(station) }) { Text(stringResource(R.string.radio_play)) }
                        TextButton(enabled = !busy, onClick = { scope.launch {
                            refresh { deleteMobileRadioStation(directory, station.id) }
                        } }) { Text(stringResource(R.string.radio_delete)) }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.radio_close)) } }
    )
}
