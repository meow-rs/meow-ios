//! Embedded meow-rs engine. Owns the REST API task plus the local mixed and
//! DNS listeners that `tun2socks` dials through loopback.
//!
//! DNS is delegated end-to-end to meow's resolver. The pinned `dns:` block from
//! `meow_patch_config` puts the resolver in fake-IP mode with the FFI's chosen
//! CIDR (`28.0.0.0/8`) and a local DNS listen socket. The tun2socks UDP/53
//! path sends non-blocked DNS queries to that listener, so synthesis and
//! fake-IP reverse mapping stay owned by meow-dns.
//!
//! Lifecycle: `start(config_path)` spawns the REST API on the meow-engine
//! tokio runtime and keeps its `JoinHandle` in `EngineState`. `stop()` aborts
//! that task and *blocks* on it before returning — dropping the future drops the
//! `TcpListener` and releases the port synchronously, so a fast
//! `start → stop → start` cycle doesn't race the previous bind
//! (`EADDRINUSE`).
use anyhow::{Context, Result};
use dashmap::DashMap;
use meow_api::log_stream::{LogBroadcastLayer, LogMessage};
use meow_api::ApiServer;
use meow_common::TunnelMode;
use meow_config::proxy_provider::ProxyProvider;
use meow_config::proxy_provider_refresh::ProxyProviderRefreshSupervisor;
use meow_config::raw::RawConfig;
use meow_config::rule_provider::RuleProvider;
use meow_config::rule_provider_refresh::RefreshSupervisor;
use meow_config::{load_config_from_str, Config, RebuildResult};
use meow_dns::DnsServer;
use meow_listener::{MixedListener, SnifferRuntime};
use meow_proxy::dialer::ProxyRegistry;
use meow_tunnel::{Statistics, Tunnel};
use parking_lot::{Mutex, RwLock};
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Once, OnceLock};
use tokio::sync::broadcast;
use tokio::task::JoinHandle;
use tracing::{error, info};
use tracing_subscriber::filter::LevelFilter;
use tracing_subscriber::prelude::*;

use crate::logging::LogForwardLayer;

fn loopback_addr(port: u16) -> SocketAddr {
    SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port)
}

fn bind_socket_addr(listen: &str, port: u16) -> Result<SocketAddr> {
    let ip: IpAddr = listen
        .parse()
        .map_err(|e| anyhow::anyhow!("invalid bind address '{listen}': {e}"))?;
    Ok(SocketAddr::new(ip, port))
}

struct EngineState {
    stats: Arc<Statistics>,
    live: LiveConfig,
    mixed_dial_addr: Option<SocketAddr>,
    dns_dial_addr: Option<SocketAddr>,
    api_task: Option<JoinHandle<()>>,
    listener_tasks: Vec<JoinHandle<()>>,
}

/// The running config a hot reload commits into. Every `Arc` here is shared
/// with the REST `ApiServer`, so `reload` and a REST mutation update the same
/// registries — what `GET /configs` and `GET /providers/*` report is what
/// routes. The refresh supervisors' loops hold the registry `Arc`s they were
/// spawned with, so a commit swaps the registries' *contents*, never the
/// `Arc`s themselves.
#[derive(Clone)]
struct LiveConfig {
    tunnel: Tunnel,
    raw_config: Arc<RwLock<RawConfig>>,
    disk_baseline: Arc<meow_config::DiskConfigBaseline>,
    lan_acl_slot: meow_common::LanAclSlot,
    proxy_providers: Arc<DashMap<String, Arc<ProxyProvider>>>,
    rule_providers: Arc<RwLock<HashMap<String, Arc<RuleProvider>>>>,
    rule_provider_refresh: Arc<RefreshSupervisor>,
    proxy_provider_refresh: Arc<ProxyProviderRefreshSupervisor>,
    /// Process-lifetime registry provider nodes resolve `dialer-proxy`
    /// against (meow-rs #489). Installed into the tunnel once at start; a
    /// reload must rebuild against this same handle, because the tunnel only
    /// ever republishes the route map into the one it was given.
    provider_dialer_registry: ProxyRegistry,
}

fn slot() -> &'static Mutex<Option<EngineState>> {
    static S: OnceLock<Mutex<Option<EngineState>>> = OnceLock::new();
    S.get_or_init(|| Mutex::new(None))
}

/// Normalize the effective YAML before parsing: iOS owns exactly one
/// mixed listener (`mixed-port`) and exactly one DNS listener (`dns.listen`).
/// Drop other listener shorthands / explicit listener arrays so subscriptions
/// cannot create duplicate ports or unexpected inbound sockets. Also inject
/// the iOS default `tcp-connect-timeout` (bounded DIRECT dial) when the
/// config doesn't set one — see the inline comment for rationale.
///
/// Edit the YAML tree so ignored listeners are removed before validation
/// and unrelated profile keys survive the round trip.
fn prepare_ios_config(yaml: &str) -> Result<String> {
    let mut doc: serde_yaml::Value = serde_yaml::from_str(yaml).context("parsing config YAML")?;
    if let serde_yaml::Value::Mapping(m) = &mut doc {
        for key in [
            "port",
            "socks-port",
            "redir-port",
            "tproxy-port",
            "listeners",
            // These are opt-in, device-local settings. A downloaded profile
            // must never select a signing key or enable remote modules.
            "mitm",
            "surge-mitm",
            "module",
            "script",
        ] {
            m.remove(serde_yaml::Value::String(key.to_string()));
        }
        // Bound the built-in DIRECT adapter's `TcpStream::connect`. iOS
        // scoped-routing / reachability-cache transients can leave a direct
        // connect hanging indefinitely (see
        // docs/INVESTIGATION-2026-05-18-tcp-direct-rule-disconnect.md);
        // without a bound the flow is reaped only by the 600 s idle
        // sweeper. 10 s: safely above cold cellular handshakes against
        // distant CN PoPs (~5-8 s observed) and below Mobile Safari's
        // ~12 s request-timeout floor, so the app's own retry loop kicks
        // in. Injected only when the user's config doesn't set it, so a
        // subscription/user override wins.
        let key = serde_yaml::Value::String("tcp-connect-timeout".to_string());
        if !m.contains_key(&key) {
            m.insert(key, serde_yaml::Value::Number(10.into()));
        }
        contain_provider_paths(m);
    }
    serde_yaml::to_string(&doc).context("serializing stripped config YAML")
}

/// Rewrite `rule-providers[*].path` / `proxy-providers[*].path` values that
/// would escape the provider cache directory into a contained
/// `./<basename>`.
///
/// meow-rs gained a `safe_path` containment guard (upstream #429): a provider
/// `path:` that is absolute, or that lexically escapes the cache dir via
/// `..`, is now a hard error out of `load_config` — which on iOS means
/// `meow_engine_start` fails and the tunnel never comes up. That guard is
/// correct (it closed an arbitrary-file-write), but it is a breaking change
/// for a very common real-world config: a subscription or profile exported
/// from a desktop client carries paths like
/// `/Users/me/.config/meow/ruleset/cn.yaml`.
///
/// Rejecting those on iOS buys nothing. The App Group container is the only
/// writable location in the sandbox, so a desktop absolute path could never
/// have resolved here regardless — it is dead information, not user intent.
/// Normalizing it to the basename inside the cache dir preserves the
/// provider's function and keeps upstream's containment guarantee intact
/// (we only ever write a contained relative path back).
///
/// Contained relative paths are left untouched, so configs authored for iOS
/// keep their exact on-disk layout, subdirectories included.
fn contain_provider_paths(root: &mut serde_yaml::Mapping) {
    for section in ["rule-providers", "proxy-providers"] {
        let Some(serde_yaml::Value::Mapping(providers)) =
            root.get_mut(serde_yaml::Value::String(section.to_string()))
        else {
            continue;
        };
        for (name, entry) in providers.iter_mut() {
            let Some(entry) = entry.as_mapping_mut() else {
                continue;
            };
            let path_key = serde_yaml::Value::String("path".to_string());
            let Some(current) = entry.get(&path_key).and_then(serde_yaml::Value::as_str) else {
                continue;
            };
            let Some(safe) = contained_provider_path(current, name.as_str()) else {
                continue;
            };
            tracing::warn!(
                "prepare_ios_config: {section} '{}' path '{current}' escapes the provider \
                 directory; rewriting to '{safe}' inside the App Group container",
                name.as_str().unwrap_or("?"),
            );
            entry.insert(path_key, serde_yaml::Value::String(safe));
        }
    }
}

/// Return `Some(replacement)` when `path` would escape the provider cache
/// directory, or `None` when it is already contained and must be left alone.
///
/// Lexical, not filesystem-based: the cache dir is the App Group container at
/// runtime and does not exist during unit tests, so `canonicalize` is not
/// available here. meow-rs re-checks the result against the real directory
/// anyway — this pass only has to stop handing it a path it will reject.
fn contained_provider_path(path: &str, name: Option<&str>) -> Option<String> {
    use std::path::{Component, Path};

    let p = Path::new(path);
    let escapes = p.is_absolute()
        || p.components()
            .any(|c| matches!(c, Component::ParentDir | Component::Prefix(_)));
    if !escapes {
        return None;
    }

    // Prefer the original file name so a rewritten provider keeps a
    // recognizable on-disk identity; fall back to the provider's key when the
    // path has no usable final component (`/`, `..`, …).
    let basename = p
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty() && *s != ".." && *s != ".")
        .or(name)
        .unwrap_or("provider");
    Some(format!("./{basename}"))
}

/// The controller tracks the bytes on disk. Both startup and reload build
/// the iOS view from that same snapshot, with the original provider cache dir.
fn parse_ios_config(original: &str) -> Result<(RawConfig, [u8; 32])> {
    let stripped = prepare_ios_config(original)?;
    let raw = meow_config::parse_raw_yaml(&stripped).context("parsing stripped config")?;
    Ok((raw, meow_config::sha256_bytes(original.as_bytes())))
}

