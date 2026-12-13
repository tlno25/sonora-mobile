package io.github.tlno25.sonora

import android.graphics.Bitmap
import io.github.tlno25.sonora.core.ArtworkTheme
import io.github.tlno25.sonora.core.artworkTheme
import androidx.annotation.DrawableRes
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import io.github.tlno25.sonora.core.themePresets
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

/** Neutral palettes follow crates/ui/src/theme.rs, with mobile touch target sizing. */
private val dark = darkColorScheme(
    primary = Color(0xFFFAFAFA), onPrimary = Color(0xFF171717),
    secondary = Color(0xFF919191), onSecondary = Color(0xFF0B0B0B),
    background = Color(0xFF0B0B0B), onBackground = Color(0xFFFAFAFA),
    surface = Color(0xFF171717), onSurface = Color(0xFFFAFAFA),
    surfaceVariant = Color(0xFF262626), onSurfaceVariant = Color(0xFF919191),
    surfaceContainer = Color(0xFF141414), surfaceContainerHigh = Color(0xFF262626),
    surfaceContainerLow = Color(0xFF0B0B0B), surfaceContainerLowest = Color(0xFF070707),
    outline = Color(0xFF505050), outlineVariant = Color(0xFF262626),
    secondaryContainer = Color(0xFF262626), onSecondaryContainer = Color(0xFFFAFAFA),
    error = Color(0xFFFF6369)
)
private val light = lightColorScheme(
    primary = Color(0xFF171717), onPrimary = Color(0xFFFAFAFA),
    secondary = Color(0xFF5E5E5E), onSecondary = Color(0xFFFAFAFA),
    background = Color(0xFFFAFAFA), onBackground = Color(0xFF171717),
    surface = Color(0xFFF5F5F5), onSurface = Color(0xFF171717),
    surfaceVariant = Color(0xFFE5E5E5), onSurfaceVariant = Color(0xFF5E5E5E),
    surfaceContainer = Color.White, surfaceContainerHigh = Color(0xFFE5E5E5),
    surfaceContainerLow = Color(0xFFFAFAFA), surfaceContainerLowest = Color(0xFFEDEDED),
    outline = Color(0xFF9B9B9B), outlineVariant = Color(0xFFD4D4D4),
    secondaryContainer = Color(0xFFE5E5E5), onSecondaryContainer = Color(0xFF171717),
    error = Color(0xFFDC2626)
)
private val inter = FontFamily(Font(R.font.sonora_inter_regular), Font(R.font.sonora_inter_medium, FontWeight.Medium),
    Font(R.font.sonora_inter_semibold, FontWeight.SemiBold), Font(R.font.sonora_inter_bold, FontWeight.Bold))

internal fun coverTheme(bitmap: Bitmap?): ArtworkTheme? {
    bitmap ?: return null
    val small = Bitmap.createScaledBitmap(bitmap, 64, 64, true)
    try {
        val pixels = IntArray(4096)
        small.getPixels(pixels, 0, 64, 0, 0, 64, 64)
        val bytes = ByteArray(4096 * 4)
        for ((index, pixel) in pixels.withIndex()) {
            bytes[index*4] = (pixel shr 16).toByte()
            bytes[index*4+1] = (pixel shr 8).toByte()
            bytes[index*4+2] = pixel.toByte()
            bytes[index*4+3] = (pixel ushr 24).toByte()
        }
        return artworkTheme(bytes)
    } finally { if (small !== bitmap) small.recycle() }
}

private val LocalIconPack = staticCompositionLocalOf { "lucide" }

@Composable internal fun SonoraTheme(appearance: String = "System", artwork: ArtworkTheme? = null, iconPack: String = "lucide", content: @Composable () -> Unit) {
    val t = Typography()
    val preset = remember(appearance) { if (appearance.startsWith("preset:")) themePresets().firstOrNull { "preset:" + it.id == appearance } else null }
    val night = preset?.dark ?: (appearance == "Dark" || (appearance != "Light" && isSystemInDarkTheme()))
    val base = if (night) dark else light
    val adaptive = preset?.colors ?: artwork?.let { if (night) it.dark else it.light }
    fun rgb(value: UInt) = Color(value.toLong() or 0xFF000000L)
    val colors = adaptive?.let { c ->
        base.copy(primary = rgb(c.accent), onPrimary = rgb(c.onAccent),
            background = rgb(c.background), onBackground = rgb(c.foreground),
            surface = rgb(c.surface), onSurface = rgb(c.foreground),
            secondary = rgb(c.muted), surfaceVariant = rgb(c.selected),
            onSurfaceVariant = rgb(c.muted), outline = rgb(c.border), outlineVariant = rgb(c.border),
            surfaceContainerLowest = rgb(c.sidebar), surfaceContainerLow = rgb(c.background),
            surfaceContainer = rgb(c.surface), surfaceContainerHigh = rgb(c.selected),
            surfaceContainerHighest = rgb(c.selected), secondaryContainer = rgb(c.selected),
            onSecondaryContainer = rgb(c.foreground))
    } ?: base
    MaterialTheme(colorScheme = colors,
        shapes = Shapes(extraSmall = RoundedCornerShape(4.dp), small = RoundedCornerShape(6.dp),
            medium = RoundedCornerShape(8.dp), large = RoundedCornerShape(12.dp), extraLarge = RoundedCornerShape(16.dp)),
        typography = Typography(
            displayLarge = t.displayLarge.copy(fontFamily = inter), displayMedium = t.displayMedium.copy(fontFamily = inter),
            displaySmall = t.displaySmall.copy(fontFamily = inter), headlineLarge = t.headlineLarge.copy(fontFamily = inter),
            headlineMedium = t.headlineMedium.copy(fontFamily = inter), headlineSmall = t.headlineSmall.copy(fontFamily = inter),
            titleLarge = t.titleLarge.copy(fontFamily = inter), titleMedium = t.titleMedium.copy(fontFamily = inter),
            titleSmall = t.titleSmall.copy(fontFamily = inter), bodyLarge = t.bodyLarge.copy(fontFamily = inter),
            bodyMedium = t.bodyMedium.copy(fontFamily = inter), bodySmall = t.bodySmall.copy(fontFamily = inter),
            labelLarge = t.labelLarge.copy(fontFamily = inter), labelMedium = t.labelMedium.copy(fontFamily = inter),
            labelSmall = t.labelSmall.copy(fontFamily = inter)), content = {
            CompositionLocalProvider(LocalIconPack provides iconPack, content = content)
        })
}

@Composable internal fun SonoraIcon(@DrawableRes icon: Int, label: String? = null, modifier: Modifier = Modifier.size(20.dp),
    tint: Color = LocalContentColor.current) {
    Icon(painterResource(iconForPack(icon, LocalIconPack.current)), contentDescription = label?.let { sonoraLabel(it) }, modifier = modifier, tint = tint)
}

@Composable internal fun TransportButton(@DrawableRes icon: Int, label: String, enabled: Boolean = true, onClick: () -> Unit) {
    IconButton(onClick = onClick, enabled = enabled) { SonoraIcon(icon, label) }
}
