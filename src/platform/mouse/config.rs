use std::{collections::BTreeMap, path::PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Direction {
    #[default]
    System,
    Windows,
    Natural,
    Reverse,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, Hash, PartialEq, Serialize)]
#[serde(tag = "source", content = "code", rename_all = "camelCase")]
pub enum Trigger {
    Button(u16),
    Key(u16),
    Logitech(u16),
}

impl Trigger {
    pub fn title(self) -> String {
        match self {
            Self::Button(2) => "中键".into(),
            Self::Button(value) => format!("鼠标键 {}", u32::from(value) + 1),
            Self::Key(54 | 55) => "⌘".into(),
            Self::Key(56 | 60) => "⇧".into(),
            Self::Key(58 | 61) => "⌥".into(),
            Self::Key(59 | 62) => "⌃".into(),
            Self::Key(code) => format!("键码 {code}"),
            Self::Logitech(code) => format!("Logitech {code:#06x}"),
        }
    }
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Action {
    Shortcut {
        key: u16,
        modifiers: u64,
    },
    System {
        action: SystemAction,
    },
    Open {
        path: PathBuf,
        #[serde(default)]
        arguments: Vec<String>,
    },
    Script {
        path: PathBuf,
        #[serde(default)]
        arguments: Vec<String>,
    },
    Scroll {
        horizontal: i16,
        vertical: i16,
    },
    Button {
        button: u16,
    },
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SystemAction {
    Back,
    Forward,
    MissionControl,
    AppWindows,
    PreviousSpace,
    NextSpace,
    Desktop,
    AppSwitcher,
    Screenshot,
    SelectScreenshot,
    Finder,
    NewFinderWindow,
    Copy,
    Paste,
    Cut,
    Undo,
    Redo,
    SelectAll,
    VolumeUp,
    VolumeDown,
    Mute,
    PlayPause,
    NextTrack,
    PreviousTrack,
}

impl SystemAction {
    pub const ALL: [(&'static str, Self); 24] = [
        ("后退", Self::Back),
        ("前进", Self::Forward),
        ("调度中心", Self::MissionControl),
        ("应用窗口", Self::AppWindows),
        ("上一个空间", Self::PreviousSpace),
        ("下一个空间", Self::NextSpace),
        ("显示桌面", Self::Desktop),
        ("切换应用", Self::AppSwitcher),
        ("截取全屏", Self::Screenshot),
        ("截取区域", Self::SelectScreenshot),
        ("打开访达", Self::Finder),
        ("新建访达窗口", Self::NewFinderWindow),
        ("拷贝", Self::Copy),
        ("粘贴", Self::Paste),
        ("剪切", Self::Cut),
        ("撤销", Self::Undo),
        ("重做", Self::Redo),
        ("全选", Self::SelectAll),
        ("增大音量", Self::VolumeUp),
        ("减小音量", Self::VolumeDown),
        ("静音", Self::Mute),
        ("播放 / 暂停", Self::PlayPause),
        ("下一首", Self::NextTrack),
        ("上一首", Self::PreviousTrack),
    ];
}

impl Action {
    pub fn title(&self) -> String {
        match self {
            Self::Shortcut { key, modifiers } => format!(
                "{}{}",
                modifiers_title(*modifiers),
                Trigger::Key(*key).title()
            ),
            Self::System { action } => SystemAction::ALL
                .iter()
                .find(|(_, item)| item == action)
                .map_or("系统操作", |(title, _)| title)
                .to_owned(),
            Self::Open { path, .. } => format!(
                "打开 {}",
                path.file_name().unwrap_or_default().to_string_lossy()
            ),
            Self::Script { path, .. } => format!(
                "运行 {}",
                path.file_name().unwrap_or_default().to_string_lossy()
            ),
            Self::Scroll {
                horizontal,
                vertical,
            } => format!("滚动 {horizontal} / {vertical}"),
            Self::Button { button } => format!("点击 {}", Trigger::Button(*button).title()),
        }
    }
}

pub const SHIFT: u64 = 1 << 17;
pub const CONTROL: u64 = 1 << 18;
pub const OPTION: u64 = 1 << 19;
pub const COMMAND: u64 = 1 << 20;
pub const FUNCTION: u64 = 1 << 23;

pub fn modifier_for(key: u16) -> Option<u64> {
    match key {
        54 | 55 => Some(COMMAND),
        56 | 60 => Some(SHIFT),
        58 | 61 => Some(OPTION),
        59 | 62 => Some(CONTROL),
        63 => Some(FUNCTION),
        _ => None,
    }
}

fn modifiers_title(flags: u64) -> String {
    [
        (CONTROL, '⌃'),
        (OPTION, '⌥'),
        (SHIFT, '⇧'),
        (COMMAND, '⌘'),
        (FUNCTION, 'ⓕ'),
    ]
    .into_iter()
    .filter_map(|(mask, symbol)| (flags & mask != 0).then_some(symbol))
    .collect()
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct Binding {
    pub trigger: Trigger,
    pub action: Action,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
#[serde(default, rename_all = "camelCase")]
pub struct AppProfile {
    pub excluded: bool,
    pub enabled: Option<bool>,
    pub direction: Option<Direction>,
    pub reverse_horizontal: Option<bool>,
    pub reverse_vertical: Option<bool>,
    pub smooth_horizontal: Option<bool>,
    pub smooth_vertical: Option<bool>,
    pub speed: Option<f64>,
    pub step: Option<f64>,
    pub duration: Option<f64>,
    pub dead_zone: Option<f64>,
    pub trackpad: Option<bool>,
    pub high_resolution: Option<bool>,
    pub inherit_bindings: bool,
    pub bindings: Vec<Binding>,
    pub keys: Option<ScrollKeys>,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Serialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ScrollKeys {
    pub horizontal: Option<Trigger>,
    pub boost: Option<Trigger>,
    pub bypass: Option<Trigger>,
}

impl Default for ScrollKeys {
    fn default() -> Self {
        Self {
            horizontal: Some(Trigger::Key(56)),
            boost: Some(Trigger::Key(58)),
            bypass: Some(Trigger::Key(55)),
        }
    }
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Mouse {
    pub enabled: bool,
    pub direction: Direction,
    pub reverse_horizontal: bool,
    pub reverse_vertical: bool,
    pub smooth_horizontal: bool,
    pub smooth_vertical: bool,
    pub speed: f64,
    pub step: f64,
    pub duration: f64,
    pub dead_zone: f64,
    pub trackpad: bool,
    pub high_resolution: bool,
    pub keys: ScrollKeys,
    // Earlier versions stored three modifier key codes directly.
    pub toggle_key: Option<u16>,
    pub dash_key: Option<u16>,
    pub block_key: Option<u16>,
    #[serde(alias = "excludedBundleIDs")]
    pub excluded_bundle_ids: Vec<String>,
    pub profiles: BTreeMap<String, AppProfile>,
    pub bindings: Vec<Binding>,
}

impl Default for Mouse {
    fn default() -> Self {
        Self {
            enabled: false,
            direction: Direction::System,
            reverse_horizontal: false,
            reverse_vertical: true,
            smooth_horizontal: false,
            smooth_vertical: false,
            speed: 1.,
            step: 12.,
            duration: 3.75,
            dead_zone: 0.,
            trackpad: false,
            high_resolution: false,
            keys: ScrollKeys::default(),
            toggle_key: None,
            dash_key: None,
            block_key: None,
            excluded_bundle_ids: Vec::new(),
            profiles: BTreeMap::new(),
            bindings: Vec::new(),
        }
    }
}

#[derive(Clone, Copy)]
pub struct Effective {
    pub direction: Direction,
    pub reverse: (bool, bool),
    pub smooth: (bool, bool),
    pub speed: f64,
    pub step: f64,
    pub duration: f64,
    pub dead_zone: f64,
    pub trackpad: bool,
    pub high_resolution: bool,
    pub keys: ScrollKeys,
}

impl Mouse {
    fn global(&self) -> Effective {
        let old = |configured: Option<u16>, current: Option<Trigger>| {
            configured.map(Trigger::Key).or(current)
        };
        Effective {
            direction: self.direction,
            reverse: (self.reverse_horizontal, self.reverse_vertical),
            smooth: (self.smooth_horizontal, self.smooth_vertical),
            speed: self.speed.clamp(0.1, 5.),
            step: self.step.clamp(1., 100.),
            duration: self.duration.clamp(0.5, 10.),
            dead_zone: self.dead_zone.clamp(0., 100.),
            trackpad: self.trackpad,
            high_resolution: self.high_resolution,
            keys: ScrollKeys {
                horizontal: old(self.toggle_key, self.keys.horizontal),
                boost: old(self.dash_key, self.keys.boost),
                bypass: old(self.block_key, self.keys.bypass),
            },
        }
    }

    pub fn has_active_rules(&self) -> bool {
        self.enabled
            || self
                .profiles
                .values()
                .any(|profile| !profile.excluded && profile.enabled == Some(true))
    }

    pub fn uses_logitech(&self) -> bool {
        let is_logitech = |trigger| matches!(trigger, Trigger::Logitech(_));
        let logitech_keys = |keys: ScrollKeys| {
            [keys.horizontal, keys.boost, keys.bypass]
                .into_iter()
                .flatten()
                .any(is_logitech)
        };
        let logitech_binding =
            |bindings: &[Binding]| bindings.iter().any(|entry| is_logitech(entry.trigger));
        logitech_keys(self.global().keys)
            || logitech_binding(&self.bindings)
            || self.profiles.values().any(|profile| {
                !profile.excluded
                    && (profile.keys.is_some_and(logitech_keys)
                        || logitech_binding(&profile.bindings))
            })
    }

    pub fn effective(&self, app: &str) -> Option<Effective> {
        let profile = self.profiles.get(app);
        if !profile
            .and_then(|profile| profile.enabled)
            .unwrap_or(self.enabled)
            || self.excluded_bundle_ids.iter().any(|id| id == app)
        {
            return None;
        }
        let mut value = self.global();
        if let Some(profile) = profile {
            if profile.excluded {
                return None;
            }
            value.direction = profile.direction.unwrap_or(value.direction);
            value.reverse.0 = profile.reverse_horizontal.unwrap_or(value.reverse.0);
            value.reverse.1 = profile.reverse_vertical.unwrap_or(value.reverse.1);
            value.smooth.0 = profile.smooth_horizontal.unwrap_or(value.smooth.0);
            value.smooth.1 = profile.smooth_vertical.unwrap_or(value.smooth.1);
            value.speed = profile.speed.unwrap_or(value.speed).clamp(0.1, 5.);
            value.step = profile.step.unwrap_or(value.step).clamp(1., 100.);
            value.duration = profile.duration.unwrap_or(value.duration).clamp(0.5, 10.);
            value.dead_zone = profile.dead_zone.unwrap_or(value.dead_zone).clamp(0., 100.);
            value.trackpad = profile.trackpad.unwrap_or(value.trackpad);
            value.high_resolution = profile.high_resolution.unwrap_or(value.high_resolution);
            value.keys = profile.keys.unwrap_or(value.keys);
        }
        Some(value)
    }

    pub fn binding(&self, app: &str, trigger: Trigger) -> Option<&Action> {
        self.effective(app)?;
        if let Some(profile) = self.profiles.get(app) {
            if let Some(binding) = profile
                .bindings
                .iter()
                .find(|binding| binding.trigger == trigger)
            {
                return Some(&binding.action);
            }
            if !profile.inherit_bindings {
                return None;
            }
        }
        self.bindings
            .iter()
            .find(|binding| binding.trigger == trigger)
            .map(|binding| &binding.action)
    }

    pub fn windows_direction_only(&mut self) {
        self.enabled = true;
        self.direction = Direction::Windows;
        self.reverse_horizontal = false;
        self.reverse_vertical = false;
        self.smooth_horizontal = false;
        self.smooth_vertical = false;
        self.trackpad = false;
        self.high_resolution = false;
    }

    pub fn windows_preset(&mut self) {
        self.enabled = true;
        self.direction = Direction::Windows;
        self.reverse_horizontal = false;
        self.reverse_vertical = false;
        self.smooth_horizontal = true;
        self.smooth_vertical = true;
        self.speed = 1.;
        self.step = 16.;
        self.duration = 3.5;
        self.dead_zone = 0.;
    }
}

impl Effective {
    pub fn signs(self, inverted_by_system: bool) -> (f64, f64) {
        let base = match self.direction {
            Direction::System => false,
            Direction::Windows => inverted_by_system,
            Direction::Natural => !inverted_by_system,
            Direction::Reverse => true,
        };
        let sign = |invert| if base ^ invert { -1. } else { 1. };
        (sign(self.reverse.0), sign(self.reverse.1))
    }
}
