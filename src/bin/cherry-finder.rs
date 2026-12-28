use std::{
    ffi::{CStr, c_char},
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
};

use cherry_blossom::finder_settings::FinderSettings;

use objc2::runtime::NSObject;
use objc2::{
    ClassType, MainThreadMarker, define_class,
    rc::{Allocated, Retained},
    sel,
};
use objc2_app_kit::{NSMenu, NSMenuItem, NSPasteboard, NSPasteboardTypeString, NSWorkspace};
use objc2_finder_sync::{FIFinderSync, FIFinderSyncController, FIMenuKind};
use objc2_foundation::{NSSet, NSString, NSURL};

#[link(name = "Foundation", kind = "framework")]
unsafe extern "C" {
    fn NSExtensionMain(argc: i32, argv: *mut *mut c_char) -> i32;
    fn _NSGetArgc() -> *mut i32;
    fn _NSGetArgv() -> *mut *mut *mut c_char;
}

define_class!(
    #[unsafe(super(FIFinderSync, NSObject))]
    #[name = "CherryFinderBridge"]
    struct FinderBridge;

    impl FinderBridge {
        #[unsafe(method_id(init))]
        fn initialize(this: Allocated<Self>) -> Option<Retained<Self>> {
            // Finder invokes the initializer on this process's main thread.
            unsafe {
                let instance: Option<Retained<Self>> = objc2::msg_send![super(this.set_ivars(())), init];
                if let Some(finder) = instance.as_ref() {
                    finder.watch(&finder.settings());
                }
                instance
            }
        }

        #[unsafe(method(performCherryAction:))]
        fn perform(&self, sender: &NSMenuItem) {
            let Some(payload) = sender.representedObject().and_then(|item| item.downcast::<NSString>().ok()) else { return };
            let Ok(action) = url::Url::parse(&payload.to_string()) else { return };
            if action.host_str() == Some("copy-path") {
                let paths = action.query_pairs().filter_map(|(key, value)| {
                    (key == "path").then_some(value.into_owned())
                }).collect::<Vec<_>>();
                let board = NSPasteboard::generalPasteboard();
                board.clearContents();
                // AppKit supplies this immutable pasteboard type constant.
                board.setString_forType(&NSString::from_str(&paths.join("\n")), unsafe { NSPasteboardTypeString });
            } else if let Some(url) = NSURL::URLWithString(&payload) {
                NSWorkspace::sharedWorkspace().openURL(&url);
            }
        }

        #[unsafe(method_id(menuForMenuKind:))]
        fn menu_for_kind(&self, kind: FIMenuKind) -> Option<Retained<NSMenu>> {
            self.build_menu(kind)
        }
    }
);

impl FinderBridge {
    fn account_home() -> Option<PathBuf> {
        // Finder extensions see a sandbox home, so use the real account directory.
        let mut called = std::ptr::null_mut();
        let mut account: libc::passwd = unsafe { std::mem::zeroed() };
        let mut buffer = [0_u8; 16_384];
        let status = unsafe {
            libc::getpwuid_r(
                libc::getuid(),
                &mut account,
                buffer.as_mut_ptr().cast(),
                buffer.len(),
                &mut called,
            )
        };
        if status != 0 || called.is_null() || account.pw_dir.is_null() {
            return None;
        }
        let path = unsafe { CStr::from_ptr(account.pw_dir) }.to_bytes();
        Some(PathBuf::from(std::ffi::OsStr::from_bytes(path)))
    }

    fn settings(&self) -> FinderSettings {
        Self::account_home()
            .and_then(|home| FinderSettings::read(&FinderSettings::user_directory(&home)).ok())
            .unwrap_or_default()
    }

    fn watch(&self, settings: &FinderSettings) {
        let paths = if settings.monitored_paths.is_empty() {
            Self::account_home()
                .into_iter()
                .chain([PathBuf::from("/Volumes")])
                .collect::<Vec<_>>()
        } else {
            settings.monitored_paths.clone()
        };
        let urls = paths
            .iter()
            .filter_map(|path| path.to_str())
            .map(|path| NSURL::fileURLWithPath(&NSString::from_str(path)))
            .collect::<Vec<_>>();
        unsafe {
            FIFinderSyncController::defaultController()
                .setDirectoryURLs(Some(&NSSet::from_retained_slice(&urls)))
        };
    }