/// `mode:` the way `meow_config::build_config` reads it: unset is `rule`, an
/// unknown value falls back to `rule` with a warning, or fails under `strict`.
fn raw_mode(raw: &RawConfig) -> Result<TunnelMode> {
    match raw.mode.as_deref().unwrap_or("rule").parse::<TunnelMode>() {
        Ok(mode) => Ok(mode),
        Err(e) if raw.strict.unwrap_or(false) => anyhow::bail!("mode: {e} (strict mode)"),
        Err(e) => {
            tracing::warn!("mode: {e}; defaulting to 'rule'");
            Ok(TunnelMode::Rule)
        }
    }
}

/// Editor validation uses the same listener normalization without a cache dir.
///
/// Two safety hops vs the engine-start path:
///
/// 1. Strip `rule-providers:` in addition to listener fields. Upstream
///    `meow_config::rule_provider::load_providers` synchronously
///    `block_on`s its own `Runtime::new()`; calling that from inside any
///    other tokio runtime panics in `enter_runtime` ("Cannot start a
///    runtime from within a runtime"). Editor validation cares about
///    YAML grammar + proxy/rule shape, not whether provider URLs resolve,
///    so dropping the section is harmless.
///
/// 2. Drive `load_config_from_str` from `spawn_blocking` + `futures::executor`
///    rather than directly nesting on the FFI's meow-engine runtime. The spawn_blocking
///    hop lifts us off any tokio worker; `futures::executor::block_on`
///    is a non-tokio driver and therefore does not install an
///    `EnterGuard`. If any upstream callsite ever block_on's its own
///    runtime the way `load_providers` does, we won't nest.
fn load_stripped_config_from_str(yaml: &str) -> Result<Config> {
    let stripped = strip_for_validation(yaml)?;
    crate::get_engine_runtime().block_on(async move {
        // The editor runs in the app process. Use meow's offline check so
        // saving a profile never depends on reaching its DNS bootstrap.
        // The flag is process-wide and builds placeholder resolvers. Keep
        // the extension's live pre-restart check online, and serialize with
        // startup and reload until the candidate's global settings are gone.
        let _lane = meow_api::routes::CONFIG_MUTATION.lock().await;
        let previous_ua = meow_common::global_ua();
        let previous_offline = meow_config::is_offline_validate();
        if !is_running() {
            meow_config::set_offline_validate(true);
        }
        let result = tokio::task::spawn_blocking(move || {
            futures::executor::block_on(load_config_from_str(&stripped))
        })
        .await;
        meow_config::set_offline_validate(previous_offline);
        meow_common::set_global_ua(previous_ua.as_deref());
        result.context("joining config validator")?
    })
}

/// Editor-only variant of [`prepare_ios_config`]: also drops
/// `rule-providers:`. See `load_stripped_config_from_str` doc comment
/// for the nested-runtime rationale. The engine-start path keeps
/// rule-providers — the engine actually needs them at runtime, and on
/// that path `load_providers` runs against a non-nested context
/// through `build_config` on the engine runtime.
fn strip_for_validation(yaml: &str) -> Result<String> {
    let listener_stripped = prepare_ios_config(yaml)?;
    let mut doc: serde_yaml::Value =
        serde_yaml::from_str(&listener_stripped).context("parsing stripped YAML for validation")?;
    if let serde_yaml::Value::Mapping(m) = &mut doc {
        m.remove(serde_yaml::Value::String("rule-providers".into()));
    }
    serde_yaml::to_string(&doc).context("serializing validation YAML")
}

/// Process-wide log broadcast channel. Registered into the tracing subscriber
/// on first `start()` and handed to every subsequent `ApiServer::new` —
/// tracing's global default can only be set once, so the channel (and the
/// registry that feeds it) outlive individual engine lifetimes.
fn log_broadcast_tx() -> &'static broadcast::Sender<LogMessage> {
    static TX: OnceLock<broadcast::Sender<LogMessage>> = OnceLock::new();
    TX.get_or_init(|| {
        let (tx, _rx) = broadcast::channel(128);
        tx
    })
}

/// Install the tracing subscriber once per process. Subsequent calls are
/// no-ops — re-invoking `set_global_default` after start/stop/start would
/// panic with `SetGlobalDefaultError`.
fn install_tracing_subscriber() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        // INFO, not TRACE. serde emits per-`deserialize_any` / `deserialize_option`
        // spans at TRACE; under burst load (video streaming + simultaneous
        // `/configs` or `/providers` hits from the main app) this flooded the
        // broadcast channel with thousands of events per second. Each event is
        // processed synchronously on the emitting tokio worker via `on_event`,
        // starving the 2-worker runtime until TCP flow handling stalled. The
        // /logs WebSocket consumers never wanted serde trace spans anyway.
        let log_layer = LogBroadcastLayer {
            tx: log_broadcast_tx().clone(),
        }
        .with_filter(LevelFilter::INFO);
        // Use `set_global_default` directly instead of
        // `SubscriberInitExt::try_init`: the latter has a `tracing-log` side
        // effect that installs `tracing_log::LogTracer` as the global
        // `log::Logger`. Combined with our `LogForwardLayer` (tracing → log
        // bridge for oslog), that creates a tracing → log → LogTracer →
        // tracing cycle that blows the stack on the first event. We want
        // exactly one direction: tracing → log. The `log` global stays
        // owned by `oslog::OsLogger` (installed in `meow_core_init`).
        // Always-on DEBUG ring teed to <app-group>/logs/meow-tunnel.log so the
        // in-app log export can include the tunnel's own output (the engine and
        // NE host run in a different process than the app, whose OSLogStore can
        // only read its own PID). `Option<Layer>` is itself a `Layer`, so this
        // is a no-op when no home dir is set yet or the file won't open.
        let subscriber = tracing_subscriber::registry()
            .with(LogForwardLayer)
            .with(log_layer)
            .with(crate::file_log::layer());
        let _ = tracing::subscriber::set_global_default(subscriber);
    });
}

