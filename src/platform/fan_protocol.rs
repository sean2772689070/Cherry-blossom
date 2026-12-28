#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
pub enum FanRequest {
    Automatic,
    Fixed(u16),
    Curve,
}

#[derive(serde::Deserialize, serde::Serialize)]
pub enum FanCommand {
    Set(FanRequest),
    Renew(FanRequest),
}

pub const SOCKET: &str = "/var/run/local.sean.MiniCare.fan.sock";