    fn build_menu(&self, kind: FIMenuKind) -> Option<Retained<NSMenu>> {
        let mtm = MainThreadMarker::new()?;
        let settings = self.settings();
        self.watch(&settings);
        if !settings.enabled {
            return None;
        }
        let controller = unsafe { FIFinderSyncController::defaultController() };
        let target = unsafe { controller.targetedURL() }.and_then(|url| url.path())?;
        let menu = NSMenu::new(mtm);
        menu.setAutoenablesItems(false);
        let paths = if kind == FIMenuKind::ContextualMenuForItems {
            let selection = unsafe { controller.selectedItemURLs() }?;
            if selection.len() > 80 {
                return None;
            }
            selection
                .iter()
                .filter_map(|url| url.path().map(|path| path.to_string()))
                .collect::<Vec<_>>()
        } else {
            Vec::new()
        };
        let directory = [target.to_string()];
        let context = if paths.is_empty() {
            directory.as_slice()
        } else {
            paths.as_slice()
        };
        if settings.enabled_action("copy-path") {
            self.add(&menu, "复制路径", "copy-path", context, None);
        }
        if paths.is_empty() {
            if settings.file_types.is_empty() {
                for (title, action) in [
                    ("新建文本", "text"),
                    ("新建 Markdown", "markdown"),
                    ("新建 Word 文档", "docx"),
                    ("新建 Excel 工作簿", "xlsx"),
                    ("新建 PowerPoint 演示文稿", "pptx"),
                ] {
                    self.add(&menu, title, action, context, None);
                }
            }
            self.add(&menu, "新建文件夹", "folder", context, None);
        } else {
            for (title, action) in [
                ("隐藏所选项目…", "hide"),
                ("取消隐藏…", "unhide"),
                ("永久删除…", "delete-direct"),
            ] {
                if settings.enabled_action(action) {
                    self.add(&menu, title, action, context, None);
                }
            }
            if settings.enabled_action("archive-compress") {
                self.add(&menu, "压缩所选项目…", "compress", context, None);
            }
            if settings.enabled_action("archive-extract")
                && let [path] = paths.as_slice()
                && Path::new(path)
                    .extension()
                    .and_then(|ext| ext.to_str())
                    .is_some_and(|ext| {
                        [
                            "zip", "7z", "rar", "tar", "tgz", "gz", "bz2", "xz", "zst", "001",
                        ]
                        .iter()
                        .any(|kind| ext.eq_ignore_ascii_case(kind))
                    })
            {
                self.add(&menu, "查看与解压归档…", "archive", context, None);
            }
        }
        if settings.applications.is_empty() {
            self.add(&menu, "在终端中打开所在目录…", "terminal", context, None);
        }
        self.shortcuts(
            &menu,
            &settings,
            &settings.menu,
            paths.is_empty(),
            context,
            mtm,
        );
        (menu.numberOfItems() > 0).then_some(menu)
    }