pub fn start(config_path: &str) -> Result<()> {
    let _lane = meow_api::routes::CONFIG_MUTATION.blocking_lock();
    if slot().lock().is_some() {
        return Ok(());
    }
    // The interface split follows the totals, which restart from zero with
    // this run.
    crate::network_traffic::restart();

    install_tracing_subscriber();

    // The logbook opens under the engine home (`$XDG_CONFIG_HOME/meow`, see
    // `meow_core_set_home_dir`) before the load, so the load's own events —
    // a provider that fails to fetch — are recorded.
    let profile = std::fs::read_to_string(config_path)
        .with_context(|| format!("reading config from {config_path}"))?;
    meow_common::logbook::apply(logbook_enabled(&profile));
    // The traffic ledger behind the Traffic page, in the same home
    // (`traffic/`): it counts what the tunnel this start builds carries.
    let (ledger_enabled, ledger_options) = traffic_ledger(&profile);
    meow_common::traffic_ledger::apply(ledger_enabled, ledger_options);

    let (mut raw, disk_hash) = parse_ios_config(&profile)?;
    drop(profile);
    crate::http_tools::install(&mut raw, config_path, None)?;
    let cache_dir = meow_config::resource_cache_dir_for_config_path(config_path);
    // Initial provider fetches already use these process-wide dial settings.
    // Restore them if startup fails, as build_config does for global-ua.
    let previous_keepalive = meow_common::outbound_tcp_keepalive();
    let previous_concurrent = meow_common::dial::tcp_concurrent();
    meow_common::set_outbound_tcp_keepalive(meow_config::resolve_outbound_tcp_keepalive(&raw)?);
    meow_common::dial::set_tcp_concurrent(meow_config::effective_tcp_concurrent(
        raw.tcp_concurrent,
    ));
    let mut cfg = crate::get_engine_runtime()
        .block_on(meow_config::build_config(raw, Some(&cache_dir)))
        .inspect_err(|_| {
            meow_common::set_outbound_tcp_keepalive(previous_keepalive);
            meow_common::dial::set_tcp_concurrent(previous_concurrent);
        })?;
    crate::http_tools::remove_overlay(&mut cfg.raw);
    meow_proxy::health::set_unified_delay(cfg.raw.unified_delay.unwrap_or(false));
    let disk_baseline = Arc::new(meow_config::DiskConfigBaseline::from_loaded(
        cfg.raw.clone(),
        disk_hash,
    ));

    let resolver = cfg.dns.resolver.clone();

    // Route proxy-upstream hostname resolution through meow-dns instead of
    // libc `getaddrinfo`. On the NE, `getaddrinfo` runs one blocking-pool
    // thread per lookup and re-resolves on every dial, so a wake-from-sleep
    // burst of flows to a single upstream stampedes the pool and can wedge the
    // 2-worker engine runtime (data path + REST API both freeze). The meow-dns
    // resolver resolves async, coalesces concurrent lookups, and caches —
    // collapsing the burst to one lookup. `resolve_ip` returns real addresses
    // (fake-IP synthesis lives only in the DNS-server `lookup_ipv4/6` path), so
    // the upstream never resolves to a 28.x fake IP. Android installs the same
    // hook plus a `SocketProtector` via its JNI bridge; iOS needs only the hook
    // (the NE process's own sockets already bypass its tunnel).
    //
    // `new_with_proxy_resolver` (meow-rs #420) honours
    // `dns.proxy-server-nameserver` when set: proxy-server hostnames then
    // resolve only through that dedicated resolver, matching mihomo. When
    // unset, `proxy_resolver` is `None` and the hook uses the main resolver.
    // Always install: iOS is a VPN platform and `meow_patch_config` pins
    // `dns.enable: true`, so the stub-resolver-when-DNS-off desktop path
    // does not apply.
    meow_common::set_host_resolver(Arc::new(
        meow_dns::ResolverHostHook::new_with_proxy_resolver(
            resolver.clone(),
            cfg.dns.proxy_resolver.clone(),
        ),
    ));

    // Same order as meow-app's startup: share the config's resolver slot,
    // install the provider dialer registry before the first routing install
    // (provider nodes resolve `dialer-proxy` against it, and the tunnel only
    // publishes into a registry it already holds), then publish proxies and
    // rules in one step. The route table keeps `dialer_registry` alive for
    // the inline proxies' own `dialer-proxy` chains (meow-rs #533).
    let tunnel = Tunnel::new_with_policy(
        Arc::clone(&cfg.dns.resolver_slot),
        cfg.direct_policy.clone(),
    );
    tunnel.set_selection_backing(Arc::clone(&cfg.selection));
    tunnel.set_dns_outbound_cell(Arc::clone(&cfg.provider_dns_cell));
    tunnel.set_dialer_registry(cfg.provider_dialer_registry.clone());
    tunnel.set_mode(cfg.general.mode);
    tunnel.set_connection_notes(cfg.general.connection_notes);
    // The profile's `tcp-idle-timeout` (off unless set): ends relays silent
    // in both directions, which tun2socks flows need since TCP keepalive
    // never reaches them.
    tunnel.set_tcp_idle_timeout(cfg.general.tcp_idle_timeout);
    tunnel.update_routing_with_https(
        cfg.proxies,
        cfg.rules,
        cfg.sub_rules,
        cfg.dialer_registry,
        cfg.https,
    );
    if let Some(cell) = &cfg.dns.respect_rules_cell {
        meow_tunnel::rules_dialer::publish(cell, &tunnel, cfg.dns.respect_rules_bootstrap);
    }

    // Start the tunnel's background tasks — the UDP NAT sweeper, which evicts
    // sessions idle > DEFAULT_UDP_IDLE (60 s) every DEFAULT_SWEEP_INTERVAL
    // (15 s), plus the 1 s stats-sampling ticker. Without the sweeper the
    // `nat_table` (and the `reply_readers` set + detached reader tasks the FFI
    // keys off it) grows monotonically under UDP flow churn: every new 5-tuple
    // inserts an `Arc<UdpSession>` that is only removed on a reader-task exit
    // that a quiet session (one-shot DNS, abandoned QUIC, dead upstream) never
    // reaches. Over hours that slow growth crosses the ~50 MB NE jetsam cap
    // and the PacketTunnel is killed. `meow-app` calls this after building
    // its tunnel; the FFI must too.
    //
    // We do NOT call upstream `Tunnel::spawn_background_tasks`: its stats
    // ticker holds a STRONG `Arc<Statistics>` and loops forever with no exit
    // condition, so every engine start→stop cycle would leak one task plus one
    // retained `Statistics` — unbounded across in-place restarts. Spawn both
    // tasks ourselves instead: the sweeper is already Weak-gated upstream
    // (exits when the nat table drops), and our ticker holds a `Weak` and
    // exits once this generation's `Statistics` is dropped on engine stop.
    //
    // `start()` runs on the main thread, OUTSIDE the tokio runtime, and both
    // spawns use a bare `tokio::spawn` (unlike the
    // `get_engine_runtime().spawn(...)` callsites below, which carry their own
    // handle). Enter the runtime context for the call so the tasks land on the
    // meow-engine runtime instead of panicking with "no reactor running". The
    // guard only needs to outlive the spawn.
    {
        let _enter = crate::get_engine_runtime().enter();
        meow_tunnel::udp::spawn_nat_sweeper(
            &tunnel.inner().nat_table,
            meow_tunnel::udp::DEFAULT_UDP_IDLE,
            meow_tunnel::udp::DEFAULT_SWEEP_INTERVAL,
        );
        let weak_stats = Arc::downgrade(tunnel.statistics());
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(std::time::Duration::from_secs(1));
            // Consume tokio's immediate first tick; the first rate bucket is a
            // real one-second interval, matching upstream's ticker.
            ticker.tick().await;
            loop {
                ticker.tick().await;
                let Some(stats) = weak_stats.upgrade() else {
                    break;
                };
                stats.sample_traffic();
            }
        });
    }

    let stats = tunnel.statistics().clone();

    // No `meow_app::geodata_fetch::run_on_startup` spawn here: the iOS app
    // bundles Country.mmdb, GeoLite2-ASN.mmdb, and geosite.mrs in
    // App/Resources/GeoData and `GeoAssetStager` stages them into
    // `AppGroup.meowConfigDir` at app launch, so every DB the rule loader
    // and resolver want is already on disk before the engine starts. The
    // upstream fetcher checks `meow_config::default_geosite_path()`
    // (`geosite.dat`) — which never exists in our layout, since we ship
    // `geosite.mrs` — and would otherwise buffer a multi-MB download body
    // in process (`meow_config::internal_http::fetch` returns the whole
    // body as a `Vec<u8>`). The earlier reqwest-based fetcher did the same
    // and blew past the 50 MB NE jetsam cap within ~0.6 s of launch
    // (per-process-limit kill, observed via `idevicesyslog`).
    //
    // If a future build ever stops bundling one of the DBs, the FFI must
    // re-introduce a fetch — but in a memory-bounded form (streamed to
    // disk, no full-body buffer) suitable for the NE budget.

    let mut listener_tasks = Vec::new();
    let mixed_dial_addr = cfg.listeners.mixed_port.map(loopback_addr);
    let dns_dial_addr = cfg.dns.listen_addr.map(|addr| loopback_addr(addr.port()));

    if let Some(listen_addr) = cfg.dns.listen_addr {
        let dns_server = DnsServer::new(resolver.clone(), listen_addr);
        listener_tasks.push(crate::get_engine_runtime().spawn(async move {
            if let Err(e) = dns_server.run().await {
                error!("DNS server error: {}", e);
            }
        }));
    }

    let sniffer_runtime = Arc::new(SnifferRuntime::new(cfg.sniffer.clone()));
    let auth = cfg.auth.clone();
    for nl in &cfg.listeners.named {
        let addr = bind_socket_addr(&nl.listen, nl.port)
            .with_context(|| format!("listener '{}'", nl.name))?;
        match &nl.spec {
            meow_config::ListenerSpec::Mixed
            | meow_config::ListenerSpec::Http
            | meow_config::ListenerSpec::Socks5 => {
                let listener = MixedListener::new(tunnel.clone(), addr, nl.name.clone())
                    .with_sniffer(sniffer_runtime.clone())
                    .with_auth(auth.clone())
                    .with_lan_acl_slot(Arc::clone(&cfg.listeners.lan_acl_slot))
                    .with_max_connections(nl.max_connections);
                listener_tasks.push(crate::get_engine_runtime().spawn(async move {
                    if let Err(e) = listener.run().await {
                        error!("Mixed listener error: {}", e);
                    }
                }));
            }
            meow_config::ListenerSpec::TProxy { .. } => {
                // iOS deliberately does not start transparent-proxy listeners.
            }
            meow_config::ListenerSpec::Shadowsocks(_)
            | meow_config::ListenerSpec::WireGuard(_)
            | meow_config::ListenerSpec::Tun(_)
            | meow_config::ListenerSpec::Anytls(_)
            | meow_config::ListenerSpec::Vless(_)
            | meow_config::ListenerSpec::Tailscale(_) => {
                tracing::warn!(
                    "listener '{}': unsupported inbound on iOS, skipping",
                    nl.name
                );
            }
        }
    }

    // Provider registries plus their `interval:` refresh supervisors, shared
    // with the REST `ApiServer` and with `reload` (see `LiveConfig`).
    let proxy_providers: Arc<DashMap<_, _>> = Arc::new(cfg.proxy_providers.into_iter().collect());
    let rule_providers = Arc::new(RwLock::new(cfg.rule_providers));
    let rule_provider_refresh = Arc::new(RefreshSupervisor::default());
    let proxy_provider_refresh = Arc::new(ProxyProviderRefreshSupervisor::default());
    {
        // Both supervisors and the deferred fetches `tokio::spawn`; see the
        // runtime-enter note on the background tasks above.
        let _enter = crate::get_engine_runtime().enter();
        // Providers are cache-first since meow-rs 0.23 (#748/#750): a load
        // serves the on-disk copy and leaves the remote revalidation owed.
        // Rule providers get that fetch from `reconcile`; proxy providers
        // (and any whose `proxy:` could not resolve before the routing
        // install above) from `spawn_deferred_initial_fetches`. Skipping
        // either would pin a provider to its startup cache until the next
        // `interval:` tick, or forever without one.
        rule_provider_refresh.reconcile(&rule_providers);
        proxy_provider_refresh.reconcile(&proxy_providers, cfg.raw.proxy_providers.as_ref());
        meow_config::proxy_provider::spawn_deferred_initial_fetches(&proxy_providers);
    }
    // The providers the load left out, recorded once it is the running config.
    cfg.dropped_providers.record();
    let live = LiveConfig {
        tunnel: tunnel.clone(),
        raw_config: Arc::new(RwLock::new(cfg.raw)),
        disk_baseline,
        lan_acl_slot: cfg.listeners.lan_acl_slot,
        proxy_providers,
        rule_providers,
        rule_provider_refresh,
        proxy_provider_refresh,
        provider_dialer_registry: cfg.provider_dialer_registry,
    };
    let listeners = cfg.listeners.named.clone();
    let log_tx = log_broadcast_tx().clone();

    // No FFI-side fake-IP pool, no FFI-side CN-IP table, no resolver hand-off:
    // meow's own fake-IP pool owns synthesis + reverse mapping behind the DNS
    // listener that tun2socks dials.

    let api_task = cfg.api.external_controller.map(|addr| {
        let api_server = ApiServer::new(
            tunnel.clone(),
            Some(addr),
            cfg.api.secret.clone(),
            cfg.api.cors.clone(),
            Some(config_path.to_string()),
            Arc::clone(&live.raw_config),
            Arc::clone(&live.disk_baseline),
            log_tx,
            Arc::clone(&live.proxy_providers),
            Arc::clone(&live.rule_providers),
            Arc::clone(&live.rule_provider_refresh),
            Arc::clone(&live.proxy_provider_refresh),
            listeners,
            // external_ui (0.16.0): directory for the /ui web frontend.
            // The NE serves no web UI — the iOS app is the frontend.
            None,
            None, // external_ui_name
            // No DNS server handle: the DNS listener task is owned by
            // `listener_tasks` (engine runtime, aborted by `stop`). The host
            // app's only config mutation is `PATCH /configs` with `mode`, never
            // a config body that would make meow-api swap this listener's
            // resolver or rebind it.
            Arc::new(RwLock::new(None)),
            live.provider_dialer_registry.clone(),
            None, // No NTP supervisor in the extension.
            Arc::clone(&live.lan_acl_slot),
        );
        // Spawn on the dedicated API runtime, NOT the engine runtime: a burst
        // of REST calls (e.g. the host app's per-stage `/proxies` + `/configs`
        // wave) must not be able to starve the data-path relay / DNS tasks that
        // share the engine workers. See `get_api_runtime`.
        crate::get_api_runtime().spawn(async move {
            if let Err(e) = api_server.run().await {
                error!("API server error: {}", e);
            }
        })
    });

    info!(
        "meow-rs engine running (mixed={:?}, dns={:?})",
        mixed_dial_addr, dns_dial_addr
    );

    *slot().lock() = Some(EngineState {
        stats,
        live,
        mixed_dial_addr,
        dns_dial_addr,
        api_task,
        listener_tasks,
    });
    // Last: a start that fails before here is recorded as a failed stop.
    meow_common::logbook::engine_started(config_path);
    Ok(())
}

