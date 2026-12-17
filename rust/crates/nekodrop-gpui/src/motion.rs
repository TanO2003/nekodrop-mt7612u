// SPDX-License-Identifier: GPL-2.0-only
use serde_json::Value;
use std::{collections::HashMap, time::Instant};

pub fn enabled() -> bool {
    #[cfg(windows)]
    {
        #[link(name = "user32")]
        unsafe extern "system" {
            fn SystemParametersInfoW(action: u32, param: u32, out: *mut i32, flags: u32) -> i32;
        }
        let mut yes = 1;
        // SPI_GETCLIENTAREAANIMATION reads a BOOL, no system setting is changed.
        unsafe {
            SystemParametersInfoW(0x1042, 0, &mut yes, 0);
        }
        yes != 0
    }
    #[cfg(not(windows))]
    {
        true
    }
}
pub fn ease(u: f32) -> f32 {
    super::placement::fluent(u, true)
}
pub fn breathe(t: f32) -> f32 {
    1.02 - 0.08 * (std::f32::consts::TAU * t / 2.4).cos()
}
#[derive(Clone)]
struct Track {
    since: Instant,
    from: f32,
    to: f32,
}
impl Track {
    fn at(&self, now: Instant) -> f32 {
        self.from
            + (self.to - self.from) * (now.duration_since(self.since).as_secs_f32() / 0.25).min(1.)
    }
    fn aim(&mut self, to: f32, now: Instant) {
        if self.to != to {
            self.from = if to < self.to { to } else { self.at(now) };
            self.to = to;
            self.since = now
        }
    }
}
#[derive(Clone)]
pub struct Peer {
    pub completed: Instant,
    done: bool,
    position_start: Instant,
    from: (f32, f32),
    to: (f32, f32),
    pub born: Instant,
    pub offer: Instant,
    id: String,
    hover: Track,
    rx: Track,
    tx: Track,
}
pub fn pop(t: f32) -> f32 {
    if t < 0.16 {
        ease(t / 0.16)
    } else {
        1. - ease((t - 0.16) / 0.26)
    }
}
impl Peer {
    pub fn hover(&mut self, on: bool) {
        let now = Instant::now();
        let to = if on { 1. } else { 0. };
        if self.hover.to != to {
            self.hover = Track {
                since: now,
                from: self.hover_at(now),
                to,
            };
        }
    }
    fn hover_at(&self, now: Instant) -> f32 {
        let h = &self.hover;
        h.from + (h.to - h.from) * (now.duration_since(h.since).as_secs_f32() / 0.15).min(1.)
    }
    pub fn highlight(&self, still: bool) -> f32 {
        if still {
            self.hover.to
        } else {
            self.hover_at(Instant::now())
        }
    }
    pub fn grow(&self, still: bool) -> f32 {
        if still {
            1.
        } else {
            1. + 0.045 * self.highlight(false)
        }
    }
    pub fn moving(&self) -> bool {
        (self.from != self.to && self.position_start.elapsed().as_secs_f32() < 0.22)
            || self.born.elapsed().as_secs_f32() < 0.2
            || (!self.id.is_empty() && self.offer.elapsed().as_secs_f32() < 0.22)
            || self.rx.since.elapsed().as_secs_f32() < 0.25
            || self.tx.since.elapsed().as_secs_f32() < 0.25
            || self.hover.since.elapsed().as_secs_f32() < 0.15
            || (self.done && self.completed.elapsed().as_secs_f32() < 0.78)
    }

    pub fn position(&self, r: f32, still: bool) -> (f32, f32) {
        let p = if still {
            1.
        } else {
            ease(self.position_start.elapsed().as_secs_f32() / 0.22)
        };
        (
            r * (self.from.0 + (self.to.0 - self.from.0) * p),
            r * (self.from.1 + (self.to.1 - self.from.1) * p),
        )
    }