    fn shortcuts(
        &self,
        menu: &NSMenu,
        settings: &FinderSettings,
        nodes: &[cherry_blossom::finder_settings::MenuNode],
        folder: bool,
        paths: &[String],
        mtm: MainThreadMarker,
    ) {
        if nodes.is_empty() {
            if folder {
                for entry in &settings.file_types {
                    self.add(
                        menu,
                        &format!("新建 {}", entry.name),
                        "custom-file",
                        paths,
                        Some(&entry.id),
                    );
                }
            }
            for entry in &settings.applications {
                self.add(
                    menu,
                    &format!("用 {} 打开…", entry.name),
                    "custom-app",
                    paths,
                    Some(&entry.id),
                );
            }
            if !settings.directories.is_empty() {
                let submenu = NSMenu::new(mtm);
                for entry in &settings.directories {
                    self.add(
                        &submenu,
                        &entry.name,
                        "custom-directory",
                        paths,
                        Some(&entry.id),
                    );
                }
                self.submenu(menu, "前往文件夹", &submenu);
            }
            return;
        }
        for node in nodes {
            if let Some(children) = node
                .children
                .as_ref()
                .filter(|children| !children.is_empty())
            {
                let submenu = NSMenu::new(mtm);
                submenu.setAutoenablesItems(false);
                self.shortcuts(&submenu, settings, children, folder, paths, mtm);
                if submenu.numberOfItems() > 0 {
                    self.submenu(menu, node.title.as_deref().unwrap_or("快捷项"), &submenu);
                }
            } else if node.r#type == "separator" && menu.numberOfItems() > 0 {
                menu.addItem(&NSMenuItem::separatorItem(mtm));
            } else if let Some(id) = node.id.as_deref() {
                if folder && let Some(entry) = settings.file_types.iter().find(|item| item.id == id)
                {
                    self.add(
                        menu,
                        node.title.as_deref().unwrap_or(&entry.name),
                        "custom-file",
                        paths,
                        Some(id),
                    );
                }
                if let Some(entry) = settings.applications.iter().find(|item| item.id == id) {
                    self.add(
                        menu,
                        node.title.as_deref().unwrap_or(&entry.name),
                        "custom-app",
                        paths,
                        Some(id),
                    );
                }
                if let Some(entry) = settings.directories.iter().find(|item| item.id == id) {
                    self.add(
                        menu,
                        node.title.as_deref().unwrap_or(&entry.name),
                        "custom-directory",
                        paths,
                        Some(id),
                    );
                }
            }
        }
        // Older configurations could omit one of the category lists from the menu tree.
        // Keep the configured shortcuts reachable by their category.
        if nodes.iter().all(|node| node.children.is_none()) {
            let is_in_menu = |id: &str| nodes.iter().any(|node| node.id.as_deref() == Some(id));
            if folder {
                for entry in settings
                    .file_types
                    .iter()
                    .filter(|item| !is_in_menu(&item.id))
                {
                    self.add(
                        menu,
                        &format!("新建 {}", entry.name),
                        "custom-file",
                        paths,
                        Some(&entry.id),
                    );
                }
            }
            for entry in settings
                .applications
                .iter()
                .filter(|item| !is_in_menu(&item.id))
            {
                self.add(
                    menu,
                    &format!("用 {} 打开…", entry.name),
                    "custom-app",
                    paths,
                    Some(&entry.id),
                );
            }
            for entry in settings
                .directories
                .iter()
                .filter(|item| !is_in_menu(&item.id))
            {
                self.add(
                    menu,
                    &format!("前往 {}", entry.name),
                    "custom-directory",
                    paths,
                    Some(&entry.id),
                );
            }
        }
    }

    fn submenu(&self, menu: &NSMenu, title: &str, submenu: &NSMenu) {
        unsafe {
            let item = menu.addItemWithTitle_action_keyEquivalent(
                &NSString::from_str(title),
                None,
                &NSString::from_str(""),
            );
            item.setSubmenu(Some(submenu));
        }
    }

    fn add(&self, menu: &NSMenu, title: &str, action: &str, paths: &[String], id: Option<&str>) {
        let Ok(mut payload) = url::Url::parse(&format!("cherry-tools://{action}")) else {
            return;
        };
        payload
            .query_pairs_mut()
            .extend_pairs(paths.iter().map(|path| ("path", path)));
        if let Some(id) = id {
            payload.query_pairs_mut().append_pair("id", id);
        }
        // Menu items retain the action URL and Finder owns the receiver.
        unsafe {
            let item = menu.addItemWithTitle_action_keyEquivalent(
                &NSString::from_str(title),
                Some(sel!(performCherryAction:)),
                &NSString::from_str(""),
            );
            item.setTarget(Some(self));
            item.setRepresentedObject(Some(&NSString::from_str(payload.as_str())));
        }
    }
}

fn main() {
    FinderBridge::class();
    // NSGetArgc and NSGetArgv return the original process arguments required by
    // Foundation's extension entry point.
    let status = unsafe { NSExtensionMain(*_NSGetArgc(), *_NSGetArgv()) };
    std::process::exit(status);
}