/// The profile's `logbook.enable`, on unless it says otherwise — also when
/// the YAML does not parse, so the failed load is recorded.
pub fn logbook_enabled(yaml: &str) -> bool {
    #[derive(serde::Deserialize)]
    struct Profile {
        logbook: Option<meow_config::raw::RawLogbook>,
    }
    let logbook = serde_yaml::from_str::<Profile>(yaml)
        .ok()
        .and_then(|profile| profile.logbook);
    meow_config::raw::RawLogbook::enabled(logbook.as_ref())
}

/// The profile's `traffic-ledger`: on, with hosts, unless it says
/// otherwise, as meow-app reads it; also when the YAML does not parse, so
/// the run counts its traffic either way.
pub fn traffic_ledger(yaml: &str) -> (bool, meow_common::traffic_ledger::Options) {
    #[derive(serde::Deserialize)]
    struct Profile {
        #[serde(rename = "traffic-ledger")]
        traffic_ledger: Option<meow_config::raw::RawTrafficLedger>,
    }
    let ledger = serde_yaml::from_str::<Profile>(yaml)
        .ok()
        .and_then(|profile| profile.traffic_ledger);
    ledger_settings(ledger.as_ref())
}

/// `traffic-ledger`'s effective settings on iOS: never `apps`. Every flow
/// reaches the engine from tun2socks on loopback, so the owning process a
/// lookup would find is this extension, never the app that opened it.
fn ledger_settings(
    ledger: Option<&meow_config::raw::RawTrafficLedger>,
) -> (bool, meow_common::traffic_ledger::Options) {
    let options = meow_common::traffic_ledger::Options {
        apps: false,
        ..meow_config::raw::RawTrafficLedger::options(ledger)
    };
    (meow_config::raw::RawTrafficLedger::enabled(ledger), options)
}

/// Hot-reload mode/rules/proxies/providers from `config_path` into the
/// running engine.
///
/// Unlike `stop` → `start`, existing flows are NOT closed: in-flight
/// connection handlers hold `Arc` clones of the old route table and drain
/// naturally, only new flows see the new table — no DNS blackout, no TUN
/// disruption. The rebuilt selectors share the live profile's selection store.
///
/// This is the commit `PUT /configs` performs in meow-api, minus its DNS/TUN
/// reconcile, and it takes the same `CONFIG_MUTATION` lane so it cannot
/// interleave with a REST mutation. The rebuild reuses the live proxy
/// providers for unchanged declarations (no refetch) and binds new ones to
/// the start-time `provider_dialer_registry`; then the provider sets are
/// committed into the registries the REST API serves, with their refresh
/// loops reconciled. A fresh `load_config` here instead would bind the
/// reloaded provider nodes to a registry the tunnel never publishes into, so
/// their `dialer-proxy` chains would fail closed, and `/providers/*` would
/// keep reporting the start-time providers.
///
/// A provider the new config declares (or redefines) is committed empty and
/// filled by a detached initial fetch, cache first, so its groups have no
/// members until that lands. Upstream keeps that fetch out of the
/// `CONFIG_MUTATION` lane on purpose, so one slow feed cannot stall every
/// other commit.
///
/// Deliberately NOT reloaded (they are bound once at `start`): listeners,
/// the DNS server/resolver, fake-IP, and the REST controller itself. Changes
/// to those still require a stop→start.
pub fn reload(config_path: &str) -> Result<()> {
    reload_with_http_settings(config_path, None)
}

pub fn reload_with_http_settings(config_path: &str, settings: Option<&str>) -> Result<()> {
    // Parse BEFORE touching the running engine; the rebuild below is the
    // remaining validation. On any error the old config keeps running
    // untouched.
    let profile = std::fs::read_to_string(config_path)
        .with_context(|| format!("reading config from {config_path}"))?;
    let (mut raw, disk_hash) = parse_ios_config(&profile)?;
    drop(profile);
    let strict = raw.strict.unwrap_or(false);
    let connection_notes = raw.connection_notes.unwrap_or(false);
    // Checked against the ceiling `start` enforces, before anything changes.
    let tcp_idle_timeout = meow_config::resolve_tcp_idle_timeout(&raw)?;
    let keepalive = meow_config::resolve_outbound_tcp_keepalive(&raw)?;
    let lan_acl = Arc::new(meow_config::resolve_lan_acl(&raw)?);
    let cache_dir = meow_config::resource_cache_dir_for_config_path(config_path);
    // Clone the handles out instead of holding the slot lock: the rebuild
    // can fetch rule providers, and `traffic()` polls this lock every second.
    let live = slot()
        .lock()
        .as_ref()
        .map(|s| s.live.clone())
        .context("engine not running")?;

    crate::get_engine_runtime().block_on(async move {
        // `build_config` does this on the start path; the rebuild expects
        // DNS-sourced ECH already inlined into `raw`.
        if let Some(proxies) = raw.proxies.as_mut() {
            meow_config::ech_dns::preresolve_ech(proxies, strict)
                .await
                .map_err(|e| anyhow::anyhow!("{e} (strict mode)"))?;
        }

        // A new module can need a network fetch. Stage it before taking
        // the controller lock. A profile reload reads the committed local
        // settings under the lock so it cannot resurrect an old overlay.
        let prepared = if settings.is_some() {
            Some(crate::http_tools::prepare(&mut raw, config_path, settings, &cache_dir).await?)
        } else {
            None
        };
        let _lane = meow_api::routes::CONFIG_MUTATION.lock().await;
        // Applying just HTTP settings must keep a mode chosen from the
        // in-app picker or widget since the profile was last written.
        if settings.is_some() {
            raw.mode = Some(live.tunnel.mode().to_string());
        }
        let mode = raw_mode(&raw)?;
        let module_cache = match prepared {
            Some(cache) => cache,
            None => crate::http_tools::prepare(&mut raw, config_path, None, &cache_dir).await?,
        };
        let providers: HashMap<String, Arc<ProxyProvider>> = live
            .proxy_providers
            .iter()
            .map(|entry| (entry.key().clone(), Arc::clone(entry.value())))
            .collect();
        let resolver_slot = live.tunnel.resolver_slot();
        let registry = live.provider_dialer_registry.clone();
        let selection = live.tunnel.selection_backing();
        let provider_dns = live.tunnel.dns_outbound_cell();
        let direct_policy = live.tunnel.direct_policy_cell();
        // Blocking pool, as meow-api does: the rebuild loads rule providers
        // synchronously.
        let (mut raw, rebuilt) = tokio::task::spawn_blocking(move || {
            let rebuilt = meow_config::rebuild_from_raw_runtime_with_policy(
                &raw,
                Some(&resolver_slot),
                &providers,
                Some(&cache_dir),
                &registry,
                &selection,
                &provider_dns,
                Some(&direct_policy),
                None,
            );
            (raw, rebuilt)
        })
        .await
        .context("config rebuild task failed")?;
        let RebuildResult {
            proxies,
            rules,
            sub_rules,
            https,
            dialer_registry,
            rule_providers,
            proxy_providers,
            dropped_providers,
            ..
        } = rebuilt?;
        crate::http_tools::remove_overlay(&mut raw);

        // Commit only after validation. Existing listeners and DIRECT adapters
        // share these handles with the rebuilt route table.
        let engine = slot().lock();
        if let Some(json) = settings {
            anyhow::ensure!(
                engine.as_ref().is_some_and(|current| {
                    Arc::ptr_eq(&current.live.raw_config, &live.raw_config)
                }),
                "tunnel changed during HTTP settings update"
            );
            anyhow::ensure!(
                meow_config::sha256_bytes(&std::fs::read(config_path)?) == disk_hash,
                "profile changed during HTTP settings update"
            );
            crate::http_tools::save(config_path, json)?;
        }
        let mut current = live.raw_config.write();
        meow_common::set_outbound_tcp_keepalive(keepalive);
        meow_common::dial::set_tcp_concurrent(meow_config::effective_tcp_concurrent(
            raw.tcp_concurrent,
        ));
        meow_common::set_global_ua(raw.global_ua.as_deref());
        meow_proxy::health::set_unified_delay(raw.unified_delay.unwrap_or(false));
        *live.lan_acl_slot.write() = lan_acl;
        live.tunnel
            .set_allow_inbound_loopback(meow_config::effective_allow_inbound_loopback(
                raw.allow_inbound_loopback,
            ));
        live.tunnel
            .set_disallow_inbound_private(meow_config::effective_disallow_inbound_private(
                raw.disallow_inbound_private,
            ));
        live.tunnel.set_mode(mode);
        live.tunnel.set_connection_notes(connection_notes);
        live.tunnel.set_tcp_idle_timeout(tcp_idle_timeout);
        // Activate the new selectors' writers and fence stale ones before publication.
        live.tunnel
            .selection_backing()
            .commit(meow_config::resolve_profile(&raw).store_selected);
        live.tunnel
            .update_routing_with_https(proxies, rules, sub_rules, dialer_registry, https);
        // Commit point: the routed groups and rules already reference these
        // provider objects. Both calls also reconcile the refresh loops and
        // start any fetch a new provider owes.
        live.rule_provider_refresh
            .commit_registry(&live.rule_providers, rule_providers);
        meow_api::routes::commit_proxy_providers(
            &live.proxy_providers,
            &proxy_providers,
            strict,
            raw.proxy_providers.as_ref(),
            &live.proxy_provider_refresh,
        );
        dropped_providers.record();
        meow_common::logbook::reconfigure(meow_config::raw::RawLogbook::enabled(
            raw.logbook.as_ref(),
        ));
        let (ledger_enabled, ledger_options) = ledger_settings(raw.traffic_ledger.as_ref());
        meow_common::traffic_ledger::reconfigure(ledger_enabled, ledger_options);
        live.disk_baseline.reset_from_disk(raw.clone(), disk_hash);
        *current = raw;
        drop(current);
        drop(engine);
        module_cache.commit().await;
        anyhow::Ok(())
    })?;
    info!("meow-rs engine config hot-reloaded");
    Ok(())
}

