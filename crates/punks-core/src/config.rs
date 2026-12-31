use std::path::PathBuf;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Keybinds {
    #[serde(default = "default_navigate_up")]
    pub navigate_up: String,
    #[serde(default = "default_navigate_down")]
    pub navigate_down: String,
    #[serde(default = "default_navigate_back")]
    pub navigate_back: String,
    #[serde(default = "default_confirm")]
    pub confirm: String,
    #[serde(default = "default_new_tab")]
    pub new_tab: String,
    #[serde(default = "default_close_tab")]
    pub close_tab: String,
    #[serde(default = "default_prev_tab")]
    pub prev_tab: String,
    #[serde(default = "default_next_tab")]
    pub next_tab: String,
    #[serde(default = "default_undo")]
    pub undo: String,
    #[serde(default = "default_redo")]
    pub redo: String,
    #[serde(default = "default_play_stop")]
    pub play_stop: String,
    #[serde(default = "default_toggle_inspector")]
    pub toggle_inspector: String,
}

fn default_navigate_up() -> String {
    "W".into()
}
fn default_navigate_down() -> String {
    "S".into()
}
fn default_navigate_back() -> String {
    "A".into()
}
fn default_confirm() -> String {
    "D".into()
}
fn default_new_tab() -> String {
    "T".into()
}
fn default_close_tab() -> String {
    "X".into()
}
fn default_prev_tab() -> String {
    "LeftArrow".into()
}
fn default_next_tab() -> String {
    "RightArrow".into()
}
fn default_undo() -> String {
    "U".into()
}
fn default_redo() -> String {
    "R".into()
}
fn default_play_stop() -> String {
    "Space".into()
}
fn default_toggle_inspector() -> String {
    "I".into()
}
fn default_volume() -> f32 {
    1.0
}
fn default_true() -> bool {
    true
}
impl Default for Keybinds {
    fn default() -> Self {
        Keybinds {
            navigate_up: default_navigate_up(),
            navigate_down: default_navigate_down(),
            navigate_back: default_navigate_back(),
            confirm: default_confirm(),
            new_tab: default_new_tab(),
            close_tab: default_close_tab(),
            prev_tab: default_prev_tab(),
            next_tab: default_next_tab(),
            undo: default_undo(),
            redo: default_redo(),
            play_stop: default_play_stop(),
            toggle_inspector: default_toggle_inspector(),
        }
    }
}

/// How much room each row of a listing takes.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Density {
    Compact,
    #[default]
    Comfortable,
    Spacious,
}

/// What the person chose in the settings drawer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    /// Open the tabs of the last session at startup.
    pub restore_session: bool,
    pub density: Density,
    /// Reduce motion even when the system does not ask for it.
    pub reduce_motion: bool,
    /// Play a sound when it is clicked, or reached with the arrow keys.
    pub preview_on_click: bool,
    pub preview_on_keys: bool,
    pub loop_preview: bool,
    /// Stop shortly after a sound has faded instead of at the end of its file.
    pub skip_silence: bool,
    pub show_waveforms: bool,
    pub show_size: bool,
    /// Spread sounds that lie on top of each other on the map while the pointer
    /// rests on them.
    pub spread_map: bool,
    /// Keep the window above others, such as a DAW to drag sounds into.
    pub always_on_top: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            restore_session: true,
            density: Density::default(),
            reduce_motion: false,
            preview_on_click: true,
            preview_on_keys: true,
            loop_preview: false,
            skip_silence: false,
            show_waveforms: true,
            show_size: false,
            spread_map: false,
            always_on_top: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PunksConfig {
    #[serde(default)]
    pub last_directory: Option<PathBuf>,
    #[serde(default)]
    pub keybinds: Keybinds,
    #[serde(default = "default_volume")]
    pub volume: f32,
    /// Open tab directories, in tab order (blank tabs omitted — there's
    /// nothing in them worth restoring). Missing in configs saved before
    /// tabs existed, so `#[serde(default)]` makes an empty list the fallback
    /// signal to restore from `last_directory` instead.
    #[serde(default)]
    pub tabs: Vec<PathBuf>,
    /// Index into `tabs` of the tab that was active. Clamped on restore, so
    /// a stale value from before some `tabs` entries vanished is harmless.
    #[serde(default)]
    pub active_tab: usize,
    /// Whether the right-hand Inspector pane is shown. The Inspector is
    /// secondary (metadata/facts/tags); hiding it gives Results the full width.
    #[serde(default = "default_true")]
    pub inspector_visible: bool,
    /// Marked sounds, newest first.
    #[serde(default)]
    pub favorites: Vec<PathBuf>,
    /// Lenses kept for searches by sound, newest first.
    #[serde(default)]
    pub lenses: Vec<crate::Lens>,
    #[serde(default)]
    pub settings: Settings,
}

impl Default for PunksConfig {
    fn default() -> Self {
        PunksConfig {
            last_directory: None,
            keybinds: Keybinds::default(),
            volume: default_volume(),
            tabs: Vec::new(),
            active_tab: 0,
            inspector_visible: default_true(),
            favorites: Vec::new(),
            lenses: Vec::new(),
            settings: Settings::default(),
        }
    }
}

fn config_path() -> Option<PathBuf> {
    dirs::config_dir().map(|d| d.join("punks").join("config.json"))
}

pub fn load() -> PunksConfig {
    let Some(path) = config_path() else {
        return PunksConfig::default();
    };

    match std::fs::read_to_string(&path) {
        Ok(contents) => serde_json::from_str(&contents).unwrap_or_else(|e| {
            log::warn!("failed to parse {}: {e}", path.display());
            PunksConfig::default()
        }),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => PunksConfig::default(),
        Err(e) => {
            log::warn!("failed to read {}: {e}", path.display());
            PunksConfig::default()
        }
    }
}

pub fn save(config: &PunksConfig) {
    let Some(path) = config_path() else {
        return;
    };

    if let Some(parent) = path.parent() {
        if let Err(e) = std::fs::create_dir_all(parent) {
            log::warn!("failed to create {}: {e}", parent.display());
            return;
        }
    }

    let json = match serde_json::to_string_pretty(config) {
        Ok(j) => j,
        Err(e) => {
            log::warn!("failed to serialize config: {e}");
            return;
        }
    };

    if let Err(e) = std::fs::write(&path, json) {
        log::warn!("failed to write {}: {e}", path.display());
    }
}
