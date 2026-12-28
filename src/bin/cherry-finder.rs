use std::ffi::c_char;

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
                if let Some(home) = std::env::home_dir()
                    && let Some(path) = home.to_str() {
                    let urls = [NSURL::fileURLWithPath(&NSString::from_str(path)),
                        NSURL::fileURLWithPath(&NSString::from_str("/Volumes"))];
                    FIFinderSyncController::defaultController().setDirectoryURLs(Some(&NSSet::from_retained_slice(&urls)));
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
    fn build_menu(&self, kind: FIMenuKind) -> Option<Retained<NSMenu>> {
        let mtm = MainThreadMarker::new()?;
        // This process is launched only as the Finder Sync extension.
        let controller = unsafe { FIFinderSyncController::defaultController() };
        let target = unsafe { controller.targetedURL() }.and_then(|url| url.path())?;
        let menu = NSMenu::new(mtm);
        menu.setAutoenablesItems(false);
        if kind == FIMenuKind::ContextualMenuForItems {
            if let Some(selection) = unsafe { controller.selectedItemURLs() } {
                let paths: Vec<_> = selection
                    .iter()
                    .take(80)
                    .filter_map(|url| url.path().map(|path| path.to_string()))
                    .collect();
                if !paths.is_empty() {
                    self.add(&menu, "复制路径", "copy-path", &paths);
                    self.add(&menu, "选择应用打开…", "open-with", &paths);
                    self.add(&menu, "隐藏所选项目…", "hide", &paths);
                    self.add(&menu, "取消隐藏…", "unhide", &paths);
                    self.add(&menu, "压缩所选项目…", "compress", &paths);
                }
                if let [path] = paths.as_slice() {
                    self.add(&menu, "在终端中打开所在目录…", "terminal", &paths);
                    if std::path::Path::new(path)
                        .extension()
                        .and_then(|extension| extension.to_str())
                        .is_some_and(|extension| {
                            ["zip", "7z", "rar", "tar", "tgz", "gz", "bz2", "xz", "zst"]
                                .iter()
                                .any(|kind| extension.eq_ignore_ascii_case(kind))
                        })
                    {
                        self.add(&menu, "在 Cherry blossom 中查看归档", "archive", &paths);
                    }
                }
            }
        } else {
            self.add(
                &menu,
                "在终端中打开目录…",
                "terminal",
                &[target.to_string()],
            );
            self.add(&menu, "复制目录路径", "copy-path", &[target.to_string()]);
            for (title, action) in [
                ("新建文本", "text"),
                ("新建 Markdown", "markdown"),
                ("新建文件夹", "folder"),
                ("新建 Word 文档", "docx"),
                ("新建 Excel 工作簿", "xlsx"),
                ("新建 PowerPoint 演示文稿", "pptx"),
            ] {
                self.add(&menu, title, action, &[target.to_string()]);
            }
        }
        Some(menu)
    }

    fn add(&self, menu: &NSMenu, title: &str, action: &str, paths: &[String]) {
        let Ok(mut payload) = url::Url::parse(&format!("cherry-tools://{action}")) else {
            return;
        };
        payload
            .query_pairs_mut()
            .extend_pairs(paths.iter().map(|path| ("path", path)));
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
