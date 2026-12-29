use std::collections::HashMap;
use std::ffi::c_void;
use std::net::IpAddr;
use std::sync::{LazyLock, Mutex, OnceLock};

use jni::errors::{Result, ThrowRuntimeExAndDefault};
use jni::objects::{Global, JClass, JObject, JString};
use jni::refs::Reference;
use jni::{EnvUnowned, JValue, JavaVM, jni_mangle, jni_sig, jni_str};
use togata_stream::mobile;

// MobileDns holds the application ConnectivityManager, never the Activity.
static NETWORK: OnceLock<(JavaVM, Global<JObject<'static>>)> = OnceLock::new();

type SetJni = unsafe extern "C" fn(*mut c_void, *mut c_void) -> i32;
type Destroy = unsafe extern "C" fn(*mut c_void);

struct Playback {
    _application: Global<JObject<'static>>,
    destroy: Destroy,
}

static PLAYBACK: OnceLock<Playback> = OnceLock::new();

// Called on the Android main thread, before Dart starts a decoder. Keep the
// application (not the Activity) and both shared libraries alive for the VM.
#[jni_mangle("app.togata.next.MainActivity")]
pub fn init_playback<'local>(
    mut env: EnvUnowned<'local>,
    _: JClass<'local>,
    context: JObject<'local>,
) -> i32 {
    env.with_env(|env| -> Result<i32> {
        if PLAYBACK.get().is_some() {
            return Ok(0);
        }
        let application = env.new_global_ref(context)?;
        let vm = env.get_java_vm()?;
        unsafe {
            let codec = libc::dlopen(c"libavcodec.so".as_ptr(), libc::RTLD_NOW);
            let mpv = libc::dlopen(c"libmpv.so".as_ptr(), libc::RTLD_NOW);
            if codec.is_null() || mpv.is_null() {
                return Ok(-1);
            }
            let set_vm = libc::dlsym(codec, c"av_jni_set_java_vm".as_ptr());
            let set_context = libc::dlsym(codec, c"av_jni_set_android_app_ctx".as_ptr());
            let destroy = libc::dlsym(mpv, c"mpv_terminate_destroy".as_ptr());
            if [set_vm, set_context, destroy].iter().any(|p| p.is_null()) {
                return Ok(-2);
            }
            let register = std::mem::transmute::<*mut c_void, SetJni>(set_vm);
            let attach = std::mem::transmute::<*mut c_void, SetJni>(set_context);
            if register(vm.get_raw().cast(), std::ptr::null_mut()) < 0
                || attach(application.as_raw().cast(), std::ptr::null_mut()) < 0
            {
                return Ok(-3);
            }
            PLAYBACK
                .set(Playback {
                    _application: application,
                    destroy: std::mem::transmute::<*mut c_void, Destroy>(destroy),
                })
                .ok()
                .expect("playback initialized on the main thread");
        }
        Ok(0)
    })
    .resolve::<ThrowRuntimeExAndDefault>()
}

// mpv's Android wid is a JNI global reference. Until a player binds, Java
// owns it. After binding, only the player's destroy callback can free it.
struct Window {
    _surface: Global<JObject<'static>>,
    player: usize,
    detached: bool,
}
static WINDOWS: LazyLock<Mutex<HashMap<i64, Window>>> = LazyLock::new(Default::default);