pub fn stop() {
    // Take the state out before awaiting — we don't want to hold the
    // parking_lot mutex across the runtime `block_on`.
    let Some(state) = slot().lock().take() else {
        return;
    };

    // Aborting the task drops its future, which drops the TcpListener /
    // UdpSocket and releases the port. `block_on` waits for that drop to
    // actually happen before `stop()` returns — without it, a rapid
    // start → stop → start cycle observed `EADDRINUSE` on the REST bind.
    let runtime = crate::get_engine_runtime();
    // The API task lives on its own runtime (see `get_api_runtime`), so its
    // abort/join must be driven by that runtime — `block_on` only awaits tasks
    // belonging to the runtime it's called on.
    if let Some(h) = state.api_task {
        h.abort();
        let _ = crate::get_api_runtime().block_on(h);
    }
    for h in state.listener_tasks {
        h.abort();
        let _ = runtime.block_on(h);
    }
    // Write what the flows carried this run while `state` still holds the
    // tunnel they count in: the extension may exit right after the stop,
    // before the ledger's next write a minute on.
    meow_common::traffic_ledger::flush();
    meow_common::logbook::engine_stopped(meow_common::logbook::Stop::Requested("app"));
    info!("meow-rs engine stopped");
}

pub fn is_running() -> bool {
    slot().lock().is_some()
}

pub fn traffic() -> (i64, i64) {
    slot()
        .lock()
        .as_ref()
        .map(|s| s.stats.snapshot())
        .unwrap_or((0, 0))
}

pub fn tunnel() -> Option<Tunnel> {
    slot().lock().as_ref().map(|s| s.live.tunnel.clone())
}

pub fn mixed_dial_addr() -> Option<SocketAddr> {
    slot().lock().as_ref().and_then(|s| s.mixed_dial_addr)
}

pub fn dns_dial_addr() -> Option<SocketAddr> {
    slot().lock().as_ref().and_then(|s| s.dns_dial_addr)
}

