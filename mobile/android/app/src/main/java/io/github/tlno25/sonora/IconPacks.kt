package io.github.tlno25.sonora

/** Original Sonora icon packs; the brand mark is shared. */
internal fun iconForPack(icon: Int, pack: String): Int = when (pack) {
    "iconoir" -> when (icon) {
        R.drawable.sonora_house -> R.drawable.sonora_iconoir_house
        R.drawable.sonora_search -> R.drawable.sonora_iconoir_search
        R.drawable.sonora_library_big -> R.drawable.sonora_iconoir_library_big
        R.drawable.sonora_music -> R.drawable.sonora_iconoir_music
        R.drawable.sonora_disc_3 -> R.drawable.sonora_iconoir_disc_3
        R.drawable.sonora_user_round -> R.drawable.sonora_iconoir_user_round
        R.drawable.sonora_list_music -> R.drawable.sonora_iconoir_list_music
        R.drawable.sonora_heart -> R.drawable.sonora_iconoir_heart
        R.drawable.sonora_heart_filled -> R.drawable.sonora_iconoir_heart_filled
        R.drawable.sonora_plus -> R.drawable.sonora_iconoir_plus
        R.drawable.sonora_ellipsis -> R.drawable.sonora_iconoir_ellipsis
        R.drawable.sonora_play_filled -> R.drawable.sonora_iconoir_play_filled
        R.drawable.sonora_pause_filled -> R.drawable.sonora_iconoir_pause_filled
        R.drawable.sonora_skip_back -> R.drawable.sonora_iconoir_skip_back
        R.drawable.sonora_skip_forward -> R.drawable.sonora_iconoir_skip_forward
        R.drawable.sonora_shuffle -> R.drawable.sonora_iconoir_shuffle
        R.drawable.sonora_repeat -> R.drawable.sonora_iconoir_repeat
        R.drawable.sonora_repeat_one -> R.drawable.sonora_iconoir_repeat_one
        R.drawable.sonora_chevron_left -> R.drawable.sonora_iconoir_chevron_left
        R.drawable.sonora_chevron_up -> R.drawable.sonora_iconoir_chevron_up
        R.drawable.sonora_settings -> R.drawable.sonora_iconoir_settings
        R.drawable.sonora_panel_left_open -> R.drawable.sonora_iconoir_panel_left_open
        R.drawable.sonora_panel_right_open -> R.drawable.sonora_iconoir_panel_right_open
        R.drawable.sonora_radio -> R.drawable.sonora_iconoir_radio
        R.drawable.sonora_history -> R.drawable.sonora_iconoir_history
        else -> icon
    }
    "remix" -> when (icon) {
        R.drawable.sonora_house -> R.drawable.sonora_remix_house
        R.drawable.sonora_search -> R.drawable.sonora_remix_search
        R.drawable.sonora_library_big -> R.drawable.sonora_remix_library_big
        R.drawable.sonora_music -> R.drawable.sonora_remix_music
        R.drawable.sonora_disc_3 -> R.drawable.sonora_remix_disc_3
        R.drawable.sonora_user_round -> R.drawable.sonora_remix_user_round
        R.drawable.sonora_list_music -> R.drawable.sonora_remix_list_music
        R.drawable.sonora_heart -> R.drawable.sonora_remix_heart
        R.drawable.sonora_heart_filled -> R.drawable.sonora_remix_heart_filled
        R.drawable.sonora_plus -> R.drawable.sonora_remix_plus
        R.drawable.sonora_ellipsis -> R.drawable.sonora_remix_ellipsis
        R.drawable.sonora_play_filled -> R.drawable.sonora_remix_play_filled
        R.drawable.sonora_pause_filled -> R.drawable.sonora_remix_pause_filled
        R.drawable.sonora_skip_back -> R.drawable.sonora_remix_skip_back
        R.drawable.sonora_skip_forward -> R.drawable.sonora_remix_skip_forward
        R.drawable.sonora_shuffle -> R.drawable.sonora_remix_shuffle
        R.drawable.sonora_repeat -> R.drawable.sonora_remix_repeat
        R.drawable.sonora_repeat_one -> R.drawable.sonora_remix_repeat_one
        R.drawable.sonora_chevron_left -> R.drawable.sonora_remix_chevron_left
        R.drawable.sonora_chevron_up -> R.drawable.sonora_remix_chevron_up
        R.drawable.sonora_settings -> R.drawable.sonora_remix_settings
        R.drawable.sonora_panel_left_open -> R.drawable.sonora_remix_panel_left_open
        R.drawable.sonora_panel_right_open -> R.drawable.sonora_remix_panel_right_open
        R.drawable.sonora_radio -> R.drawable.sonora_remix_radio
        R.drawable.sonora_history -> R.drawable.sonora_remix_history
        else -> icon
    }
    "solar" -> when (icon) {
        R.drawable.sonora_house -> R.drawable.sonora_solar_house
        R.drawable.sonora_search -> R.drawable.sonora_solar_search
        R.drawable.sonora_library_big -> R.drawable.sonora_solar_library_big
        R.drawable.sonora_music -> R.drawable.sonora_solar_music
        R.drawable.sonora_disc_3 -> R.drawable.sonora_solar_disc_3
        R.drawable.sonora_user_round -> R.drawable.sonora_solar_user_round
        R.drawable.sonora_list_music -> R.drawable.sonora_solar_list_music
        R.drawable.sonora_heart -> R.drawable.sonora_solar_heart
        R.drawable.sonora_heart_filled -> R.drawable.sonora_solar_heart_filled
        R.drawable.sonora_plus -> R.drawable.sonora_solar_plus
        R.drawable.sonora_ellipsis -> R.drawable.sonora_solar_ellipsis
        R.drawable.sonora_play_filled -> R.drawable.sonora_solar_play_filled
        R.drawable.sonora_pause_filled -> R.drawable.sonora_solar_pause_filled
        R.drawable.sonora_skip_back -> R.drawable.sonora_solar_skip_back
        R.drawable.sonora_skip_forward -> R.drawable.sonora_solar_skip_forward
        R.drawable.sonora_shuffle -> R.drawable.sonora_solar_shuffle
        R.drawable.sonora_repeat -> R.drawable.sonora_solar_repeat
        R.drawable.sonora_repeat_one -> R.drawable.sonora_solar_repeat_one
        R.drawable.sonora_chevron_left -> R.drawable.sonora_solar_chevron_left
        R.drawable.sonora_chevron_up -> R.drawable.sonora_solar_chevron_up
        R.drawable.sonora_settings -> R.drawable.sonora_solar_settings
        R.drawable.sonora_panel_left_open -> R.drawable.sonora_solar_panel_left_open
        R.drawable.sonora_panel_right_open -> R.drawable.sonora_solar_panel_right_open
        R.drawable.sonora_radio -> R.drawable.sonora_solar_radio
        R.drawable.sonora_history -> R.drawable.sonora_solar_history
        else -> icon
    }
    else -> icon
}