#[jni_mangle("app.togata.next.MobilePlayer")]
pub fn retain_surface<'local>(
    mut env: EnvUnowned<'local>,
    _: JClass<'local>,
    surface: JObject<'local>,
) -> i64 {
    env.with_env(|env| -> Result<i64> {
        let surface = env.new_global_ref(surface)?;
        let wid = surface.as_raw() as i64;
        WINDOWS.lock().unwrap().insert(
            wid,
            Window {
                _surface: surface,
                player: 0,
                detached: false,
            },
        );
        Ok(wid)
    })
    .resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "C" fn togata_bind_player(wid: i64, player: *mut c_void) -> *mut c_void {
    let mut windows = WINDOWS.lock().unwrap();
    let Some(window) = windows.get_mut(&wid) else {
        return std::ptr::null_mut();
    };
    window.player = player as usize;
    wid as *mut c_void
}

#[unsafe(no_mangle)]
pub extern "C" fn togata_destroy_player(token: *mut c_void) {
    let window = WINDOWS.lock().unwrap().remove(&(token as i64)).unwrap();
    unsafe { (PLAYBACK.get().unwrap().destroy)(window.player as *mut c_void) };
}

#[jni_mangle("app.togata.next.MobilePlayer")]
pub fn release_surface(_: EnvUnowned<'_>, _: JClass<'_>, wid: i64) {
    let mut windows = WINDOWS.lock().unwrap();
    if let Some(window) = windows.get_mut(&wid) {
        if window.player == 0 {
            windows.remove(&wid);
        } else {
            // Detach may occur before mpv_initialize. The playback isolate owns
            // destruction and checks this flag on its next event poll.
            window.detached = true;
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn togata_player_detached(token: *mut c_void) -> bool {
    WINDOWS.lock().unwrap()[&(token as i64)].detached
}

#[jni_mangle("app.togata.next.MainActivity")]
pub fn init_transport<'local>(
    mut env: EnvUnowned<'local>,
    _: JClass<'local>,
    context: JObject<'local>,
    dns: JObject<'local>,
) {
    env.with_env(|env| -> Result<()> {
        rustls_platform_verifier::android::init_with_env(env, context)?;
        let network = (env.get_java_vm()?, env.new_global_ref(dns)?);
        if NETWORK.set(network).is_ok() {
            mobile::set_vpn_route_check(vpn_routes);
            mobile::set_system_proxy_check(system_proxy);
            mobile::set_android_tracker(android_tracker);
        }
        Ok(())
    })
    .resolve::<ThrowRuntimeExAndDefault>();
}

fn android_tracker(url: &str, proxy: &str) -> std::result::Result<Vec<u8>, mobile::TrackerIssue> {
    use jni::objects::JByteArray;
    use mobile::TrackerIssue;

    let (vm, dns) = NETWORK.get().ok_or(TrackerIssue("route"))?;
    let reply = vm.attach_current_thread(|env| -> Result<Vec<u8>> {
        let target = JString::from_str(env, url)?;
        let proxy = JString::from_str(env, proxy)?;
        let result = env.call_method(
            dns,
            jni_str!("trackerRequest"),
            jni_sig!((JString, JString) -> byte[]),
            &[JValue::Object(target.as_ref()), JValue::Object(proxy.as_ref())],
        )?.l()?;
        let bytes = env.cast_local::<JByteArray>(result)?;
        env.convert_byte_array(bytes)
    }).map_err(|_| TrackerIssue("connect"))?;
    match reply.as_slice() {
        [1] => Err(TrackerIssue("route")),
        [2] => Err(TrackerIssue("http")),
        [3] => Err(TrackerIssue("encoding")),
        [4] => Err(TrackerIssue("body")),
        [5] => Err(TrackerIssue("tls")),
        [6] => Err(TrackerIssue("timeout")),
        [_] => Err(TrackerIssue("connect")),
        _ => Ok(reply),
    }
}

fn system_proxy(origin: &str) -> Option<String> {
    let (vm, dns) = NETWORK.get()?;
    vm.attach_current_thread(|env| -> Result<String> {
        let input = JString::from_str(env, origin)?;
        let reply = env.call_method(
            dns,
            jni_str!("systemProxy"),
            jni_sig!((JString) -> JString),
            &[JValue::Object(input.as_ref())],
        )?.l()?;
        env.cast_local::<JString>(reply)?.try_to_string(env)
    }).ok()
}

pub(crate) fn default_gateway() -> Option<std::net::Ipv4Addr> {
    let (vm, dns) = NETWORK.get()?;
    let address = vm.attach_current_thread(|env| -> Result<String> {
        let result = env.call_method(
            dns,
            jni_str!("defaultGateway"),
            jni_sig!(() -> JString),
            &[],
        )?.l()?;
        env.cast_local::<JString>(result)?.try_to_string(env)
    }).ok()?;
    address.parse().ok()
}

fn vpn_routes(address: IpAddr) -> bool {
    let (vm, dns) = NETWORK.get().unwrap();
    let result = vm.attach_current_thread(|env| -> Result<bool> {
        let bytes = match address {
            IpAddr::V4(ip) => env.byte_array_from_slice(&ip.octets())?,
            IpAddr::V6(ip) => env.byte_array_from_slice(&ip.octets())?,
        };
        env.call_method(
            dns,
            jni_str!("vpnRoutes"),
            jni_sig!((byte[]) -> boolean),
            &[JValue::Object(bytes.as_ref())],
        )?
        .z()
    });
    // Synthetic answers require positive proof of a VPN route.
    matches!(result, Ok(true))
}

#[jni_mangle("app.togata.next.MainActivity")]
pub fn network_changed(_: EnvUnowned<'_>, _: JClass<'_>) {
    mobile::network_changed();
    crate::peer_pool::network_changed();
}