pub fn validate(yaml: &str) -> Result<()> {
    // Match start()'s strip behaviour so the editor doesn't surface
    // port-collision errors for fields iOS ignores anyway.
    let _ = load_stripped_config_from_str(yaml)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{
        load_stripped_config_from_str, logbook_enabled, prepare_ios_config, traffic_ledger,
    };
    use std::net::SocketAddr;

    #[test]
    fn prepare_removes_extra_listener_keys_only() {
        let yaml = r#"
port: 7890
socks-port: 7891
mixed-port: 7892
redir-port: 7892
tproxy-port: 7895
listeners:
  - name: mixed
    type: mixed
    port: 7890
sniffer:
  enable: true
  sniff:
    TLS:
      ports: [443]
mode: rule
log-level: info
"#;
        let out = prepare_ios_config(yaml).expect("strip ok");
        let doc: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        let m = doc.as_mapping().unwrap();
        for k in [
            "port",
            "socks-port",
            "redir-port",
            "tproxy-port",
            "listeners",
        ] {
            assert!(
                !m.contains_key(serde_yaml::Value::String(k.into())),
                "{k} should have been stripped",
            );
        }
        let sniffer = m
            .get(serde_yaml::Value::String("sniffer".into()))
            .and_then(|v| v.as_mapping())
            .expect("sniffer should survive runtime preparation");
        assert_eq!(sniffer.get("enable").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(m.get("mixed-port").and_then(|v| v.as_i64()), Some(7892));
        assert_eq!(m.get("mode").and_then(|v| v.as_str()), Some("rule"));
        assert_eq!(m.get("log-level").and_then(|v| v.as_str()), Some("info"));
    }

    #[test]
    fn prepare_injects_default_tcp_connect_timeout() {
        let out = prepare_ios_config("mode: rule\n").expect("strip ok");
        let doc: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        assert_eq!(
            doc.as_mapping()
                .unwrap()
                .get(serde_yaml::Value::String("tcp-connect-timeout".into()))
                .and_then(|v| v.as_i64()),
            Some(10),
            "iOS default DIRECT connect bound must be injected"
        );
    }

    #[test]
    fn prepare_preserves_user_tcp_connect_timeout() {
        let out = prepare_ios_config("mode: rule\ntcp-connect-timeout: 42\n").expect("strip ok");
        let doc: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        assert_eq!(
            doc.as_mapping()
                .unwrap()
                .get(serde_yaml::Value::String("tcp-connect-timeout".into()))
                .and_then(|v| v.as_i64()),
            Some(42),
            "a user/subscription-set value must win over the injected default"
        );
    }

    /// Helper: run `prepare_ios_config` over a one-provider config and return
    /// the `path:` it emitted.
    fn prepared_provider_path(section: &str, path: &str) -> String {
        let yaml = format!(
            "mode: rule\n{section}:\n  cn:\n    type: http\n    behavior: domain\n    \
             url: https://example.test/cn.txt\n    path: {path}\n"
        );
        let out = prepare_ios_config(&yaml).expect("strip ok");
        let doc: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        doc.as_mapping()
            .unwrap()
            .get(serde_yaml::Value::String(section.into()))
            .and_then(serde_yaml::Value::as_mapping)
            .and_then(|m| m.get(serde_yaml::Value::String("cn".into())))
            .and_then(serde_yaml::Value::as_mapping)
            .and_then(|m| m.get(serde_yaml::Value::String("path".into())))
            .and_then(serde_yaml::Value::as_str)
            .expect("path key survives")
            .to_string()
    }

    #[test]
    fn contained_provider_paths_are_left_untouched() {
        // Configs authored for iOS must keep their exact on-disk layout,
        // subdirectories included — rewriting these would move the cache file
        // out from under an already-populated container.
        for path in ["./cn.txt", "cn.txt", "./ruleset/cn.txt", "ruleset/cn.txt"] {
            assert_eq!(
                prepared_provider_path("rule-providers", path),
                path,
                "contained path {path} must not be rewritten"
            );
        }
    }

    #[test]
    fn escaping_provider_paths_are_contained() {
        // Regression guard for the meow-rs #429 `safe_path` containment: these
        // shapes hard-fail `load_config` (verified against the pinned engine),
        // so `prepare_ios_config` has to normalize them or the tunnel never
        // starts. A desktop-exported profile is the common source.
        for section in ["rule-providers", "proxy-providers"] {
            assert_eq!(
                prepared_provider_path(section, "/Users/me/.config/meow/ruleset/cn.yaml"),
                "./cn.yaml",
                "{section}: an absolute desktop path must be contained by basename"
            );
            assert_eq!(
                prepared_provider_path(section, "../../etc/cn.txt"),
                "./cn.txt",
                "{section}: a `..` escape must be contained by basename"
            );
        }
    }

    #[test]
    fn escaping_provider_path_without_basename_falls_back_to_provider_name() {
        assert_eq!(
            prepared_provider_path("rule-providers", "/"),
            "./cn",
            "a path with no usable final component falls back to the provider key"
        );
    }

    fn load_yaml_in_tempdir(yaml: &str) -> anyhow::Result<meow_config::Config> {
        let _serial = super::ENGINE_TESTS.lock();
        let dir = tempfile::tempdir().expect("tempdir");
        let f = dir.path().join("effective-config.yaml");
        std::fs::write(&f, yaml).unwrap();
        crate::get_engine_runtime().block_on(meow_config::load_config(f.to_str().unwrap()))
    }

    fn assert_prepared_escaping_provider_loads(section: &str, yaml: &str) {
        // End-to-end: the whole point of the rewrite is that the engine's own
        // loader accepts the result. Runs the prepared YAML through
        // `load_config` with a real cache dir, which is where meow-rs applies
        // the containment check. #458 made proxy-provider escapes a hard
        // rebuild failure (rule-provider parity), so both sections must pass.
        let prepared = prepare_ios_config(yaml).expect("strip ok");
        let res = load_yaml_in_tempdir(&prepared);
        assert!(
            res.is_ok(),
            "prepared {section} config must clear the engine's provider-path containment, got: {:?}",
            res.err()
        );
    }

    #[test]
    fn unprepared_escaping_rule_provider_path_is_rejected_by_engine() {
        // Pins that 0.21.0 still hard-fails #429 containment — the rewrite
        // in `prepare_ios_config` is load-bearing, not defensive.
        let yaml = "mixed-port: 7890\nproxies:\n  - name: p1\n    type: direct\nrules:\n  \
                    - MATCH,p1\nrule-providers:\n  cn:\n    type: http\n    behavior: domain\n    \
                    url: https://example.test/cn.txt\n    path: /var/mobile/ruleset/cn.txt\n    \
                    interval: 86400\n";
        let Err(err) = load_yaml_in_tempdir(yaml) else {
            panic!("escaping rule-provider path must fail load_config");
        };
        let msg = err.to_string();
        assert!(
            msg.contains("escapes"),
            "engine must reject the unprepared path, got: {msg}"
        );
    }

    #[test]
    fn unprepared_escaping_proxy_provider_path_is_rejected_by_engine() {
        // #458: proxy-provider escapes fail the whole rebuild, not warn-skip.
        let yaml = "mixed-port: 7890\nproxies:\n  - name: p1\n    type: direct\nrules:\n  \
                    - MATCH,p1\nproxy-providers:\n  nodes:\n    type: http\n    \
                    url: https://example.test/proxies.yaml\n    path: /Users/me/.config/meow/nodes.yaml\n    \
                    interval: 86400\n";
        let Err(err) = load_yaml_in_tempdir(yaml) else {
            panic!("escaping proxy-provider path must fail load_config");
        };
        let msg = err.to_string();
        assert!(
            msg.contains("escapes"),
            "engine must reject the unprepared path, got: {msg}"
        );
    }

    #[test]
    fn prepared_escaping_provider_config_actually_loads() {
        assert_prepared_escaping_provider_loads(
            "rule-providers",
            "mixed-port: 7890\nproxies:\n  - name: p1\n    type: direct\nrules:\n  \
             - MATCH,p1\nrule-providers:\n  cn:\n    type: http\n    behavior: domain\n    \
             url: https://example.test/cn.txt\n    path: /var/mobile/ruleset/cn.txt\n    \
             interval: 86400\n",
        );
    }

    #[test]
    fn prepared_escaping_proxy_provider_config_actually_loads() {
        // #458: proxy-provider containment violations now fail the whole
        // rebuild, not warn-skip. A desktop-exported `path:` would take the
        // tunnel down unless `prepare_ios_config` rewrites it first.
        assert_prepared_escaping_provider_loads(
            "proxy-providers",
            "mixed-port: 7890\nproxies:\n  - name: p1\n    type: direct\nrules:\n  \
             - MATCH,p1\nproxy-providers:\n  nodes:\n    type: http\n    \
             url: https://example.test/proxies.yaml\n    path: /Users/me/.config/meow/nodes.yaml\n    \
             interval: 86400\n",
        );
    }

    #[test]
    fn proxy_server_nameserver_builds_dedicated_resolver() {
        let _serial = super::ENGINE_TESTS.lock();
        // meow-rs #420: `dns.proxy-server-nameserver` produces a dedicated
        // `proxy_resolver` that `start()` must hand to
        // `ResolverHostHook::new_with_proxy_resolver`. If this goes `None`
        // the hook silently falls back to the main resolver and the user's
        // proxy-server nameservers are ignored.
        let yaml = r#"
mixed-port: 7890
dns:
  enable: true
  nameserver: [8.8.8.8]
  proxy-server-nameserver: [1.1.1.1]
proxies:
  - name: p1
    type: direct
rules:
  - MATCH,p1
"#;
        let cfg = load_stripped_config_from_str(yaml).expect("config loads");
        assert!(cfg.dns.enabled, "dns.enable: true must survive prepare");
        assert!(
            cfg.dns.proxy_resolver.is_some(),
            "proxy-server-nameserver must produce a dedicated resolver"
        );
    }

    #[test]
    fn no_proxy_server_nameserver_leaves_proxy_resolver_none() {
        let _serial = super::ENGINE_TESTS.lock();
        let yaml = r#"
mixed-port: 7890
dns:
  enable: true
  nameserver: [8.8.8.8]
proxies:
  - name: p1
    type: direct
rules:
  - MATCH,p1
"#;
        let cfg = load_stripped_config_from_str(yaml).expect("config loads");
        assert!(
            cfg.dns.proxy_resolver.is_none(),
            "without proxy-server-nameserver the hook must use the main resolver"
        );
    }

    #[test]
    fn user_dns_survives_runtime_prepare() {
        let yaml = r#"
dns:
  enable: true
  nameserver:
    - 8.8.8.8
    - 9.9.9.9
mode: rule
"#;
        let out = prepare_ios_config(yaml).expect("strip ok");
        let doc: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        let dns = doc
            .as_mapping()
            .unwrap()
            .get(serde_yaml::Value::String("dns".into()))
            .and_then(|v| v.as_mapping())
            .unwrap();
        let ns: Vec<&str> = dns
            .get(serde_yaml::Value::String("nameserver".into()))
            .and_then(|v| v.as_sequence())
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap())
            .collect();
        assert_eq!(
            ns,
            vec!["8.8.8.8", "9.9.9.9"],
            "prepare_ios_config must not rewrite dns; meow_patch_config owns pinning"
        );
    }

    #[test]
    fn stripped_config_loads_mixed_and_dns_listeners() {
        let _serial = super::ENGINE_TESTS.lock();
        let yaml = r#"
mixed-port: 23456
allow-lan: true
bind-address: 0.0.0.0
dns:
  enable: true
  listen: 0.0.0.0:1053
  enhanced-mode: fake-ip
  fake-ip-range: 28.0.0.0/8
  store-fake-ip: true
  nameserver:
    - 119.29.29.29
sniffer:
  enable: true
  parse-pure-ip: true
  override-destination: false
  sniff:
    TLS:
      ports: [443, 8443]
rules:
  - MATCH,DIRECT
"#;
        let cfg = load_stripped_config_from_str(yaml).expect("config loads");
        assert_eq!(cfg.listeners.mixed_port, Some(23456));
        let mixed = cfg
            .listeners
            .named
            .iter()
            .find(|listener| listener.name == "mixed")
            .expect("mixed listener is auto-created from mixed-port");
        assert_eq!(mixed.listen, "0.0.0.0");
        assert_eq!(mixed.port, 23456);
        assert_eq!(
            cfg.dns.listen_addr,
            Some("0.0.0.0:1053".parse::<SocketAddr>().unwrap())
        );
        assert!(cfg.sniffer.enable);
        assert!(cfg.sniffer.parse_pure_ip);
        assert!(!cfg.sniffer.override_destination);
        assert_eq!(cfg.sniffer.tls_ports, vec![443, 8443]);
        assert!(cfg.sniffer.http_ports.is_empty());
    }

    #[test]
    fn strip_preserves_unmodeled_top_level_keys() {
        // Fields RawConfig does not model. A RawConfig round-trip would
        // silently drop these; the Value-based strip must keep them.
        let yaml = r#"
mixed-port: 7890
tun:
  enable: true
  stack: gvisor
profile:
  store-selected: true
experimental:
  sniff-tls-sni: true
global-client-fingerprint: chrome
unified-delay: true
tcp-concurrent: true
find-process-mode: strict
proxies:
  - name: p1
    type: direct
"#;
        let out = prepare_ios_config(yaml).expect("strip ok");
        let doc: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        let m = doc.as_mapping().unwrap();
        assert!(m.contains_key(serde_yaml::Value::String("mixed-port".into())));
        for k in [
            "tun",
            "profile",
            "experimental",
            "global-client-fingerprint",
            "unified-delay",
            "tcp-concurrent",
            "find-process-mode",
            "proxies",
        ] {
            assert!(
                m.contains_key(serde_yaml::Value::String(k.into())),
                "{k} must survive the strip",
            );
        }
        let tun = m
            .get(serde_yaml::Value::String("tun".into()))
            .and_then(|v| v.as_mapping())
            .unwrap();
        assert_eq!(
            tun.get(serde_yaml::Value::String("stack".into()))
                .and_then(|v| v.as_str()),
            Some("gvisor"),
        );
    }

    #[test]
    fn the_logbook_is_on_unless_the_profile_turns_it_off() {
        assert!(logbook_enabled("rules: [MATCH,DIRECT]\n"));
        assert!(logbook_enabled("logbook: {}\n"));
        assert!(logbook_enabled("logbook:\n  enable: true\n"));
        assert!(!logbook_enabled("mode: rule\nlogbook:\n  enable: false\n"));
        assert!(logbook_enabled("proxies: [\n"), "an unparsable profile");
    }

    #[test]
    fn the_traffic_ledger_is_on_with_hosts_and_never_apps() {
        use meow_common::traffic_ledger::Options;
        let on = Options {
            hosts: true,
            apps: false,
        };
        assert_eq!(traffic_ledger("rules: [MATCH,DIRECT]\n"), (true, on));
        assert_eq!(traffic_ledger("proxies: [\n"), (true, on), "unparsable");
        assert_eq!(
            traffic_ledger("traffic-ledger:\n  apps: true\n"),
            (true, on),
            "no app is known on iOS"
        );
        assert_eq!(
            traffic_ledger("traffic-ledger:\n  hosts: false\n"),
            (
                true,
                Options {
                    hosts: false,
                    apps: false
                }
            )
        );
        assert!(!traffic_ledger("traffic-ledger:\n  enable: false\n").0);
        // `reload` reads it from the profile `prepare_ios_config` stripped.
        let stripped =
            prepare_ios_config("port: 7890\ntraffic-ledger:\n  enable: false\n").unwrap();
        assert!(!traffic_ledger(&stripped).0);
    }

    #[test]
    fn strip_is_idempotent_on_clean_config() {
        let yaml = "mode: rule\nlog-level: info\n";
        let once = prepare_ios_config(yaml).expect("strip ok");
        let twice = prepare_ios_config(&once).expect("strip ok");
        assert_eq!(once, twice);
    }

    #[test]
    fn editor_validation_checks_dns_without_querying_upstreams() {
        let _serial = super::ENGINE_TESTS.lock();
        let bootstrap = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        bootstrap.set_nonblocking(true).unwrap();
        let addr = bootstrap.local_addr().unwrap();
        let yaml = format!(
            "global-ua: EditorOnly\ndns:\n  enable: true\n  default-nameserver: [{addr}]\n  \
             nameserver: [https://dns.invalid/dns-query]\n"
        );
        let previous_ua = meow_common::global_ua();
        super::validate(&yaml).expect("editor validation must work without a DNS server");
        assert_eq!(
            bootstrap.recv_from(&mut [0; 512]).unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
        assert!(!meow_config::is_offline_validate());
        assert_eq!(meow_common::global_ua(), previous_ua);

        // Even offline, a bootstrap server must be an IP literal.
        let invalid = yaml.replace(&addr.to_string(), "tls://bootstrap.invalid");
        assert!(super::validate(&invalid).is_err());
        assert!(!meow_config::is_offline_validate());
        assert_eq!(meow_common::global_ua(), previous_ua);
    }

    #[test]
    fn strip_for_validation_drops_rule_providers() {
        let yaml = r#"
mixed-port: 7890
rule-providers:
  reject:
    type: http
    behavior: domain
    url: https://example.test/reject.txt
    path: ./reject.txt
proxies:
  - name: p1
    type: direct
rules:
  - MATCH,p1
"#;
        let out = super::strip_for_validation(yaml).expect("strip ok");
        let doc: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        let m = doc.as_mapping().unwrap();
        assert!(!m.contains_key(serde_yaml::Value::String("rule-providers".into())));
        assert!(m.contains_key(serde_yaml::Value::String("proxies".into())));
        assert!(m.contains_key(serde_yaml::Value::String("rules".into())));
    }

    /// Regression for the iOS 1.1.4 (2026051901) TestFlight crash:
    /// `meow_engine_validate_config` panicked in
    /// `tokio::runtime::context::runtime::enter_runtime` whenever the user's
    /// YAML carried `rule-providers:`. Verifies the validate FFI returns
    /// success (not panic) on a YAML that previously crashed.
    #[test]
    fn validate_does_not_panic_on_rule_providers() {
        let _serial = super::ENGINE_TESTS.lock();
        let yaml = r#"
mixed-port: 7890
rule-providers:
  reject:
    type: http
    behavior: domain
    url: https://example.test/reject.txt
    path: ./reject.txt
    interval: 86400
proxies:
  - name: p1
    type: direct
rules:
  - MATCH,p1
"#;
        super::validate(yaml).expect("validate must not panic on rule-providers");
    }

    /// Regression for the same crash, exercised through the C ABI surface
    /// the iOS app actually calls (`meow_engine_validate_config`). Confirms
    /// the rc=0 contract holds end-to-end for a config with rule-providers.
    #[test]
    fn ffi_validate_returns_zero_on_rule_providers() {
        use std::ffi::CString;
        let _serial = super::ENGINE_TESTS.lock();
        let yaml = r#"
mixed-port: 7890
rule-providers:
  reject:
    type: http
    behavior: domain
    url: https://example.test/reject.txt
    path: ./reject.txt
    interval: 86400
proxies:
  - name: p1
    type: direct
rules:
  - MATCH,p1
"#;
        let cstr = CString::new(yaml).unwrap();
        let rc = unsafe {
            crate::meow_engine_validate_config(cstr.as_ptr(), yaml.len() as std::os::raw::c_int)
        };
        assert_eq!(rc, 0, "FFI validate must succeed on rule-providers YAML");
    }
}

#[cfg(test)]
mod config_parse_tests {
    //! Regression test for the feature-flag fix that re-enabled `ss` / `trojan`
    //! on meow-config. If `meow-config` is ever pulled with
    //! `default-features = false` and those feature strings missing again,
    //! every `type: ss` proxy falls through `parse_proxy`'s catch-all
    //! `_ => Err("unsupported proxy type: ss")` → warn-skip → groups that
    //! reference those proxies lose all valid members → dropped in lenient
    //! fallback. This test catches that regression at compile-time for the
    //! feature flip and at runtime for parser drift.
    const FIXTURE: &str = include_str!("../tests/fixtures/subscription_ss_like.yaml");

    #[test]
    fn fixture_parses_with_all_proxies_and_groups() {
        let _serial = super::ENGINE_TESTS.lock();
        // Strip listener keys via the production helper (value-based) so the
        // regression test also exercises the strip path.
        let stripped = super::prepare_ios_config(FIXTURE).expect("strip ok");
        let rt = tokio::runtime::Runtime::new().expect("tokio rt");
        let cfg = rt
            .block_on(meow_config::load_config_from_str(&stripped))
            .expect("load_config_from_str on the fixture should succeed");

        let (groups, leaves): (Vec<_>, Vec<_>) =
            cfg.proxies.values().partition(|p| p.members().is_some());

        // Fixture has 141 ss proxies + 22 groups. Expected runtime totals:
        //   leaves = 141 ss + 6 built-ins (DIRECT, REJECT, REJECT-DROP, plus
        //            COMPATIBLE, PASS, PASS-RULE since meow-rs 0.22) = 147
        //   groups = 22 user-defined (Proxies, 20 categories, Direct, Final)
        //            + the injected mihomo-compat GLOBAL selector (meow-rs
        //            0.18, #313) = 23. The app hides GLOBAL in
        //            ProxyGroupModel, so it never reaches the UI.
        assert_eq!(
            leaves.len(),
            147,
            "expected 141 ss proxies + 6 built-ins; if this drops to 6, \
             meow-config was built without the `ss` feature — see commit \
             enabling default features on the meow-config dep",
        );
        assert_eq!(
            groups.len(),
            23,
            "all 22 user-defined groups plus injected GLOBAL must resolve",
        );
    }

    /// One proxy of every protocol compiled into this build (meow-config
    /// defaults + the explicit `anytls` opt-in). Asserted by name so a
    /// silently dropped feature flag — which warn-skips the entry in lenient
    /// parsing instead of erroring — fails loudly here. Companion to the
    /// `ss`-only regression test above; see the meow-config dep comment in
    /// Cargo.toml for the full feature inventory.
    #[test]
    fn every_compiled_protocol_parses() {
        let _serial = super::ENGINE_TESTS.lock();
        let yaml = r#"
proxies:
  - {name: p-ss, type: ss, server: 1.2.3.4, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: p-trojan, type: trojan, server: 1.2.3.4, port: 443, password: pw}
  - {name: p-vless, type: vless, server: 1.2.3.4, port: 443, uuid: 8b1e3b64-3c7e-4a2d-9c7d-000000000001}
  - {name: p-vmess, type: vmess, server: 1.2.3.4, port: 443, uuid: 8b1e3b64-3c7e-4a2d-9c7d-000000000002}
  - {name: p-snell, type: snell, server: 1.2.3.4, port: 8388, psk: secret}
  - {name: p-hysteria2, type: hysteria2, server: 1.2.3.4, port: 443, password: pw}
  - {name: p-anytls, type: anytls, server: 1.2.3.4, port: 443, password: pw}
rules:
  - MATCH,DIRECT
"#;
        let stripped = super::prepare_ios_config(yaml).expect("strip ok");
        let rt = tokio::runtime::Runtime::new().expect("tokio rt");
        // block_on provides the live reactor the anytls adapter's pool-reaper
        // spawn needs at parse time.
        let cfg = rt
            .block_on(meow_config::load_config_from_str(&stripped))
            .expect("full-protocol config must load");

        for name in [
            "p-ss",
            "p-trojan",
            "p-vless",
            "p-vmess",
            "p-snell",
            "p-hysteria2",
            "p-anytls",
        ] {
            assert!(
                cfg.proxies.contains_key(name),
                "{name} missing after parse — its protocol feature was \
                 compiled out or the parser rejected the minimal entry",
            );
        }
    }
}

/// Config loads, validation, and engine lifecycles share the offline flag,
/// user agent, home directory and SQLite stores.
#[cfg(test)]
pub(crate) static ENGINE_TESTS: parking_lot::Mutex<()> = parking_lot::Mutex::new(());

#[cfg(test)]
mod reload_tests {
    //! `reload` commits into the live provider registries instead of loading
    //! a second provider generation (see its doc comment). The engine slot is
    //! process-global, so these tests share the engine lock. The configs
    //! bind no sockets (no `mixed-port`, `dns.listen`, or
    //! `external-controller`).
    use super::{reload, slot, start, stop, LiveConfig};
    use meow_common::TunnelMode;
    use std::path::Path;
    use std::sync::Arc;

    /// Stops the engine even when an assertion fails mid-test.
    struct StopOnDrop;

    impl Drop for StopOnDrop {
        fn drop(&mut self) {
            stop();
        }
    }

    /// Members of the routed `PROXY` group, i.e. the provider nodes routing
    /// actually sees.
    fn proxy_members(live: &LiveConfig) -> Vec<String> {
        live.tunnel.route_snapshot().proxies["PROXY"]
            .members()
            .expect("PROXY is a group")
    }

    fn live() -> LiveConfig {
        slot()
            .lock()
            .as_ref()
            .map(|s| s.live.clone())
            .expect("engine running")
    }

    fn write_provider(dir: &Path, file: &str, node: &str) {
        let payload = format!(
            "proxies:\n  - {{name: {node}, type: socks5, server: 127.0.0.1, port: 1080}}\n"
        );
        std::fs::write(dir.join(file), payload).expect("write provider payload");
    }

    fn write_profile(path: &Path, yaml: &str) {
        // A temporary config path alone still opens the stores in the user's home.
        let stores = "logbook: {enable: false}\ntraffic-ledger: {enable: false}\n";
        std::fs::write(path, format!("{stores}{yaml}")).unwrap();
    }

    fn config(mode: &str, provider: &str, file: &str, extra_group: &str) -> String {
        format!(
            r#"
mode: {mode}
proxy-providers:
  {provider}:
    type: file
    path: ./{file}
proxy-groups:
  - name: PROXY
    type: select
    use: [{provider}]
{extra_group}
sub-rules:
  via-{provider}:
    - MATCH,PROXY
rules:
  - SUB-RULE,via-{provider}
"#
        )
    }

    #[test]
    fn local_http_settings_admit_then_persist_and_restore_on_restart() {
        let _lock = super::ENGINE_TESTS.lock();
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("effective-config.yaml");
        let config = path.to_str().unwrap();
        write_profile(
            &path,
            "module: [https://ignored.invalid/a]\nmitm: {}\nsurge-mitm: {}\nscript: []\nrules: ['MATCH,DIRECT']",
        );
        let original = std::fs::read(&path).unwrap();
        let dir = tmp.path().join("http-tools");
        crate::http_tools::save(config, r#"{"mitm":false,"hosts":[],"modules":[]}"#).unwrap();
        let identity = dir.join("identity.json");
        std::fs::write(&identity, "{}").unwrap();
        let cert =
            meow_config::surge_modules::mitm_certificate(identity.to_str().unwrap(), true).unwrap();
        assert!(cert["generated"].as_bool().unwrap());
        let _stop = StopOnDrop;
        start(config).unwrap();
        assert!(live().tunnel.route_snapshot().https.is_none());
        assert!(live().raw_config.read().module.is_none());
        assert!(live().raw_config.read().script.is_none());

        // A cold module must be prepared on reload just as on initial start.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            use std::io::{BufRead, BufReader, Write};
            let (mut client, _) = listener.accept().unwrap();
            for line in BufReader::new(&client).lines() {
                if line.unwrap().is_empty() {
                    break;
                }
            }
            let module = "[Rule]\nDOMAIN,example.org,REJECT\n";
            write!(
                client,
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{module}",
                module.len()
            )
            .unwrap();
        });
        let mut settings = serde_json::json!({
            "mitm":true, "hosts":["api.example.org"],
            "modules":[{"url":format!("http://{addr}/test.sgmodule"),"enabled":true}]
        });
        let saved = settings.to_string();
        live().tunnel.set_mode(TunnelMode::Global);
        super::reload_with_http_settings(config, Some(&saved)).unwrap();
        server.join().unwrap();
        assert_eq!(live().tunnel.mode(), TunnelMode::Global);
        assert!(live().raw_config.read().mitm.is_none());
        assert!(live().raw_config.read().module.is_none());
        let routes = live().tunnel.route_snapshot();
        assert!(routes
            .https
            .as_ref()
            .unwrap()
            .matches("api.example.org", 443));
        assert_eq!(routes.rules.len(), 2);
        assert_eq!(routes.rules[0].adapter(), "REJECT");
        settings["hosts"] = serde_json::json!(["invalid/host"]);
        assert!(super::reload_with_http_settings(config, Some(&settings.to_string())).is_err());
        assert!(Arc::ptr_eq(&routes, &live().tunnel.route_snapshot()));
        assert_eq!(
            std::fs::read_to_string(dir.join("settings.json")).unwrap(),
            saved
        );
        assert_eq!(std::fs::read(&path).unwrap(), original);

        stop();
        start(config).unwrap();
        assert!(live().tunnel.route_snapshot().https.is_some());
        assert!(live().raw_config.read().mitm.is_none());
        assert!(live().raw_config.read().module.is_none());
        assert_eq!(live().tunnel.route_snapshot().rules.len(), 2);
        reload(config).unwrap();
        assert!(live().tunnel.route_snapshot().https.is_some());
        assert_eq!(live().tunnel.route_snapshot().rules.len(), 2);
        settings["mitm"] = false.into();
        settings["modules"][0]["enabled"] = false.into();
        super::reload_with_http_settings(config, Some(&settings.to_string())).unwrap();
        assert!(live().tunnel.route_snapshot().https.is_none());
        assert_eq!(live().tunnel.route_snapshot().rules.len(), 1);
    }

    #[test]
    fn reload_commits_selection_writers_only_for_the_active_profile() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("effective-config.yaml");
        let config_path = path.to_str().unwrap();
        let write_config = |enabled: bool| {
            write_profile(
                &path,
                &format!(
                    "profile: {{store-selected: {enabled}}}\n\
                     proxy-groups: [{{name: Pick, type: select, proxies: [DIRECT, REJECT]}}]\n\
                     rules: ['MATCH,Pick']\n"
                ),
            );
        };
        let _serial = super::ENGINE_TESTS.lock();
        write_config(false);
        start(config_path).unwrap();
        let _stop = StopOnDrop;

        write_config(true);
        reload(config_path).unwrap();
        let group = live().tunnel.proxy("Pick").unwrap();
        let selector = group
            .as_any()
            .unwrap()
            .downcast_ref::<meow_proxy::SelectorGroup>()
            .unwrap();
        assert!(selector.select("REJECT"));
        let cache = tmp.path().join("selector-cache.json");
        let saved = std::fs::read(&cache).expect("reload enabled selection persistence");
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&saved).unwrap()["Pick"],
            "REJECT"
        );

        write_config(false);
        reload(config_path).unwrap();
        // In-flight requests can retain a selector from before the swap.
        assert!(selector.select("DIRECT"));
        assert_eq!(std::fs::read(cache).unwrap(), saved);
    }

    #[test]
    fn dial_settings_follow_only_accepted_profiles() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("effective-config.yaml");
        let config_path = path.to_str().unwrap();
        let _serial = super::ENGINE_TESTS.lock();
        write_profile(
            &path,
            "tcp-concurrent: false\ndisable-keep-alive: true\nunified-delay: true\n",
        );
        start(config_path).unwrap();
        let _stop = StopOnDrop;
        assert!(!meow_common::dial::tcp_concurrent());
        assert!(!meow_common::outbound_tcp_keepalive().enabled);
        assert!(meow_proxy::health::unified_delay());

        write_profile(&path, "keep-alive-idle: 99999\n");
        assert!(reload(config_path).is_err());
        assert!(!meow_common::dial::tcp_concurrent());
        assert!(!meow_common::outbound_tcp_keepalive().enabled);
        assert!(meow_proxy::health::unified_delay());

        write_profile(&path, "mode: rule\n");
        reload(config_path).unwrap();
        assert!(meow_common::dial::tcp_concurrent());
        assert!(meow_common::outbound_tcp_keepalive().enabled);
        assert!(!meow_proxy::health::unified_delay());
    }

    #[test]
    fn reload_validates_inbound_policy_before_updating_the_tunnel() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("effective-config.yaml");
        let config_path = path.to_str().unwrap();
        let _serial = super::ENGINE_TESTS.lock();
        write_profile(&path, "mode: rule\n");
        start(config_path).unwrap();
        let _stop = StopOnDrop;
        let running = live();
        let client = "192.0.2.1".parse().unwrap();
        assert!(running.lan_acl_slot.read().allows(client));

        write_profile(
            &path,
            "allow-inbound-loopback: true\ndisallow-inbound-private: true\nlan-disallowed-ips: [192.0.2.0/24]\n",
        );
        reload(config_path).unwrap();
        assert!(running.tunnel.allow_inbound_loopback());
        assert!(running.tunnel.disallow_inbound_private());
        assert!(!running.lan_acl_slot.read().allows(client));

        write_profile(&path, "mode: global\nlan-allowed-ips: [invalid]\n");
        assert!(reload(config_path).is_err());
        assert_eq!(running.tunnel.mode(), TunnelMode::Rule);
        assert!(running.tunnel.disallow_inbound_private());
        assert!(!running.lan_acl_slot.read().allows(client));
    }

    #[test]
    fn reload_commits_into_the_live_provider_registries() {
        let tmp = tempfile::tempdir().expect("temp config dir");
        let config_path = tmp.path().join("effective-config.yaml");
        let config_path_str = config_path.to_str().expect("utf-8 config path");
        write_provider(tmp.path(), "nodes.yaml", "node-a");
        write_provider(tmp.path(), "other.yaml", "node-b");

        write_profile(&config_path, &config("rule", "nodes", "nodes.yaml", ""));
        let _serial = super::ENGINE_TESTS.lock();
        start(config_path_str).expect("engine start");
        let _stop = StopOnDrop;
        let started = live();
        let provider = Arc::clone(
            started
                .proxy_providers
                .get("nodes")
                .expect("provider loaded at start")
                .value(),
        );
        assert_eq!(proxy_members(&started), ["node-a"]);
        assert!(started
            .tunnel
            .route_snapshot()
            .sub_rules
            .contains_key("via-nodes"));

        // Same provider declaration, new group and mode: the provider object
        // is reused (no second generation, no refetch) and the rebuilt map
        // reaches the start-time dialer registry provider nodes resolve
        // `dialer-proxy` against.
        let extra = "  - name: EXTRA\n    type: select\n    proxies: [DIRECT]";
        write_profile(
            &config_path,
            &config("global", "nodes", "nodes.yaml", extra),
        );
        reload(config_path_str).expect("reload");
        let reloaded = live();
        let route = reloaded.tunnel.route_snapshot();
        assert!(route.proxies.contains_key("EXTRA"));
        assert_eq!(reloaded.tunnel.mode(), TunnelMode::Global);
        assert!(
            Arc::ptr_eq(
                reloaded.proxy_providers.get("nodes").unwrap().value(),
                &provider
            ),
            "an unchanged provider declaration must keep its live object"
        );
        assert!(reloaded
            .provider_dialer_registry
            .resolve_name("EXTRA")
            .is_some());
        assert_eq!(reloaded.raw_config.read().mode.as_deref(), Some("global"));

        // A config that fails to parse leaves the running one untouched.
        std::fs::write(&config_path, "proxy-groups: [").unwrap();
        assert!(reload(config_path_str).is_err());
        assert!(live().tunnel.route_snapshot().proxies.contains_key("EXTRA"));

        // Swapping the provider declaration swaps the registry the REST API
        // serves (`/providers/proxies`) rather than leaving the start-time
        // entry behind.
        write_profile(&config_path, &config("rule", "other", "other.yaml", ""));
        reload(config_path_str).expect("reload with a new provider");
        let swapped = live();
        let route = swapped.tunnel.route_snapshot();
        assert!(!route.sub_rules.contains_key("via-nodes"));
        assert!(route.sub_rules.contains_key("via-other"));
        assert!(swapped.proxy_providers.get("nodes").is_none());
        assert!(swapped.proxy_providers.get("other").is_some());
        // A newly declared provider is committed empty and filled by the
        // detached initial fetch `commit_proxy_providers` starts.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while proxy_members(&swapped).is_empty() && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert_eq!(proxy_members(&swapped), ["node-b"]);
        assert!(!swapped
            .tunnel
            .route_snapshot()
            .proxies
            .contains_key("EXTRA"));
        assert_eq!(swapped.tunnel.mode(), TunnelMode::Rule);
    }
}
