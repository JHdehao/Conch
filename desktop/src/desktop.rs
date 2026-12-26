//! Linux 原生桌面通知（rune-notify）+ 系统托盘常驻（rune::tray）。

use std::sync::Arc;

use rune::AppHandle;
use rune::tray::{Tray, TrayEvent, TrayIcon, TrayItem, TraySpec};
use rune_notify::{Identity, Notification, Urgency};

use crate::State;

#[derive(Clone)]
pub struct DesktopBridge {
    tray: Option<Arc<Tray>>,
}

impl DesktopBridge {
    pub fn has_tray(&self) -> bool {
        self.tray.is_some()
    }

    pub fn notify_turn_finished(&self, title: &str, ok: bool) {
        let summary = if ok {
            format!("Conch · {title} 已完成")
        } else {
            format!("Conch · {title} 执行异常")
        };
        let notif = Notification::new(format!("conch-done-{title}"), summary)
            .body("点击回到 Conch 查看结果")
            .urgency(if ok { Urgency::Normal } else { Urgency::TimeSensitive });
        let _ = rune_notify::post(&notif);
    }

    pub fn notify_decision(&self, conv_title: &str, req_title: &str) {
        let notif = Notification::new(
            format!("conch-decision-{conv_title}"),
            format!("Conch · {conv_title} 等你回答"),
        )
        .body(req_title)
        .urgency(Urgency::TimeSensitive)
        .sound(true);
        let _ = rune_notify::post(&notif);
    }
}

pub fn init(handle: AppHandle<State>) -> DesktopBridge {
    let id = Identity::new("conch-rune", "Conch").icon_name("utilities-terminal");
    let _ = rune_notify::register(&id);
    rune_notify::prepare();

    let click_handle = handle.clone();
    rune_notify::on_click(move |click| {
        if let Some(tok) = click.activation_token() {
            click_handle.activate(tok);
        } else {
            click_handle.open();
        }
    });

    let menu = vec![
        TrayItem::action("show", "打开 Conch"),
        TrayItem::Separator,
        TrayItem::action("quit", "退出 Conch"),
    ];
    let spec = TraySpec::new("conch-rune", "Conch", build_conch_icon(24, [0x22, 0xD3, 0xEE]))
        .tooltip("Conch — 多机 AI 编程工作台")
        .menu(menu);

    let tray_handle = handle;
    let tray = Tray::new(spec, move |event| match event {
        TrayEvent::Activate { token } => {
            if let Some(tok) = token {
                tray_handle.activate(tok);
            } else {
                tray_handle.open();
            }
        }
        TrayEvent::Menu(id) => match id.as_str() {
            "show" => tray_handle.open(),
            "quit" => {
                tray_handle.update(|s, tx| {
                    s.force_quit = true;
                    tx.instant();
                });
                tray_handle.quit();
            }
            _ => {}
        },
        _ => {}
    })
    .ok()
    .map(Arc::new);

    DesktopBridge { tray }
}

pub fn build_conch_icon(size: u32, rgb: [u8; 3]) -> TrayIcon {
    let mut rgba = vec![0u8; (size * size * 4) as usize];
    let c = (size as f32 - 1.0) * 0.5;
    let r_outer = size as f32 * 0.42;
    let r_inner = size as f32 * 0.22;
    for y in 0..size {
        for x in 0..size {
            let dx = x as f32 - c;
            let dy = y as f32 - c;
            let dist = (dx * dx + dy * dy).sqrt();
            let alpha = if dist <= r_inner {
                255
            } else if dist <= r_outer {
                ((1.0 - (dist - r_inner) / (r_outer - r_inner)) * 180.0).clamp(0.0, 255.0) as u8
            } else {
                0
            };
            let idx = ((y * size + x) * 4) as usize;
            rgba[idx] = rgb[0];
            rgba[idx + 1] = rgb[1];
            rgba[idx + 2] = rgb[2];
            rgba[idx + 3] = alpha;
        }
    }
    TrayIcon::rgba(size, size, rgba)
}
