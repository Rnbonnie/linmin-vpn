//! Ask the kernel which route wins, including policy rules. No packets are sent.
use std::collections::HashSet;
use std::io::ErrorKind;
use std::net::Ipv4Addr;
use std::process::{Command, Output};

use linmin_ipc::Health;

fn ip_route_get(ip: Ipv4Addr) -> Option<Output> {
    let addr = ip.to_string();
    let args = ["-j", "-4", "route", "get", &addr, "ipproto", "udp"];
    for bin in ["ip", "/usr/sbin/ip", "/sbin/ip"] {
        match Command::new(bin).args(args).output() {
            Ok(out) => return Some(out),
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(_) => return None,
        }
    }
    None
}

fn route(ip: Ipv4Addr) -> Option<String> {
    let out = ip_route_get(ip)?;
    if !out.status.success() {
        return None;
    }
    selected_tun(&out.stdout, |dev| {
        std::path::Path::new("/sys/class/net").join(dev).join("tun_flags").exists()
    })
}

fn selected_tun(output: &[u8], is_tun: impl FnOnce(&str) -> bool) -> Option<String> {
    let routes: serde_json::Value = serde_json::from_slice(output).ok()?;
    let dev = routes[0]["dev"].as_str()?;
    if dev.is_empty()
        || dev == "."
        || dev == ".."
        || dev == "radminvpn0"
        || dev.contains('/')
        || dev.chars().any(char::is_control)
    {
        return None;
    }
    is_tun(dev).then(|| dev.to_owned())
}

fn competing_tun(
    peers: impl Iterator<Item = Ipv4Addr>,
    mut lookup: impl FnMut(Ipv4Addr) -> Option<String>,
) -> Option<(String, bool)> {
    const MAX_PEER_PROBES: usize = 16;
    let mut seen = HashSet::with_capacity(MAX_PEER_PROBES + 2);
    let mut probes = Vec::with_capacity(MAX_PEER_PROBES + 2);
    for ip in peers {
        if seen.insert(ip) {
            probes.push(ip);
            if probes.len() == MAX_PEER_PROBES {
                break;
            }
        }
    }
    // Sample both halves of the LAN even when no peers are online.
    for ip in [[26, 0, 0, 1].into(), [26, 255, 255, 254].into()] {
        if seen.insert(ip) {
            probes.push(ip);
        }
    }
    probes
        .into_iter()
        .find_map(&mut lookup)
        .map(|dev| (dev, true))
        .or_else(|| lookup([1, 1, 1, 1].into()).map(|dev| (dev, false)))
}

pub fn warning(found: &Health) -> Option<String> {
    let (dev, lan) = competing_tun(found.peers.iter().map(|p| p.ip), route)?;
    let title = if lan {
        crate::tr!(
            "UDP to the VPN LAN uses {dev}.",
            "O UDP da LAN da VPN passa por {dev}.",
            "El UDP de la LAN de la VPN pasa por {dev}.",
            "UDP-трафик к узлам VPN идёт через {dev}.",
            "Le trafic UDP du réseau VPN passe par {dev}.",
            "UDP zum VPN-Netz läuft über {dev}."
        )
    } else {
        crate::tr!(
            "Internet UDP may use {dev}.",
            "O UDP da Internet pode passar por {dev}.",
            "El UDP de Internet puede pasar por {dev}.",
            "Исходящий UDP-трафик может идти через {dev}.",
            "Le trafic UDP Internet peut passer par {dev}.",
            "Internet-UDP kann über {dev} laufen."
        )
    };
    let advice = crate::tr!(
        "Check proxy exclusions",
        "Verifique as exclusões do proxy",
        "Revisa las exclusiones del proxy",
        "Проверьте исключения прокси",
        "Vérifiez les exclusions du proxy",
        "Proxy-Ausnahmen prüfen"
    );
    Some(format!("{title}\n      {advice}: route-exclude-address: [26.0.0.0/8], linmin-supervisor / linmin-vpnd → DIRECT"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_foreign_tun_is_evidence() {
        for output in [
            "",
            "[]",
            "{}",
            r#"[{"dev":""}]"#,
            r#"[{"dev":"."}]"#,
            r#"[{"dev":".."}]"#,
            r#"[{"dev":"eth0"}]"#,
            r#"[{"dev":"radminvpn0"}]"#,
        ] {
            assert_eq!(selected_tun(output.as_bytes(), |dev| dev != "eth0"), None);
        }
        assert_eq!(selected_tun(br#"[{"dev":"Meta"}]"#, |_| true), Some("Meta".into()));
    }

    #[test]
    fn peer_specific_route_takes_priority_over_internet_warning() {
        let peer = Ipv4Addr::new(26, 3, 4, 5);
        let result = competing_tun([peer].into_iter(), |ip| {
            (ip == peer || ip.octets()[0] != 26).then(|| "mihomo".into())
        });
        assert_eq!(result, Some(("mihomo".into(), true)));
    }

    #[test]
    fn distinguishes_split_lan_internet_and_no_evidence() {
        for (prefix, lan) in [(26, true), (1, false)] {
            let result = competing_tun(std::iter::empty(), |ip| {
                (ip.octets()[0] == prefix).then(|| "tun0".into())
            });
            assert_eq!(result, Some(("tun0".into(), lan)));
        }
        assert_eq!(competing_tun(std::iter::empty(), |_| None), None);
    }

    #[test]
    fn deduplicates_and_caps_peer_probes() {
        let peers = (1u8..=20).flat_map(|i| {
            let ip = Ipv4Addr::new(26, 0, 1, i);
            [ip, ip]
        });
        let mut probed = Vec::new();
        assert_eq!(
            competing_tun(peers, |ip| {
                probed.push(ip);
                None
            }),
            None
        );
        let unique: HashSet<_> = probed.iter().copied().collect();
        assert_eq!(probed.len(), 19);
        assert_eq!(unique.len(), 19);
        assert!(probed.contains(&Ipv4Addr::new(26, 0, 0, 1)));
        assert!(probed.contains(&Ipv4Addr::new(26, 255, 255, 254)));
        assert!(probed.contains(&Ipv4Addr::new(1, 1, 1, 1)));
    }
}