    pub fn value(&self, rx: bool, still: bool) -> f32 {
        let track = if rx { &self.rx } else { &self.tx };
        if still {
            track.to
        } else {
            track.at(Instant::now())
        }
    }
}
pub type Tracks = HashMap<String, Peer>;
pub fn sync(tracks: &mut Tracks, devices: &[Value]) {
    let now = Instant::now();
    tracks.retain(|id, _| devices.iter().any(|v| v["id"] == id.as_str()));
    for (i, v) in devices.iter().enumerate() {
        let target = crate::radar::node(i, devices.len(), 1.);
        let new = || Track {
            since: now,
            from: 0.,
            to: 0.,
        };
        let p = tracks
            .entry(v["id"].as_str().unwrap_or("").into())
            .or_insert_with(|| Peer {
                born: now,
                completed: now,
                done: false,
                position_start: now,
                from: target,
                to: target,
                offer: now,
                id: String::new(),
                hover: new(),
                rx: new(),
                tx: new(),
            });
        if target != p.to {
            p.from = p.position(1., false);
            p.to = target;
            p.position_start = now
        }
        let done = v["state"] == "sent";
        if done && !p.done {
            p.completed = now
        }
        p.done = done;
        let req = v["ask"]["id"].as_str().unwrap_or("");
        if p.id != req {
            p.offer = now;
            p.id = req.into();
            p.rx = new()
        }
        let progress = |v: &Value| v.as_f64().unwrap_or(0.).clamp(0., 1.) as f32;
        p.rx.aim(progress(&v["ask"]["progress"]), now);
        p.tx.aim(progress(&v["progress"]), now);
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn monotone_retarget() {
        let t = Instant::now();
        let mut a = Track {
            since: t,
            from: 0.,
            to: 0.4,
        };
        let next = t + std::time::Duration::from_millis(80);
        let before = a.at(next);
        a.aim(0.9, next);
        assert_eq!(before, a.at(next));
        assert!(before > 0.12 && before < 0.4);
        for n in 1..500 {
            let v = a.at(next + std::time::Duration::from_millis(n));
            assert!(v >= before && v <= 0.9);
        }
        a.aim(0., next);
        assert_eq!(a.at(next), 0.);
    }
}

// A scene owns its clocks. Changes to a transfer must not restart the radar.
#[derive(Clone, Default)]
pub struct Scene {
    pub deadline: Option<Instant>,
    mode: Option<usize>,
    switched: Option<Instant>,
    listening: Option<Instant>,
    pub tick_pending: bool,
}
impl Scene {
    pub fn sample(
        &mut self,
        now: Instant,
        mode: usize,
        ready: bool,
        still: bool,
    ) -> (f32, Option<f32>) {
        if self.mode.replace(mode).is_some_and(|m| m != mode) {
            self.switched = Some(now)
        }
        if still {
            self.switched = None;
        }
        let age = |t| now.duration_since(t).as_secs_f32();
        let fade = self.switched.map_or(1., |t| ease(age(t) / 0.22));
        if !ready || still || mode != 0 {
            self.listening = None;
        } else {
            self.listening.get_or_insert(now);
        }
        (fade, self.listening.map(age))
    }
}
pub fn breath(t: f32) -> f32 {
    (1. - (std::f32::consts::TAU * t / 3.6).cos()) * 0.5
}
pub fn wash_radius(t: f32) -> f32 {
    28. + 10. * breath(t)
}
// A single pulse travels along the existing guides. No extra circles.
pub fn ripple(t: f32, fraction: f32) -> f32 {
    breath(t - 0.45 - fraction * 0.9).powi(2)
}
pub fn peer_pop(t: f32) -> f32 {
    1. + 0.1
        * if t < 0.14 {
            ease(t / 0.14)
        } else {
            1. - ease((t - 0.14) / 0.32)
        }
}
#[cfg(test)]
mod timing {
    use super::*;
    #[test]
    fn wpf_keyframes() {
        for t in [0., 1.3, 4.2, 7.1, 24.8] {
            let a = ripple(t, 0.);
            assert!((0.0..=1.).contains(&a));
            assert!((ripple(t + 3.6, 0.) - a).abs() < 1e-5);
        }
        assert!(ripple(2.25, 0.) > ripple(2.25, 1.));
        assert!(ripple(3.15, 0.) < ripple(3.15, 1.));
        for cycle in [0., 3.6, 7.2, 36.] {
            assert!((wash_radius(cycle) - 28.).abs() < 0.001);
            assert!((wash_radius(cycle + 1.8) - 38.).abs() < 0.001);
        }
        assert_eq!([breath(0.), breath(1.8), breath(3.6)], [0., 1., 0.]);
        assert_eq!(
            [peer_pop(0.), peer_pop(0.14), peer_pop(0.46)],
            [1., 1.1, 1.]
        );
        assert_eq!([pop(0.), pop(0.16), pop(0.42)], [0., 1., 0.]);
    }
    #[test]
    fn foreground_radar_loops_and_paused_session_restarts() {
        let mut scene = Scene::default();
        let start = Instant::now();
        assert_eq!(scene.sample(start, 0, true, false).1, Some(0.));
        let later = start + std::time::Duration::from_secs(5);
        assert_eq!(scene.sample(later, 0, true, false).1, Some(5.));
        assert_eq!(scene.sample(later, 0, false, false).1, None);
        assert_eq!(scene.sample(later, 0, true, false).1, Some(0.));
        assert_eq!(scene.sample(later, 0, true, true).1, None);
    }
    #[test]
    fn interrupted_scene() {
        let mut scene = Scene::default();
        let t = Instant::now();
        let mut at = |ms, mode, on, still| {
            scene.sample(t + std::time::Duration::from_millis(ms), mode, on, still)
        };
        assert_eq!(at(0, 0, true, false), (1., Some(0.)));
        assert_eq!(at(700, 0, true, false), (1., Some(0.7)));
        assert_eq!(at(710, 1, true, false), (0., None));
        assert_eq!(at(740, 0, true, false), (0., Some(0.)));
        assert_eq!(at(960, 0, true, false), (1., Some(0.22)));
        assert_eq!(at(970, 0, false, false), (1., None));
        assert_eq!(at(990, 0, true, true), (1., None));
        assert_eq!(at(1000, 0, true, false), (1., Some(0.)));
    }
}

// SmoothScroll.cs: target accumulates wheel notches, not intermediate frames.
use super::Ui;
use gpui::{Context, ScrollDelta, ScrollHandle, ScrollWheelEvent, Window, point, px};
#[derive(Clone, Default)]
pub struct Glide {
    target: Option<f32>,
    last: Option<Instant>,
}
fn travel(from: f32, to: f32, dt: f32) -> f32 {
    if (to - from).abs() < 0.5 {
        to
    } else {
        from + (to - from) * (1. - (-dt.clamp(0., 0.1) / 0.07).exp())
    }
}
fn lines() -> f32 {
    #[cfg(windows)]
    {
        #[link(name = "user32")]
        unsafe extern "system" {
            fn SystemParametersInfoW(action: u32, param: u32, out: *mut i32, flags: u32) -> i32;
        }
        let mut n = 3;
        unsafe {
            SystemParametersInfoW(0x0068, 0, &mut n, 0);
        }
        (n as u32).max(1) as f32
    }
    #[cfg(not(windows))]
    {
        3.
    }
}
impl Glide {
    fn steer(
        &mut self,
        h: &ScrollHandle,
        event: &ScrollWheelEvent,
        still: bool,
        cx: &mut Context<Ui>,
    ) {
        let max = f32::from(h.max_offset().height).max(0.);
        let delta = match event.delta {
            ScrollDelta::Pixels(p) => f32::from(p.y),
            ScrollDelta::Lines(p) => p.y / lines() * 40.,
        };
        if max == 0. || delta == 0. {
            return;
        }
        cx.stop_propagation();
        let from = self.target.unwrap_or_else(|| -f32::from(h.offset().y));
        let target = (from - delta).clamp(0., max);
        if still {
            *self = Self::default();
            h.set_offset(point(px(0.), px(-target)));
        } else {
            self.target = Some(target);
        }
        cx.notify();
    }
    pub fn tick(&mut self, h: &ScrollHandle, w: &Window) {
        let Some(to) = self.target else { return };
        let now = Instant::now();
        let dt = self
            .last
            .replace(now)
            .map_or(1. / 60., |last| now.duration_since(last).as_secs_f32());
        let to = to.min(f32::from(h.max_offset().height).max(0.));
        let next = travel(-f32::from(h.offset().y), to, dt);
        h.set_offset(point(px(0.), px(-next)));
        if next == to {
            *self = Self::default()
        } else {
            self.target = Some(to);
            w.request_animation_frame();
        }
    }
}
impl Ui {
    pub fn wheel(&mut self, e: &ScrollWheelEvent, _: &mut Window, cx: &mut Context<Self>) {
        self.glide.steer(&self.scroll, e, self.still, cx);
    }
    pub fn wheel_peer(&mut self, e: &ScrollWheelEvent, _: &mut Window, cx: &mut Context<Self>) {
        self.peer_glide.steer(&self.peers, e, self.still, cx);
    }
}
#[test]
fn glide_refresh_rate_and_reversal() {
    let at = |hz: i32| (0..hz / 10).fold(0., |x, _| travel(x, 120., 1. / hz as f32));
    assert!((at(60) - at(120)).abs() < 0.001);
    assert!((at(60) - travel(0., 120., 1.)).abs() < 0.001);
    let back = travel(at(60), 0., 1. / 60.);
    assert!(back > 0. && back < at(60));
    assert_eq!(travel(0.49, 0., 0.01), 0.);
}

/// Retarget the indicator from its current position on a second click.
/// Snapshots and reduced-motion windows need no frame callbacks.
#[derive(Clone, Copy)]
struct Slide {
    duration: f32,
    from: f32,
    to: f32,
    start: Instant,
}
impl Slide {
    fn at(self, now: Instant) -> f32 {
        let t = now.duration_since(self.start).as_secs_f32() / self.duration;
        if t >= 1. {
            self.to
        } else {
            self.from + (self.to - self.from) * super::placement::bezier(t, (0.24, 0.64, 0.25, 1.))
        }
    }
    fn sample(&mut self, now: Instant, to: f32, still: bool) -> f32 {
        if still {
            self.from = to;
            self.to = to;
            return to;
        }
        if self.to != to {
            self.from = self.at(now);
            self.to = to;
            self.start = now;
        }
        self.at(now)
    }
}
pub fn slide(
    w: &mut Window,
    cx: &mut gpui::App,
    key: impl Into<gpui::ElementId>,
    to: f32,
    still: bool,
) -> f32 {
    glide_to(w, cx, key, to, still, 0.18)
}
pub fn glide_to(
    w: &mut Window,
    cx: &mut gpui::App,
    key: impl Into<gpui::ElementId>,
    to: f32,
    still: bool,
    duration: f32,
) -> f32 {
    let now = Instant::now();
    let state = w.use_keyed_state(key, cx, |_, _| {
        std::cell::Cell::new(Slide {
            duration,
            from: to,
            to,
            start: now,
        })
    });
    let state = state.read(cx);
    let mut slide = state.get();
    let pos = slide.sample(now, to, still);
    state.set(slide);
    if pos != to {
        w.request_animation_frame()
    }
    pos
}
#[test]
fn indicator_retarget_and_reduced_motion() {
    let now = Instant::now();
    let ms = |n| now + std::time::Duration::from_millis(n);
    let mut s = Slide {
        duration: 0.18,
        from: 0.,
        to: 0.,
        start: now,
    };
    assert_eq!(s.sample(now, 112., false), 0.);
    let mid = s.at(ms(65));
    assert!(mid > 0. && mid < 112.);
    assert_eq!(s.sample(ms(65), 56., false), mid);
    assert_eq!(s.sample(ms(245), 56., false), 56.);
    assert_eq!(s.sample(ms(250), 0., true), 0.);
    assert_eq!(s.at(ms(260)), 0.);
}

/// This smoke test only renders the in-memory demo: no radio, files or shell
/// registration. Run separately, because GPUI owns the Windows message loop.
#[test]
#[ignore = "requires a Windows desktop"]
fn native_idle_and_feedback() {
    use gpui::Application;
    use std::time::Duration;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        PostMessageW, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE,
    };
    Application::new().run(|cx| {
        let mut ui = Ui::new(&["qa".into(), "--demo".into()]);
        ui.still = false;
        ui.open(crate::Main, cx);
        let handle = cx
            .windows()
            .into_iter()
            .find(|h| h.downcast::<Ui>().is_some())
            .unwrap();
        let window = handle.downcast::<Ui>().unwrap();
        cx.activate(true);
        cx.spawn(async move |cx| {
            let timer = cx.background_executor().clone();
            timer.timer(Duration::from_millis(5100)).await;
            let count = window.read_with(cx, |s, _| s.render_count).unwrap();
            timer.timer(Duration::from_millis(550)).await;
            let active = window.read_with(cx, |s, _| s.render_count).unwrap();
            println!("42% transfer renders: {} in 550ms", active - count);
            assert!(active - count >= 3);
            window.update(cx, |s, _, cx| {
                s.state.devices[1]["busy"] = false.into();
                s.offline = true; // neither listening nor transferring
                cx.notify();
            }).unwrap();
            timer.timer(Duration::from_millis(350)).await;
            let count = window.read_with(cx, |s, _| s.render_count).unwrap();
            timer.timer(Duration::from_millis(550)).await;
            let idle = window.read_with(cx, |s, _| s.render_count).unwrap();
            println!("idle renders: {} in 550ms", idle - count);
            assert!(idle - count <= 2);
            let (hwnd, dpi) = handle
                .update(cx, |_, w, _| {
                    (crate::placement::handle(w), w.scale_factor())
                })
                .unwrap();
            let send = |msg, button, x: f32, y: f32| {
                let pos = (x * dpi).round() as isize | (((y * dpi).round() as isize) << 16);
                assert_ne!(unsafe { PostMessageW(hwnd as _, msg, button, pos) }, 0);
            };
            send(WM_MOUSEMOVE, 0, 368., 351.);
            timer.timer(Duration::from_millis(350)).await;
            let hover = window
                .read_with(cx, |s, _| s.tracks["mac"].highlight(false))
                .unwrap();
            println!("hover: {hover}");
            assert_eq!(hover, 1.);
            // The demo test source supplies the same GPUI payload type as a
            // file drag, without sending any paths to another application.
            send(WM_MOUSEMOVE, 0, 78., 120.);
            send(WM_LBUTTONDOWN, 1, 78., 120.);
            timer.timer(Duration::from_millis(150)).await;
            send(WM_MOUSEMOVE, 1, 92., 126.);
            timer.timer(Duration::from_millis(150)).await;
            send(WM_MOUSEMOVE, 1, 176., 460.);
            timer.timer(Duration::from_millis(200)).await;
            assert!(handle.update(cx, |_, _, cx| cx.has_active_drag()).unwrap());
            println!("drag entered");
            timer.timer(Duration::from_millis(1800)).await;
            send(WM_LBUTTONUP, 0, 176., 460.);
            timer.timer(Duration::from_millis(200)).await;
            assert!(!handle.update(cx, |_, _, cx| cx.has_active_drag()).unwrap());
            println!("drag cleared");
            timer.timer(Duration::from_millis(400)).await;
            cx.update(|cx| cx.quit()).unwrap();
        })
        .detach();
    });
}
